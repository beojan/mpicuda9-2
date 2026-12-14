#!/usr/bin/env bash
# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration

# Install the NVIDIA CUDA toolkit (if not already present) and NVIDIA GPU
# kernel driver from NVIDIA's official RHEL 9 repository.
#
# Called either during `install-server` (over the network in the target chroot,
# the default) or during `build-installer.sh --offline-cuda`.

set -Eeuo pipefail

cuda_version=latest
nvidia_driver=open
kver=

while (($# > 0)); do
    case $1 in
        --cuda-version)
            cuda_version=${2:?missing argument for --cuda-version}
            shift 2
            ;;
        --nvidia-driver)
            nvidia_driver=${2:?missing argument for --nvidia-driver}
            shift 2
            ;;
        --kver)
            kver=${2:?missing argument for --kver}
            shift 2
            ;;
        *)
            printf 'error: unknown option: %s\n' "$1" >&2
            exit 1
            ;;
    esac
done

case $nvidia_driver in
    open|proprietary|none) ;;
    *)
        printf 'error: unsupported --nvidia-driver %s (expected open, proprietary, or none)\n' "$nvidia_driver" >&2
        exit 1
        ;;
esac

if [[ -z $kver ]]; then
    kver=$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n 1)
fi
[[ -n $kver ]] || { printf 'error: no kernel found under /lib/modules\n' >&2; exit 1; }

need_toolkit=0
if [[ ! -f /usr/local/cuda/include/cuda_runtime.h ]]; then
    need_toolkit=1
fi

need_driver=0
if [[ $nvidia_driver != none && ! -f /etc/modprobe.d/blacklist-nouveau.conf ]]; then
    need_driver=1
fi

if ((need_toolkit == 0 && need_driver == 0)); then
    printf 'CUDA toolkit and NVIDIA driver are already installed; skipping.\n'
    exit 0
fi

if [[ ! -f /etc/yum.repos.d/cuda-rhel9.repo ]]; then
    dnf config-manager --add-repo \
        https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/cuda-rhel9.repo
fi
dnf clean expire-cache

if ((need_toolkit)); then
    if [[ $cuda_version == latest ]]; then
        cuda_pkg="cuda-toolkit"
    else
        cuda_pkg="cuda-toolkit-${cuda_version//./-}"
    fi
    dnf -y install "$cuda_pkg"
fi

if ((need_driver)); then
    dnf -y install dkms
    case $nvidia_driver in
        open)
            dnf module -y enable nvidia-driver:open-dkms
            dnf -y install nvidia-open
            ;;
        proprietary)
            dnf module -y enable nvidia-driver:latest-dkms
            dnf -y install cuda-drivers
            ;;
    esac
    dkms autoinstall -k "$kver"
    printf 'blacklist nouveau\noptions nouveau modeset=0\n' > /etc/modprobe.d/blacklist-nouveau.conf
fi

if [[ -d /usr/local/cuda/lib64 ]]; then
    printf '/usr/local/cuda/lib64\n' > /etc/ld.so.conf.d/cuda.conf
    /sbin/ldconfig
fi

dnf clean all
