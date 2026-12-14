#!/usr/bin/env bash
# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration

# Install the container-derived AlmaLinux/Rocky 9 server image onto a target
# disk or existing partitions, optionally importing configuration (fstab,
# accounts, SSH host keys, network config, etc.) exported from an existing
# server by export-server-config.sh.

set -Eeuo pipefail

usage() {
    cat <<EOF
Usage: $(basename -- "$0") [options]

Install the server OS image from the live installer medium onto a disk.
Run with no arguments for a guided interactive menu.

Target selection (optional on a terminal; omit to pick from a menu):
  --target DISK          Partition and format an entire disk (GPT: EFI + BIOS
                         boot + root). Example: --target /dev/nvme0n1
  --root-part PART       Install onto an existing root partition (will be
                         formatted). Requires --efi-part.
  --efi-part PART        Existing EFI System Partition to mount at /boot/efi.
  --no-format-efi        Keep existing contents of --efi-part instead of
                         formatting it as FAT32.

Filesystem and source:
  --fs xfs|ext4          Root filesystem type. Default: xfs.
  --squashfs PATH        Path to squashfs.img. Default: auto-detected from
                         /run/initramfs/live/LiveOS/squashfs.img.

Configuration import:
  --import PATH          Config tarball from export-server-config.sh, or a
                         directory / mounted old root filesystem.
                         Default: auto-detected from /run/initramfs/live/config/.
  --no-import            Do not auto-import any config bundle from the flash drive.
  --replace-accounts     Replace /etc/passwd, shadow, group, gshadow verbatim
                         instead of merging UID/GID >= 1000 and root password.
  --hostname NAME        Override the installed hostname.
  --ssh-key FILE         Add an SSH public key to /root/.ssh/authorized_keys.

CUDA and NVIDIA driver (installed over the network unless already baked in):
  --cuda-version VER     CUDA toolkit version to install if /usr/local/cuda is
                         absent (e.g. 13.4 or latest). Default: latest.
  --nvidia-driver DRV    NVIDIA kernel driver: open (default, Turing/Ampere/
                         Ada/Hopper/Blackwell), proprietary, or none.
  --skip-cuda            Do not install CUDA toolkit or NVIDIA driver.

CVMFS (pre-installed with ATLAS repos; /etc/cvmfs/default.local is preserved
when imported from an existing server):
  --cvmfs-proxy PROXY    Override CVMFS_HTTP_PROXY in /etc/cvmfs/default.local
                         (e.g. "http://squid.example:3128;DIRECT" or "auto;DIRECT").
  --cvmfs-quota MB       Override CVMFS_QUOTA_LIMIT in MiB (default: 20000).

Other:
  -y, --yes              Skip the destructive-action confirmation prompt.
  -h, --help             Show this help message and exit.

Examples:
  $(basename -- "$0")
  $(basename -- "$0") --target /dev/nvme0n1
  $(basename -- "$0") --root-part /dev/nvme0n1p2 --efi-part /dev/nvme0n1p1 --no-format-efi
EOF
}

die() {
    printf 'error: %s\n' "$1" >&2
    if [[ -n ${2:-} ]]; then
        printf 'hint:  %s\n' "$2" >&2
    fi
    exit 1
}

info() {
    printf '==> %s\n' "$1"
}

target_disk=
root_part=
efi_part=
format_efi=1
root_fs=xfs
squashfs_path=
import_path=
auto_import=1
replace_accounts=0
override_hostname=
ssh_key_file=
cuda_version=latest
nvidia_driver=open
skip_cuda=0
cvmfs_proxy=
cvmfs_quota=
assume_yes=0

while (($# > 0)); do
    case $1 in
        --target)
            (($# >= 2)) || die "missing argument for $1"
            target_disk=$2
            shift 2
            ;;
        --root-part)
            (($# >= 2)) || die "missing argument for $1"
            root_part=$2
            shift 2
            ;;
        --efi-part)
            (($# >= 2)) || die "missing argument for $1"
            efi_part=$2
            shift 2
            ;;
        --no-format-efi)
            format_efi=0
            shift
            ;;
        --fs)
            (($# >= 2)) || die "missing argument for $1"
            root_fs=$2
            shift 2
            ;;
        --squashfs)
            (($# >= 2)) || die "missing argument for $1"
            squashfs_path=$2
            shift 2
            ;;
        --import)
            (($# >= 2)) || die "missing argument for $1"
            import_path=$2
            auto_import=0
            shift 2
            ;;
        --no-import)
            auto_import=0
            import_path=
            shift
            ;;
        --replace-accounts)
            replace_accounts=1
            shift
            ;;
        --hostname)
            (($# >= 2)) || die "missing argument for $1"
            override_hostname=$2
            shift 2
            ;;
        --ssh-key)
            (($# >= 2)) || die "missing argument for $1"
            ssh_key_file=$2
            shift 2
            ;;
        --cuda-version)
            (($# >= 2)) || die "missing argument for $1"
            cuda_version=$2
            shift 2
            ;;
        --nvidia-driver)
            (($# >= 2)) || die "missing argument for $1"
            nvidia_driver=$2
            shift 2
            ;;
        --skip-cuda)
            skip_cuda=1
            shift
            ;;
        --cvmfs-proxy)
            (($# >= 2)) || die "missing argument for $1"
            cvmfs_proxy=$2
            shift 2
            ;;
        --cvmfs-quota)
            (($# >= 2)) || die "missing argument for $1"
            cvmfs_quota=$2
            shift 2
            ;;
        -y|--yes)
            assume_yes=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "unknown option: $1"
            ;;
    esac
done

((EUID == 0)) || die "this script must be run as root."

case $root_fs in
    xfs|ext4) ;;
    *) die "unsupported --fs value: $root_fs (expected xfs or ext4)" ;;
esac

case $nvidia_driver in
    open|proprietary|none) ;;
    *) die "unsupported --nvidia-driver value: $nvidia_driver (expected open, proprietary, or none)" ;;
esac

if [[ $cuda_version != latest && ! $cuda_version =~ ^[0-9]+[.-][0-9]+$ ]]; then
    die "invalid --cuda-version '${cuda_version}' (use 'latest' or major.minor, e.g. 13.4)."
fi

if [[ -n $cvmfs_quota && ! $cvmfs_quota =~ ^[0-9]+$ ]]; then
    die "invalid --cvmfs-quota '${cvmfs_quota}' (expected integer MiB, e.g. 20000)."
fi

if [[ -n $target_disk && ( -n $root_part || -n $efi_part ) ]]; then
    die "use either --target DISK or --root-part/--efi-part, not both."
fi
if [[ -n $root_part && -z $efi_part ]]; then
    die "--root-part requires --efi-part."
fi
if [[ -n $ssh_key_file && ! -f $ssh_key_file ]]; then
    die "SSH public key file not found: $ssh_key_file"
fi

# Locate squashfs.img.
if [[ -z $squashfs_path ]]; then
    for candidate in \
        /run/initramfs/live/LiveOS/squashfs.img \
        /run/initramfs/squashfs.img \
        /live/LiveOS/squashfs.img; do
        if [[ -f $candidate ]]; then
            squashfs_path=$candidate
            break
        fi
    done
fi
[[ -n $squashfs_path && -f $squashfs_path ]] ||
    die "could not locate squashfs.img." "Pass --squashfs /path/to/squashfs.img."

# Guard against overwriting the disk that backs the live installer medium.
live_dev=$(findmnt -n -o SOURCE /run/initramfs/live 2>/dev/null || true)
live_disk=
if [[ -n $live_dev && -b $live_dev ]]; then
    live_disk=$(lsblk -no PKNAME "$live_dev" 2>/dev/null | head -n 1 || true)
    [[ -n $live_disk ]] && live_disk="/dev/$live_disk"
fi

is_live_dev() {
    local dev=$1
    local real_dev real_live
    [[ -n $live_disk ]] || return 1
    real_dev=$(readlink -f -- "$dev")
    real_live=$(readlink -f -- "$live_disk")
    [[ $real_dev == "$real_live" || $real_dev == "${real_live}"* ]]
}

check_not_live() {
    local dev=$1
    if is_live_dev "$dev"; then
        die "refusing to write to live installer medium ($dev -> $(readlink -f -- "$dev"))."
    fi
}

# Interactive guided wizard when no target disk/partitions were passed.
run_wizard() {
    local -a disks=() disk_labels=()
    local dname dsize dmodel dpath
    while read -r dname dsize dmodel; do
        [[ -z $dname ]] && continue
        dpath="/dev/${dname}"
        [[ -b $dpath ]] || continue
        is_live_dev "$dpath" && continue
        disks+=("$dpath")
        disk_labels+=("${dpath}  (${dsize}${dmodel:+, ${dmodel}})")
    done < <(lsblk -dn -o NAME,SIZE,MODEL,TYPE | awk '$NF == "disk" { $NF=""; sub(/[[:space:]]+$/, ""); print }')

    ((${#disks[@]} > 0)) || die "no target disks found (excluding the live flash drive)."

    printf '\nAvailable disks:\n'
    local i choice
    for i in "${!disks[@]}"; do
        printf '  %d) %s\n' $((i + 1)) "${disk_labels[$i]}"
    done
    printf '\n'
    local picked_disk=
    while true; do
        read -r -p "Choose a disk (1-${#disks[@]}): " choice
        if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#disks[@]})); then
            picked_disk=${disks[$((choice - 1))]}
            break
        fi
        printf 'Invalid choice: %s\n' "$choice" >&2
    done

    printf '\nHow should %s be partitioned?\n' "$picked_disk"
    printf '  1) Wipe and partition the whole disk (EFI + root) [default]\n'
    printf '  2) Install onto existing partitions (keep other partitions such as /home or /data)\n\n'
    local mode_choice
    read -r -p "Choose mode (1-2) [1]: " mode_choice
    mode_choice=${mode_choice:-1}

    if [[ $mode_choice == "2" ]]; then
        local -a parts=() part_labels=()
        local pname psize pfstype plabel
        while read -r pname psize pfstype plabel; do
            plabel=${plabel//\\x20/ }
            [[ -z $pname ]] && continue
            parts+=("/dev/${pname}")
            part_labels+=("/dev/${pname}  (${psize}, ${pfstype:-unformatted}${plabel:+, label=${plabel}})")
        done < <(lsblk -lnr -o NAME,SIZE,TYPE,FSTYPE,LABEL "$picked_disk" | awk '$3 == "part" { print $1, $2, $4, $5 }')

        ((${#parts[@]} >= 2)) || die "${picked_disk} does not have at least two existing partitions."
        printf '\nPartitions on %s:\n' "$picked_disk"
        for i in "${!parts[@]}"; do
            printf '  %d) %s\n' $((i + 1)) "${part_labels[$i]}"
        done
        printf '\n'
        while true; do
            read -r -p "Choose the ROOT partition to format (1-${#parts[@]}): " choice
            if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#parts[@]})); then
                root_part=${parts[$((choice - 1))]}
                break
            fi
            printf 'Invalid choice: %s\n' "$choice" >&2
        done
        while true; do
            read -r -p "Choose the EFI partition (1-${#parts[@]}): " choice
            if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#parts[@]})); then
                efi_part=${parts[$((choice - 1))]}
                [[ $efi_part != "$root_part" ]] && break
                printf 'EFI partition must be different from root partition.\n' >&2
            else
                printf 'Invalid choice: %s\n' "$choice" >&2
            fi
        done
        local fmt_ans
        read -r -p "Keep existing contents of ${efi_part}? [Y/n]: " fmt_ans
        if [[ ${fmt_ans:-Y} =~ ^[Yy]$ ]]; then
            format_efi=0
        else
            format_efi=1
        fi
    else
        target_disk=$picked_disk
    fi

    # Offer NVIDIA driver choice (Enter accepts default 'open').
    if ((! skip_cuda)); then
        printf '\nCUDA and NVIDIA GPU driver (installed over the network):\n'
        printf '  1) open         (default: Turing/Ampere/Ada/Hopper/Blackwell)\n'
        printf '  2) proprietary  (older GPUs too)\n'
        printf '  3) none         (CUDA toolkit only, no kernel driver)\n'
        printf '  4) skip         (skip CUDA and driver install)\n\n'
        local gpu_choice
        read -r -p "Choose GPU option (1-4) [1]: " gpu_choice
        case ${gpu_choice:-1} in
            1) nvidia_driver=open ;;
            2) nvidia_driver=proprietary ;;
            3) nvidia_driver=none ;;
            4) skip_cuda=1 ;;
            *) nvidia_driver=open ;;
        esac
    fi
}

if [[ -z $target_disk && -z $root_part ]]; then
    if [[ -t 0 && -t 1 ]]; then
        run_wizard
    else
        usage >&2
        die "specify --target DISK or --root-part PART --efi-part PART."
    fi
fi

# Auto-detect exported config bundle on the live medium if requested.
if ((auto_import)) && [[ -z $import_path ]]; then
    shopt -s nullglob
    candidates=(/run/initramfs/live/config/*.tar.gz)
    shopt -u nullglob
    if ((${#candidates[@]} == 1)); then
        import_path=${candidates[0]}
    elif ((${#candidates[@]} > 1)); then
        if [[ -t 0 && -t 1 ]]; then
            printf '\nConfig bundles found on the flash drive:\n'
            for i in "${!candidates[@]}"; do
                printf '  %d) %s\n' $((i + 1)) "$(basename -- "${candidates[$i]}")"
            done
            printf '  %d) Do not import any config\n\n' $((${#candidates[@]} + 1))
            while true; do
                read -r -p "Choose a config bundle (1-$((${#candidates[@]} + 1))): " choice
                if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#candidates[@]})); then
                    import_path=${candidates[$((choice - 1))]}
                    break
                elif [[ $choice == "$((${#candidates[@]} + 1))" ]]; then
                    import_path=
                    break
                fi
                printf 'Invalid choice: %s\n' "$choice" >&2
            done
        else
            printf 'Multiple config bundles found in /run/initramfs/live/config/:\n' >&2
            printf '  %s\n' "${candidates[@]}" >&2
            die "specify which bundle to import with --import, or pass --no-import."
        fi
    fi
fi

if [[ -n $import_path && ! -e $import_path ]]; then
    die "import path does not exist: $import_path"
fi

if [[ -n $target_disk ]]; then
    [[ -b $target_disk ]] || die "target disk is not a block device: $target_disk"
    check_not_live "$target_disk"
else
    [[ -b $root_part ]] || die "root partition is not a block device: $root_part"
    [[ -b $efi_part ]] || die "EFI partition is not a block device: $efi_part"
    check_not_live "$root_part"
    check_not_live "$efi_part"
fi

# Show installation plan and confirm.
printf '\nInstallation plan:\n'
if [[ -n $target_disk ]]; then
    printf '  Mode:         Wipe and partition whole disk %s (GPT)\n' "$target_disk"
    lsblk -d -o NAME,SIZE,MODEL "$target_disk" 2>/dev/null | sed 's/^/                /' || true
else
    printf '  Mode:         Install to existing partitions\n'
    printf '  Root part:    %s (will be formatted as %s)\n' "$root_part" "$root_fs"
    printf '  EFI part:     %s (%s)\n' "$efi_part" "$( ((format_efi)) && echo "will be formatted as FAT32" || echo "keep existing contents" )"
fi
printf '  Filesystem:   %s\n' "$root_fs"
printf '  Source image: %s\n' "$squashfs_path"
printf '  Config:       %s\n' "${import_path:-<none>}"
printf '  Accounts:     %s\n' "$( ((replace_accounts)) && echo "replace verbatim" || echo "merge UID/GID >= 1000 + root password" )"
if ((skip_cuda)); then
    printf '  CUDA/GPU:     skip\n'
else
    printf '  CUDA/GPU:     toolkit=%s, driver=%s (over network if not already in image)\n' "$cuda_version" "$nvidia_driver"
fi
printf '\n'

if ((! assume_yes)); then
    printf 'This will DESTROY data on the target %s. Type "yes" to continue: ' \
        "${target_disk:-$root_part}"
    read -r answer
    [[ $answer == "yes" ]] || die "aborted by user."
fi

work_dir=$(mktemp -d)
target_mnt="$work_dir/target"
import_stage="$work_dir/import"
mkdir -p "$target_mnt"

cleanup() {
    local rc=$?
    set +e
    for m in \
        "$target_mnt/sys/firmware/efi/efivars" \
        "$target_mnt/run" \
        "$target_mnt/sys" \
        "$target_mnt/proc" \
        "$target_mnt/dev/pts" \
        "$target_mnt/dev" \
        "$target_mnt/boot/efi" \
        "$target_mnt"; do
        if mountpoint -q "$m" 2>/dev/null; then
            umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
        fi
    done
    rm -rf --one-file-system -- "$work_dir"
    exit "$rc"
}
trap cleanup EXIT HUP INT TERM

# Return the Nth partition device path for a disk (handles /dev/sda1 and /dev/nvme0n1p1).
part_path() {
    local disk=$1 num=$2
    if [[ $disk == *[0-9] ]]; then
        printf '%sp%s\n' "$disk" "$num"
    else
        printf '%s%s\n' "$disk" "$num"
    fi
}

# 1. Partition and format.
if [[ -n $target_disk ]]; then
    info "Partitioning $target_disk (GPT: 512 MiB EFI + 2 MiB BIOS boot + root)"
    wipefs -a "$target_disk"
    parted -s "$target_disk" \
        mklabel gpt \
        mkpart ESP fat32 1MiB 513MiB \
        set 1 esp on \
        mkpart bios_grub 513MiB 515MiB \
        set 2 bios_grub on \
        mkpart root "$root_fs" 515MiB 100%
    partprobe "$target_disk" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2

    efi_part=$(part_path "$target_disk" 1)
    root_part=$(part_path "$target_disk" 3)
    format_efi=1
fi

if ((format_efi)); then
    info "Formatting EFI partition $efi_part as FAT32"
    mkfs.vfat -F 32 -n EFI "$efi_part"
fi

info "Formatting root partition $root_part as $root_fs"
if [[ $root_fs == xfs ]]; then
    mkfs.xfs -f -L root "$root_part"
else
    mkfs.ext4 -F -L root "$root_part"
fi

info "Mounting target root filesystem"
mount "$root_part" "$target_mnt"

# 2. Extract rootfs from squashfs onto the Linux root filesystem first so
# unsquashfs does not hit FAT32 permission/ownership limits on /boot/efi.
info "Extracting root filesystem from $squashfs_path"
unsquashfs -f -d "$target_mnt" "$squashfs_path"

# Move any EFI binaries shipped by RPMs out of /boot/efi, mount the ESP, then
# copy them onto the FAT32 partition.
efi_stage="$work_dir/efi-stage"
if [[ -d $target_mnt/boot/efi/EFI ]]; then
    mkdir -p "$efi_stage"
    mv "$target_mnt/boot/efi/EFI" "$efi_stage/EFI"
fi
mkdir -p "$target_mnt/boot/efi"
mount "$efi_part" "$target_mnt/boot/efi"
if [[ -d $efi_stage/EFI ]]; then
    cp -r --no-preserve=ownership,mode -- "$efi_stage/EFI" "$target_mnt/boot/efi/"
fi

# Remove installer-only artifacts from the installed root.
rm -rf -- "$target_mnt/installer-boot" "$target_mnt/.dockerenv"

# `docker export` leaves the empty /etc/hosts and /etc/hostname that Docker
# creates for every container. Replace them so the server resolves localhost and
# picks its own hostname. An imported config bundle overwrites them later.
if [[ ! -s $target_mnt/etc/hosts ]]; then
    printf '127.0.0.1   localhost localhost.localdomain\n::1         localhost localhost.localdomain\n' \
        > "$target_mnt/etc/hosts"
fi
[[ -s $target_mnt/etc/hostname ]] || rm -f -- "$target_mnt/etc/hostname"

# 3. Prepare imported config directory if provided.
import_root=
if [[ -n $import_path ]]; then
    if [[ -f $import_path ]]; then
        info "Unpacking config bundle $import_path"
        mkdir -p "$import_stage"
        tar --numeric-owner -xpzf "$import_path" -C "$import_stage"
        if [[ -d $import_stage/files ]]; then
            import_root="$import_stage/files"
        else
            import_root="$import_stage"
        fi
    elif [[ -d $import_path ]]; then
        if [[ -d $import_path/files ]]; then
            import_root="$import_path/files"
        else
            import_root="$import_path"
        fi
    fi
fi

# Merge UID/GID >= 1000 accounts and root's shadow hash from $import_root into $target_mnt.
merge_accounts() {
    local src_etc="$import_root/etc"
    local dst_etc="$target_mnt/etc"

    if ((replace_accounts)); then
        for f in passwd shadow group gshadow subuid subgid; do
            if [[ -f $src_etc/$f ]]; then
                cp -a -- "$src_etc/$f" "$dst_etc/$f"
            fi
        done
        return 0
    fi

    # Merge /etc/passwd (keep new system users < 1000, append imported users >= 1000).
    if [[ -f $src_etc/passwd ]]; then
        awk -F: '
            NR==FNR { seen[$1]=1; print; next }
            $3 >= 1000 && $1 != "nobody" && !($1 in seen) { print }
        ' "$dst_etc/passwd" "$src_etc/passwd" > "$dst_etc/passwd.new"
        mv -f -- "$dst_etc/passwd.new" "$dst_etc/passwd"
        chmod 644 "$dst_etc/passwd"
    fi

    # Merge /etc/shadow (import root password hash + entries for imported users >= 1000).
    if [[ -f $src_etc/shadow ]]; then
        local root_shadow
        root_shadow=$(awk -F: '$1 == "root" { print; exit }' "$src_etc/shadow" || true)
        awk -F: -v root_line="$root_shadow" '
            FNR==NR {
                if ($3 >= 1000 && $1 != "nobody") want[$1]=1
                next
            }
            FILENAME==ARGV[2] {
                if ($1 == "root" && root_line != "") {
                    print root_line
                } else {
                    print
                }
                seen[$1]=1
                next
            }
            ($1 in want) && !($1 in seen) { print }
        ' "$src_etc/passwd" "$dst_etc/shadow" "$src_etc/shadow" > "$dst_etc/shadow.new"
        mv -f -- "$dst_etc/shadow.new" "$dst_etc/shadow"
        chmod 000 "$dst_etc/shadow"
    fi

    # Merge /etc/group (keep new system groups < 1000, append imported groups >= 1000,
    # and preserve supplementary memberships of imported users in existing groups like wheel).
    if [[ -f $src_etc/group ]]; then
        awk -F: '
            BEGIN { OFS=":" }
            FNR==NR {
                if ($3 >= 1000 && $1 != "nobody") user[$1]=1
                next
            }
            FILENAME==ARGV[2] {
                # Record supplementary members from source group file for each group name.
                if ($4 != "") {
                    n = split($4, m, ",")
                    for (i = 1; i <= n; i++) {
                        if (m[i] in user) {
                            extra[$1] = (extra[$1] == "" ? m[i] : extra[$1] "," m[i])
                        }
                    }
                }
                if ($3 >= 1000 && $1 != "nobody") {
                    add_group[++ng] = $0
                    add_name[ng] = $1
                }
                next
            }
            {
                seen[$1] = 1
                if ($1 in extra) {
                    delete have
                    if ($4 != "") {
                        n = split($4, m, ",")
                        for (i = 1; i <= n; i++) have[m[i]] = 1
                    }
                    n = split(extra[$1], e, ",")
                    for (i = 1; i <= n; i++) {
                        if (!(e[i] in have)) {
                            $4 = ($4 == "" ? e[i] : $4 "," e[i])
                            have[e[i]] = 1
                        }
                    }
                }
                print
            }
            END {
                for (i = 1; i <= ng; i++) {
                    if (!(add_name[i] in seen)) print add_group[i]
                }
            }
        ' "$src_etc/passwd" "$src_etc/group" "$dst_etc/group" > "$dst_etc/group.new"
        mv -f -- "$dst_etc/group.new" "$dst_etc/group"
        chmod 644 "$dst_etc/group"
    fi

    # Merge /etc/gshadow for imported groups >= 1000.
    if [[ -f $src_etc/gshadow && -f $dst_etc/gshadow ]]; then
        awk -F: '
            FNR==NR {
                if ($3 >= 1000 && $1 != "nobody") want[$1]=1
                next
            }
            FILENAME==ARGV[2] {
                seen[$1]=1
                print
                next
            }
            ($1 in want) && !($1 in seen) { print }
        ' "$src_etc/group" "$dst_etc/gshadow" "$src_etc/gshadow" > "$dst_etc/gshadow.new"
        mv -f -- "$dst_etc/gshadow.new" "$dst_etc/gshadow"
        chmod 000 "$dst_etc/gshadow"
    fi

    for f in subuid subgid; do
        if [[ -f $src_etc/$f ]]; then
            cp -a -- "$src_etc/$f" "$dst_etc/$f"
        fi
    done
}

# 4. Generate /etc/fstab and import config.
root_uuid=$(blkid -s UUID -o value "$root_part")
efi_uuid=$(blkid -s UUID -o value "$efi_part")
[[ -n $root_uuid ]] || die "failed to read UUID of root partition $root_part"
[[ -n $efi_uuid ]] || die "failed to read UUID of EFI partition $efi_part"

info "Writing /etc/fstab"
{
    printf '# Generated by install-server on %s\n' "$(date -Is)"
    printf 'UUID=%s  /          %s    defaults  0 1\n' "$root_uuid" "$root_fs"
    printf 'UUID=%s  /boot/efi  vfat  umask=0077,shortname=winnt  0 2\n' "$efi_uuid"
} > "$target_mnt/etc/fstab"

if [[ -n $import_root ]]; then
    info "Importing server configuration from $import_path"
    merge_accounts

    # Append non-root, non-/boot/efi entries from imported fstab.
    if [[ -f $import_root/etc/fstab ]]; then
        cp -a -- "$import_root/etc/fstab" "$target_mnt/etc/fstab.imported"
        {
            printf '\n# Imported mount entries from previous installation:\n'
            awk '
                /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
                $2 == "/" || $2 == "/boot" || $2 == "/boot/efi" { next }
                { print }
            ' "$import_root/etc/fstab"
        } >> "$target_mnt/etc/fstab"

        # A missing mount point drops the first boot into emergency mode.
        while read -r mount_point; do
            [[ $mount_point == /* ]] && mkdir -p -- "$target_mnt$mount_point"
        done < <(awk '
            /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
            $2 == "/" || $2 == "/boot" || $2 == "/boot/efi" || $2 == "none" || $2 == "swap" { next }
            { print $2 }
        ' "$import_root/etc/fstab")
    fi

    # Copy remaining exported files (excluding accounts and fstab which we already merged).
    (
        cd "$import_root"
        while IFS= read -r -d '' rel; do
            rel=${rel#./}
            case $rel in
                etc/passwd|etc/shadow|etc/group|etc/gshadow|etc/subuid|etc/subgid|etc/fstab)
                    continue
                    ;;
            esac
            mkdir -p "$target_mnt/$(dirname -- "$rel")"
            cp -a -- "$rel" "$target_mnt/$rel"
        done < <(find . -mindepth 1 \( -type f -o -type l \) -print0)
    )

    # Enforce strict permissions required by NetworkManager and sshd.
    if [[ -d $target_mnt/etc/NetworkManager/system-connections ]]; then
        chmod 600 "$target_mnt/etc/NetworkManager/system-connections/"* 2>/dev/null || true
    fi
    shopt -s nullglob
    for k in "$target_mnt"/etc/ssh/ssh_host_*_key; do
        chmod 600 "$k"
    done
    for k in "$target_mnt"/etc/ssh/ssh_host_*.pub; do
        chmod 644 "$k"
    done
    shopt -u nullglob
fi

if [[ -n $override_hostname ]]; then
    printf '%s\n' "$override_hostname" > "$target_mnt/etc/hostname"
fi

# Apply optional CVMFS overrides to /etc/cvmfs/default.local.
if [[ -n $cvmfs_proxy || -n $cvmfs_quota ]]; then
    mkdir -p "$target_mnt/etc/cvmfs"
    touch "$target_mnt/etc/cvmfs/default.local"
    if [[ -n $cvmfs_proxy ]]; then
        if grep -qE '^CVMFS_HTTP_PROXY=' "$target_mnt/etc/cvmfs/default.local"; then
            sed -i -E "s|^CVMFS_HTTP_PROXY=.*|CVMFS_HTTP_PROXY=\"${cvmfs_proxy}\"|" "$target_mnt/etc/cvmfs/default.local"
        else
            printf 'CVMFS_HTTP_PROXY="%s"\n' "$cvmfs_proxy" >> "$target_mnt/etc/cvmfs/default.local"
        fi
    fi
    if [[ -n $cvmfs_quota ]]; then
        if grep -qE '^CVMFS_QUOTA_LIMIT=' "$target_mnt/etc/cvmfs/default.local"; then
            sed -i -E "s|^CVMFS_QUOTA_LIMIT=.*|CVMFS_QUOTA_LIMIT=${cvmfs_quota}|" "$target_mnt/etc/cvmfs/default.local"
        else
            printf 'CVMFS_QUOTA_LIMIT=%s\n' "$cvmfs_quota" >> "$target_mnt/etc/cvmfs/default.local"
        fi
    fi
fi

if [[ -n $ssh_key_file ]]; then
    mkdir -p "$target_mnt/root/.ssh"
    chmod 700 "$target_mnt/root/.ssh"
    cat "$ssh_key_file" >> "$target_mnt/root/.ssh/authorized_keys"
    chmod 600 "$target_mnt/root/.ssh/authorized_keys"
fi

# Ensure a fresh machine-id will be generated on first boot if not explicitly imported.
if [[ ! -s $target_mnt/etc/machine-id ]]; then
    : > "$target_mnt/etc/machine-id"
fi

# 5. Bind-mount virtual filesystems and configure initramfs + GRUB2 in chroot.
info "Preparing chroot environment"
mount --bind /dev "$target_mnt/dev"
mount --bind /dev/pts "$target_mnt/dev/pts"
mount -t proc proc "$target_mnt/proc"
mount -t sysfs sysfs "$target_mnt/sys"
mount --bind /run "$target_mnt/run"
if [[ -d /sys/firmware/efi/efivars ]]; then
    mount -t efivarfs efivarfs "$target_mnt/sys/firmware/efi/efivars" 2>/dev/null || true
fi

# Determine installed kernel version.
kver=$(find "$target_mnt/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n 1)
[[ -n $kver ]] || die "no kernel found under $target_mnt/lib/modules"

# Install CUDA toolkit (if missing) and NVIDIA GPU driver over the network inside
# the target chroot, using the live environment's DNS temporarily.
if ((! skip_cuda)) && [[ -x $target_mnt/usr/local/sbin/install-cuda ]]; then
    need_cuda_net=0
    [[ ! -f $target_mnt/usr/local/cuda/include/cuda_runtime.h ]] && need_cuda_net=1
    [[ $nvidia_driver != none && ! -f $target_mnt/etc/modprobe.d/blacklist-nouveau.conf ]] && need_cuda_net=1
    if ((need_cuda_net)); then
        info "Installing CUDA toolkit (${cuda_version}) and NVIDIA driver (${nvidia_driver}) over the network"
        saved_resolv=
        if [[ -e $target_mnt/etc/resolv.conf || -L $target_mnt/etc/resolv.conf ]]; then
            saved_resolv="$work_dir/target-resolv.conf"
            cp -a -- "$target_mnt/etc/resolv.conf" "$saved_resolv"
        fi
        if [[ -f /etc/resolv.conf ]]; then
            rm -f -- "$target_mnt/etc/resolv.conf"
            cp -L -- /etc/resolv.conf "$target_mnt/etc/resolv.conf"
        fi
        # The disk is already written, so a network failure here must not stop
        # the bootloader from being installed.
        if ! chroot "$target_mnt" /usr/local/sbin/install-cuda \
            --cuda-version "$cuda_version" \
            --nvidia-driver "$nvidia_driver" \
            --kver "$kver"; then
            printf 'warning: CUDA/NVIDIA installation failed. Run "install-cuda" on the booted server once it has network access.\n' >&2
        fi
        if [[ -n $saved_resolv ]]; then
            rm -f -- "$target_mnt/etc/resolv.conf"
            mv -f -- "$saved_resolv" "$target_mnt/etc/resolv.conf"
        fi
    fi
fi

info "Regenerating initramfs for kernel $kver"
chroot "$target_mnt" dracut --force --no-hostonly "/boot/initramfs-${kver}.img" "$kver"

# Configure GRUB2.
info "Configuring GRUB2 bootloader"
kernel_cmdline="root=UUID=${root_uuid} ro"
if [[ -f $target_mnt/etc/modprobe.d/blacklist-nouveau.conf ]]; then
    kernel_cmdline+=" rd.driver.blacklist=nouveau nouveau.modeset=0"
fi
cat > "$target_mnt/etc/default/grub" <<EOF
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="$(sed -nE 's/^NAME="?(.*[^"])"?$/\1/p' "$target_mnt/etc/os-release" | head -n 1)"
GRUB_DEFAULT=saved
GRUB_DISABLE_SUBMENU=true
GRUB_TERMINAL_OUTPUT="console"
GRUB_CMDLINE_LINUX="${kernel_cmdline}"
GRUB_DISABLE_RECOVERY="true"
GRUB_ENABLE_BLSCFG=false
EOF

chroot "$target_mnt" grub2-mkconfig -o /boot/grub2/grub.cfg

# Populate UEFI boot directory and fallback /EFI/BOOT/BOOTX64.EFI.
efi_vendor=
for v in almalinux rocky centos redhat; do
    if [[ -d $target_mnt/boot/efi/EFI/$v ]]; then
        efi_vendor=$v
        break
    fi
done
efi_vendor=${efi_vendor:-almalinux}

mkdir -p "$target_mnt/boot/efi/EFI/$efi_vendor" "$target_mnt/boot/efi/EFI/BOOT"
cp -f -- "$target_mnt/boot/grub2/grub.cfg" "$target_mnt/boot/efi/EFI/$efi_vendor/grub.cfg"
cp -f -- "$target_mnt/boot/grub2/grub.cfg" "$target_mnt/boot/efi/EFI/BOOT/grub.cfg"

# Copy shim and grubx64.efi into the ESP (shim-x64 and grub2-efi-x64 place them under /boot/efi/EFI).
for src in \
    "$target_mnt/boot/efi/EFI/$efi_vendor/shimx64.efi" \
    "$target_mnt/usr/lib/shim/"*/shimx64.efi; do
    if [[ -f $src ]]; then
        cp -f -- "$src" "$target_mnt/boot/efi/EFI/BOOT/BOOTX64.EFI"
        cp -f -- "$src" "$target_mnt/boot/efi/EFI/$efi_vendor/shimx64.efi" 2>/dev/null || true
        break
    fi
done
for src in \
    "$target_mnt/boot/efi/EFI/$efi_vendor/grubx64.efi" \
    "$target_mnt/boot/efi/EFI/BOOT/grubx64.efi"; do
    if [[ -f $src ]]; then
        cp -f -- "$src" "$target_mnt/boot/efi/EFI/BOOT/grubx64.efi"
        cp -f -- "$src" "$target_mnt/boot/efi/EFI/$efi_vendor/grubx64.efi" 2>/dev/null || true
        break
    fi
done

# Register UEFI NVRAM entry when booted under UEFI.
if [[ -d /sys/firmware/efi/efivars ]] && command -v efibootmgr >/dev/null 2>&1; then
    efi_disk=$(lsblk -no PKNAME "$efi_part" | head -n 1)
    efi_partnum=$(cat "/sys/class/block/$(basename -- "$efi_part")/partition" 2>/dev/null || echo 1)
    if [[ -n $efi_disk ]]; then
        efibootmgr --create \
            --disk "/dev/$efi_disk" \
            --part "$efi_partnum" \
            --label "Linux Server ($efi_vendor)" \
            --loader "\\EFI\\${efi_vendor}\\shimx64.efi" >/dev/null 2>&1 || true
    fi
fi

# Install legacy BIOS GRUB2 when partitioning a whole disk.
if [[ -n $target_disk && -x $target_mnt/usr/sbin/grub2-install ]]; then
    chroot "$target_mnt" grub2-install --target=i386-pc --recheck "$target_disk" >/dev/null 2>&1 || true
fi

# Ensure root has either a password hash or an authorized_keys file.
root_hash=$(awk -F: '$1 == "root" { print $2; exit }' "$target_mnt/etc/shadow" 2>/dev/null || true)
if [[ ( -z $root_hash || $root_hash == "!" || $root_hash == "*" || $root_hash == "!!" ) && ! -s $target_mnt/root/.ssh/authorized_keys ]]; then
    if [[ -t 0 ]]; then
        printf '\nNo root password or SSH key was imported. Set a root password now:\n'
        chroot "$target_mnt" passwd root
    else
        printf 'warning: root has no password or SSH key configured!\n' >&2
    fi
fi

# Trigger SELinux relabel on first boot if SELinux is enabled.
if [[ -f $target_mnt/etc/selinux/config ]] && ! grep -qE '^SELINUX=disabled' "$target_mnt/etc/selinux/config"; then
    touch "$target_mnt/.autorelabel"
fi

sync
info "Installation complete!"
printf 'Remove the flash drive and reboot into the new server installation.\n'
