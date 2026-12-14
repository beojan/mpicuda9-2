#!/usr/bin/env bash
# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration

# Turn a local Docker container image into a bootable UEFI server installer
# that can be written to a single partition of a flash drive (or packaged as a
# directory bundle or Ventoy-compatible ISO).
#
# Usage: build-installer.sh [options] [image]
#   image  Local Docker image to convert, default <namespace>/mpicuda13:13.4.
#
# Environment:
#   BUILD_NETWORK  Docker network mode for build steps. Default: host.
#   WORK_ROOT      Directory for temporary output staging. Default: the
#                  directory that holds the output path.
#   NO_COLOR       Set to turn off colours.

set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "${script_dir}/common/ui.sh"

BUILD_NETWORK=${BUILD_NETWORK:-host}

die() {
    printf '%serror:%s %s\n' "${UI_RED}" "${UI_RESET}" "$1" >&2
    if [[ -n ${2:-} ]]; then
        printf '%shint:%s  %s\n' "${UI_YELLOW}" "${UI_RESET}" "$2" >&2
    fi
    exit 1
}

usage() {
    cat <<EOF
${UI_BOLD}Usage:${UI_RESET} $(basename -- "$0") [options] [image]

Convert a local Docker image into a bootable UEFI server installer for a
normal, mutable AlmaLinux/Rocky 9 installation.

${UI_BOLD}Arguments:${UI_RESET}
  image                Container to convert: mpich, ompi, mpich-cuda, or any
                       local Docker name:tag. Without an argument on a terminal,
                       a menu lists your local images.

${UI_BOLD}Options:${UI_RESET}
  -f, --format FMT     Output format (default: part-img):
                         part-img  Bootable FAT32 UEFI partition image to write
                                   onto a single partition of a flash drive.
                         dir       Directory tree to copy onto an existing
                                   FAT32 partition of a flash drive.
                         iso       Bootable UEFI ISO (for Ventoy or full USB).
  -o, --output PATH    Output file or directory path. Default depends on format:
                         part-img: ./server-installer.part.img
                         dir:      ./server-installer
                         iso:      ./server-installer.iso
  -c, --compression C  SquashFS compression: zstd (default, faster) or xz
                       (smaller, useful with --offline-cuda if nearing 4 GiB).
      --offline-cuda   Bake CUDA toolkit and NVIDIA driver into the installer
                       image instead of installing them over the network during
                       install-server.
      --cuda-version V CUDA toolkit version for --offline-cuda (e.g. 13.4 or
                       latest). Default: latest.
      --nvidia-driver D
                       NVIDIA kernel driver for --offline-cuda: open (default),
                       proprietary, or none.
      --label LABEL    Filesystem label (1-11 uppercase chars/digits/_).
                       Default: MPI_INSTALL.
      --no-firmware    Skip installing linux-firmware to reduce image size.
  -h, --help           Show this help message and exit.

${UI_BOLD}Environment:${UI_RESET}
  BUILD_NETWORK        Docker network mode for build steps. Default: host.
  WORK_ROOT            Staging directory on disk. Default: output directory.
  NO_COLOR             Set to turn off colours.

${UI_BOLD}Workflow:${UI_RESET}
  1. Build the installer:  ./$(basename -- "$0")
  2. Write it to a flash-drive partition (FAT32 / EFI System Partition).
  3. On the existing server, mount the flash drive and run its export script:
       sudo /mnt/usb/installer/export-server-config.sh
  4. Boot the server from the flash drive and run: install-server
EOF
}

format=part-img
output_path=
compression=zstd
offline_cuda=0
cuda_version=latest
nvidia_driver=open
fs_label=MPI_INSTALL
install_firmware=1
image_arg=

while (($# > 0)); do
    case $1 in
        -f|--format)
            (($# >= 2)) || die "missing argument for $1"
            format=$2
            shift 2
            ;;
        -o|--output)
            (($# >= 2)) || die "missing argument for $1"
            output_path=$2
            shift 2
            ;;
        -c|--compression)
            (($# >= 2)) || die "missing argument for $1"
            compression=$2
            shift 2
            ;;
        --offline-cuda)
            offline_cuda=1
            shift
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
        --label)
            (($# >= 2)) || die "missing argument for $1"
            fs_label=$2
            shift 2
            ;;
        --no-firmware)
            install_firmware=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            usage >&2
            die "unknown option: $1"
            ;;
        *)
            [[ -z $image_arg ]] || { usage >&2; die "expected at most one image argument, got extra: $1"; }
            image_arg=$1
            shift
            ;;
    esac
done

case $format in
    part-img|dir|iso) ;;
    *) die "unsupported format: $format" "Use part-img, dir, or iso." ;;
esac

case $compression in
    zstd|xz) ;;
    *) die "unsupported compression: $compression" "Use zstd or xz." ;;
esac

case $nvidia_driver in
    open|proprietary|none) ;;
    *) die "unsupported --nvidia-driver: $nvidia_driver" "Use open, proprietary, or none." ;;
esac

if [[ $cuda_version != latest && ! $cuda_version =~ ^[0-9]+[.-][0-9]+$ ]]; then
    die "invalid --cuda-version '${cuda_version}'." "Use 'latest' or major.minor (for example 13.4)."
fi

if [[ ! $fs_label =~ ^[A-Z0-9_-]{1,11}$ ]]; then
    die "invalid --label '${fs_label}'." "FAT32 volume labels must be 1-11 characters from A-Z, 0-9, _, -."
fi

if [[ -z $output_path ]]; then
    case $format in
        part-img) output_path="$(pwd)/server-installer.part.img" ;;
        dir)      output_path="$(pwd)/server-installer" ;;
        iso)      output_path="$(pwd)/server-installer.iso" ;;
    esac
fi

command -v docker >/dev/null ||
    die "docker is not on PATH." "This script builds the installer image inside Docker."
docker buildx version >/dev/null 2>&1 ||
    die "docker buildx is not available." "Install the buildx plugin, or check that the Docker daemon is running."

ns=$(image_namespace)
cuda_version_base=$(sed -nE 's/^FROM nvidia\/cuda:([0-9.]+)-.*/\1/p' "${script_dir}/mpich-cuda/Dockerfile" 2>/dev/null | head -n 1 || true)
cuda_tag=${cuda_version_base%.*}
cuda_tag=${cuda_tag:-13.4}

# Resolve short names (matching build-containers.sh) or prompt with a menu.
# Sets the global variable `image_ref` directly (not in a subshell) so TTY
# checks, prompts, and die() work normally.
image_ref=
resolve_image_ref() {
    local arg=$1
    case $arg in
        mpich)      image_ref="${ns}/mpialma9-2:latest"; return ;;
        ompi)       image_ref="${ns}/openmpialma9:latest"; return ;;
        mpich-cuda) image_ref="${ns}/mpicuda13:${cuda_tag}"; return ;;
        ?*)         image_ref="$arg"; return ;;
    esac

    if [[ ! -t 0 || ! -t 1 ]]; then
        image_ref="${ns}/mpicuda13:${cuda_tag}"
        return
    fi

    local -a candidates=() labels=()
    local -a known_tags=(
        "${ns}/mpialma9-2:latest"
        "${ns}/openmpialma9:latest"
        "${ns}/mpicuda13:${cuda_tag}"
    )
    local -a known_names=(
        "mpich        (CUDA-aware MPICH on AlmaLinux 9)"
        "ompi         (CUDA-aware OpenMPI 5 + ULFM on AlmaLinux 9)"
        "mpich-cuda   (MPICH + CUDA ${cuda_tag} on Rocky Linux 9)"
    )
    local i tag
    for i in "${!known_tags[@]}"; do
        tag=${known_tags[$i]}
        if docker image inspect "$tag" >/dev/null 2>&1; then
            candidates+=("$tag")
            labels+=("${known_names[$i]}  [${tag}]")
        fi
    done

    # Also include any other tagged local images not already listed.
    while IFS= read -r tag; do
        [[ -z $tag || $tag == *'<none>'* ]] && continue
        local dup=0 existing
        for existing in "${candidates[@]}"; do
            [[ $existing == "$tag" ]] && { dup=1; break; }
        done
        if ((! dup)); then
            candidates+=("$tag")
            labels+=("$tag")
        fi
    done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)

    if ((${#candidates[@]} == 0)); then
        die "no local Docker images found." "Build one first with ./build-containers.sh."
    fi

    printf '%sChoose a container image to turn into a server installer:%s\n\n' "$UI_BOLD" "$UI_RESET"
    for i in "${!candidates[@]}"; do
        printf '  %s%d)%s %s\n' "$UI_CYAN" $((i + 1)) "$UI_RESET" "${labels[$i]}"
    done
    printf '\n'

    local choice
    while true; do
        read -r -p "${UI_BOLD}Enter a number (1-${#candidates[@]}):${UI_RESET} " choice
        if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#candidates[@]})); then
            image_ref=${candidates[$((choice - 1))]}
            return
        fi
        printf '%sInvalid choice: %s%s\n' "$UI_RED" "$choice" "$UI_RESET" >&2
    done
}

resolve_image_ref "$image_arg"
readonly image_ref
readonly out_dir=$(dirname -- "$output_path")
readonly out_name=$(basename -- "$output_path")
readonly work_root=${WORK_ROOT:-"$out_dir"}

docker image inspect "${image_ref}" >/dev/null 2>&1 ||
    die "Docker image '${image_ref}' was not found in the local daemon." \
        "Build it with ./build-containers.sh, or run ./$(basename -- "$0") with no arguments to pick from local images."
[[ -d $out_dir && -w $out_dir ]] ||
    die "cannot write to output directory: ${out_dir}" "Set --output to a path in a writable directory."
[[ -d $work_root && -w $work_root ]] ||
    die "work directory is not writable: ${work_root}" "Set WORK_ROOT to a writable directory on disk."

readonly run_id="$$-$(date +%s)"
readonly rootfs_tag="server-installer-rootfs:${run_id}"
readonly packager_tag="server-installer-packager:${run_id}"
readonly work_dir=$(mktemp -d "${work_root}/.installer-build.XXXXXXXX")
export_cid=

cleanup() {
    local status=$?
    set +e
    ui_show_cursor
    [[ -n $export_cid ]] && docker rm -f "$export_cid" >/dev/null 2>&1
    docker image rm -f "$packager_tag" "$rootfs_tag" >/dev/null 2>&1
    rm -rf -- "$work_dir"
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

# Parse docker buildx --progress=plain logs into "<percent>|<label>".
buildx_progress() {
    awk '
    /^#[0-9]+ \[/ && match($0, /\[[^]]*[0-9]+\/[0-9]+\]/) {
        n = split(substr($0, RSTART + 1, RLENGTH - 2), a, " ")
        split(a[n], f, "/")
        stage = (n > 1) ? a[1] : "stage-0"
        total[stage] = f[2]
        if (f[1] > reached[stage]) reached[stage] = f[1] + 0
        label = substr($0, RSTART + RLENGTH + 1)
        sub(/^RUN /, "Running: ", label)
        sub(/^COPY /, "Copying: ", label)
        sub(/^FROM /, "Fetching base image: ", label)
    }
    END {
        t_all = 0; d_all = 0
        for (s in total) {
            t_all += total[s]
            d_all += (reached[s] > 0 ? reached[s] - 1 : 0)
        }
        if (t_all == 0) { print "|Preparing the build"; exit }
        pct = int(100 * d_all / t_all)
        if (pct > 99) pct = 99
        printf "%d|%s\n", pct, label
    }' "$1"
}

# Parse build-medium.sh + mksquashfs logs into "<percent>|<label>".
medium_progress() {
    local text pct label
    text=$(tr '\r' '\n' <"$1" | tail -n 40)
    pct=$(grep -oE '\][[:space:]]+[0-9]+/[0-9]+[[:space:]]+[0-9]+%' <<<"$text" | tail -n 1 | grep -oE '[0-9]+%$' | tr -d '%' || true)
    if [[ -n $pct ]]; then
        printf '%s|Compressing root filesystem\n' "$pct"
        return
    fi
    label=$(sed -nE 's/^INFO:[[:space:]]+(.*)/\1/p' <<<"$text" | tail -n 1 || true)
    printf '|%s\n' "${label:-Packaging installer medium}"
}

# 1. Build the bootable rootfs stage on top of the selected container image.
log_rootfs=$(mktemp -t "installer-rootfs.XXXXXX.log")
ui_run "Layering bootable server OS onto ${image_ref}" "$log_rootfs" buildx_progress \
    docker buildx build \
        --progress=plain \
        --network="$BUILD_NETWORK" \
        --target rootfs \
        --build-arg "BASE_IMAGE=${image_ref}" \
        --build-arg "INSTALL_FIRMWARE=${install_firmware}" \
        --build-arg "OFFLINE_CUDA=${offline_cuda}" \
        --build-arg "CUDA_VERSION=${cuda_version}" \
        --build-arg "NVIDIA_DRIVER=${nvidia_driver}" \
        --load \
        -f "${script_dir}/installer/Dockerfile" \
        -t "$rootfs_tag" \
        "$script_dir"

# 2. Build the lightweight packager stage (adds mtools + xorriso only).
log_pkg=$(mktemp -t "installer-packager.XXXXXX.log")
ui_run "Preparing installer medium packager" "$log_pkg" buildx_progress \
    docker buildx build \
        --progress=plain \
        --network="$BUILD_NETWORK" \
        --target packager \
        --build-arg "BASE_IMAGE=${image_ref}" \
        --build-arg "INSTALL_FIRMWARE=${install_firmware}" \
        --build-arg "OFFLINE_CUDA=${offline_cuda}" \
        --build-arg "CUDA_VERSION=${cuda_version}" \
        --build-arg "NVIDIA_DRIVER=${nvidia_driver}" \
        --load \
        -f "${script_dir}/installer/Dockerfile" \
        -t "$packager_tag" \
        "$script_dir"

# 3. Export the clean rootfs (no Docker runtime bind-mounts) and package it.
export_cid=$(docker create "$rootfs_tag" /bin/true)

package_medium() {
    docker export "$export_cid" | \
        docker run --rm -i \
            -v "${work_dir}:/out" \
            "$packager_tag" \
            /usr/local/bin/build-medium.sh \
                "$format" \
                "$out_name" \
                "$compression" \
                "$(id -u)" \
                "$(id -g)" \
                "$fs_label"
}

log_med=$(mktemp -t "installer-medium.XXXXXX.log")
ui_run "Building ${format} installer medium (${out_name})" "$log_med" medium_progress \
    package_medium

# 4. Move the finished artifact into place.
if [[ $format == dir ]]; then
    rm -rf -- "$output_path"
    mv -fT -- "${work_dir}/${out_name}" "$output_path"
else
    mv -fT -- "${work_dir}/${out_name}" "$output_path"
fi

printf '\nWrote %s%s%s\n\n' "${UI_BOLD}" "$output_path" "${UI_RESET}"
printf '%sNext steps:%s\n' "${UI_BOLD}" "${UI_RESET}"
case $format in
    part-img)
        cat <<EOF
  1. Write this partition image onto a single partition of your flash drive
     (for example /dev/sdX2, sized at least as large as the image, with GPT
     type "EFI System Partition" or MBR type 0xEF / 0x0C):
       sudo dd if=${output_path} of=/dev/sdXN bs=4M status=progress conv=fsync

  2. Before wiping the server, mount that flash-drive partition on the running
     server and run its export script (it automatically saves into /config/ on
     the flash drive):
       sudo /mnt/usb/installer/export-server-config.sh

  3. Boot the server from that flash drive in UEFI mode, then run:
       install-server
EOF
        ;;
    dir)
        cat <<EOF
  1. Copy the contents of ${output_path}/ onto a FAT32 partition labelled
     ${fs_label} on your flash drive (set its GPT type to EFI System Partition):
       cp -a ${output_path}/. /mnt/usb/

  2. Before wiping the server, mount that flash-drive partition on the running
     server and run its export script (it automatically saves into /config/ on
     the flash drive):
       sudo /mnt/usb/installer/export-server-config.sh

  3. Boot the server from that flash drive in UEFI mode, then run:
       install-server
EOF
        ;;
    iso)
        cat <<EOF
  1. Copy ${output_path} onto a Ventoy partition on your flash drive (or write
     it to a dedicated USB drive with dd).

  2. Before wiping the server, export its existing config:
       sudo ./installer/export-server-config.sh -o server-config.tar.gz

  3. Boot the server from the ISO in UEFI mode, then run:
       install-server --target /dev/nvme0n1 --import /path/to/server-config.tar.gz
EOF
        ;;
esac
