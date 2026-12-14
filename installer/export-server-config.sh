#!/usr/bin/env bash
# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration

# Export configuration from an existing Linux server before reinstalling it
# with a container-derived server image.
#
# Run this script as root on the server you plan to replace. It writes a
# compressed tarball containing accounts (passwd, shadow, group, gshadow),
# sudoers, fstab, SSH host keys and config, hostname, network configuration,
# time/locale settings, and any extra paths you pass with --include.
#
# Copy the resulting tarball into the /config directory of the installer
# flash-drive partition (or pass it to install-server --import).

set -Eeuo pipefail

usage() {
    cat <<EOF
Usage: $(basename -- "$0") [options]

Export configuration from the current server into a tarball for install-server.

Options:
  -o, --output PATH      Output tarball path. When run from a mounted installer
                         flash drive (.../installer/export-server-config.sh),
                         defaults to .../config/server-config-<host>-<date>.tar.gz.
                         Otherwise defaults to ./server-config-<host>-<date>.tar.gz.
  -i, --include PATH     Extra file or directory to include (repeatable).
      --no-root-ssh      Do not include /root/.ssh.
      --include-machine-id
                         Include /etc/machine-id (omitted by default so the
                         new installation generates a fresh machine ID).
  -h, --help             Show this help message and exit.

Examples:
  sudo /mnt/usb/installer/$(basename -- "$0")
  sudo ./$(basename -- "$0") --include /etc/slurm
EOF
}

die() {
    printf 'error: %s\n' "$1" >&2
    if [[ -n ${2:-} ]]; then
        printf 'hint:  %s\n' "$2" >&2
    fi
    exit 1
}

output_path=
include_root_ssh=1
include_machine_id=0
declare -a extra_paths=()

while (($# > 0)); do
    case $1 in
        -o|--output)
            (($# >= 2)) || die "missing argument for $1"
            output_path=$2
            shift 2
            ;;
        -i|--include)
            (($# >= 2)) || die "missing argument for $1"
            extra_paths+=("$2")
            shift 2
            ;;
        --no-root-ssh)
            include_root_ssh=0
            shift
            ;;
        --include-machine-id)
            include_machine_id=1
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

((EUID == 0)) || die "this script must be run as root so it can read /etc/shadow and SSH host keys." \
    "Run it with sudo."

host_name=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo server)
date_stamp=$(date +%Y%m%d)
saved_to_usb_config=0
if [[ -z $output_path ]]; then
    script_parent=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd || true)
    if [[ -n $script_parent && -d "$script_parent/config" && -w "$script_parent/config" ]]; then
        output_path="${script_parent}/config/server-config-${host_name}-${date_stamp}.tar.gz"
        saved_to_usb_config=1
    else
        output_path="$(pwd)/server-config-${host_name}-${date_stamp}.tar.gz"
    fi
fi

out_dir=$(dirname -- "$output_path")
[[ -d $out_dir && -w $out_dir ]] || die "cannot write to output directory: $out_dir"

stage_dir=$(mktemp -d)
cleanup() {
    rm -rf -- "$stage_dir"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$stage_dir/files" "$stage_dir/meta"

# Copy a file or directory into $stage_dir/files preserving path, permissions,
# ownership and symlinks. Missing optional paths are skipped quietly.
stage_path() {
    local src=$1
    if [[ ! -e $src && ! -L $src ]]; then
        return 0
    fi
    local rel=${src#/}
    local dest_parent="$stage_dir/files/$(dirname -- "$rel")"
    mkdir -p "$dest_parent"
    cp -a -- "$src" "$stage_dir/files/$rel"
    printf '%s\n' "$src" >> "$stage_dir/meta/included-paths.txt"
}

# Standard server configuration paths.
standard_paths=(
    /etc/passwd
    /etc/shadow
    /etc/group
    /etc/gshadow
    /etc/subuid
    /etc/subgid
    /etc/sudoers
    /etc/sudoers.d
    /etc/fstab
    /etc/crypttab
    /etc/mdadm.conf
    /etc/hostname
    /etc/hosts
    /etc/ssh/sshd_config
    /etc/ssh/sshd_config.d
    /etc/NetworkManager/system-connections
    /etc/sysconfig/network-scripts
    /etc/systemd/network
    /etc/localtime
    /etc/locale.conf
    /etc/vconsole.conf
    /etc/chrony.conf
    /etc/cvmfs/default.local
)

for p in "${standard_paths[@]}"; do
    stage_path "$p"
done

# SSH host keys (glob expanded safely).
shopt -s nullglob
for key in /etc/ssh/ssh_host_*; do
    stage_path "$key"
done
shopt -u nullglob

# Include /etc/resolv.conf only when it is a regular file (not managed by systemd-resolved).
if [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf ]]; then
    stage_path /etc/resolv.conf
fi

if ((include_root_ssh)); then
    stage_path /root/.ssh
fi

if ((include_machine_id)); then
    stage_path /etc/machine-id
fi

for p in "${extra_paths[@]}"; do
    if [[ $p != /* ]]; then
        die "--include path must be absolute: $p"
    fi
    if [[ ! -e $p && ! -L $p ]]; then
        printf 'warning: --include path does not exist, skipping: %s\n' "$p" >&2
        continue
    fi
    stage_path "$p"
done

# Record metadata and disk layout snapshots for reference during installation.
{
    printf 'hostname=%s\n' "$host_name"
    printf 'exported_at=%s\n' "$(date -Is)"
    printf 'kernel=%s\n' "$(uname -r)"
    if [[ -f /etc/os-release ]]; then
        grep -E '^(NAME|VERSION|ID|VERSION_ID)=' /etc/os-release || true
    fi
} > "$stage_dir/meta/source.info"

if command -v lsblk >/dev/null 2>&1; then
    lsblk -f -o NAME,SIZE,FSTYPE,UUID,MOUNTPOINT > "$stage_dir/meta/lsblk.txt" 2>/dev/null || true
fi
if command -v blkid >/dev/null 2>&1; then
    blkid > "$stage_dir/meta/blkid.txt" 2>/dev/null || true
fi
if command -v ip >/dev/null 2>&1; then
    ip -br addr > "$stage_dir/meta/ip-addr.txt" 2>/dev/null || true
    ip route > "$stage_dir/meta/ip-route.txt" 2>/dev/null || true
fi

# Restrict permissions on the output archive because it contains /etc/shadow
# and SSH private host keys.
umask 077
tar --numeric-owner -cpzf "$output_path" -C "$stage_dir" files meta

printf 'Exported server configuration to %s\n' "$output_path"
printf 'Included paths (%d):\n' "$(wc -l < "$stage_dir/meta/included-paths.txt")"
sed 's/^/  /' "$stage_dir/meta/included-paths.txt"
if ((saved_to_usb_config)); then
    printf '\nSaved directly into the flash drive config directory. Unmount the flash drive,\n'
    printf 'boot the server from it, and run: install-server\n'
else
    printf '\nNext step: copy %s into the /config/ directory on your installer flash drive,\n' "$(basename -- "$output_path")"
    printf 'or pass it directly with: install-server --import <path>\n'
fi
