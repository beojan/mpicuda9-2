# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration
#
# Layer a bootable EL9 server OS (kernel, systemd, dracut, GRUB2, SSH,
# NetworkManager, and the live server installer) onto an existing container
# image without rebuilding its MPI/CUDA payload.

ARG BASE_IMAGE
FROM ${BASE_IMAGE} AS rootfs

ARG INSTALL_FIRMWARE=1
ARG OFFLINE_CUDA=0
ARG CUDA_VERSION=latest
ARG NVIDIA_DRIVER=open
USER root

# Install kernel, initramfs/live-boot tools, disk utilities, GRUB2 (UEFI+BIOS),
# and standard server services. Avoid a broad `dnf update` so container-built
# libraries and pinned packages stay intact.
RUN dnf -y install \
      kernel kernel-modules kernel-devel kernel-headers \
      systemd systemd-udev dbus polkit chrony \
      dracut dracut-live dracut-squash squashfs-tools \
      dosfstools e2fsprogs xfsprogs parted gdisk lvm2 mdadm \
      grub2-efi-x64 grub2-efi-x64-modules \
      grub2-pc grub2-pc-modules \
      grub2-tools grub2-tools-extra \
      shim-x64 efibootmgr \
      NetworkManager openssh-server openssh-clients \
      sudo passwd shadow-utils \
      util-linux findutils gawk tar gzip rsync \
      iproute iputils kbd pciutils usbutils && \
    if [ "${INSTALL_FIRMWARE}" = "1" ]; then \
      dnf -y install linux-firmware; \
    fi && \
    dnf clean all

# Install server installer, config-export, and CUDA helper scripts.
COPY --chown=root:root --chmod=755 installer/install-server.sh /usr/local/sbin/install-server
COPY --chown=root:root --chmod=755 installer/export-server-config.sh /usr/local/sbin/export-server-config
COPY --chown=root:root --chmod=755 installer/install-cuda.sh /usr/local/sbin/install-cuda

# Optionally bake CUDA toolkit + NVIDIA driver into the image (for offline
# installs). By default install-server installs them over the network instead
# so the flash-drive image stays compact.
RUN if [ "${OFFLINE_CUDA}" = "1" ]; then \
      /usr/local/sbin/install-cuda \
        --cuda-version "${CUDA_VERSION}" \
        --nvidia-driver "${NVIDIA_DRIVER}"; \
    fi

# Guard /etc/profile.d/container-date.sh so starship only initializes in
# interactive bash shells (preventing non-interactive ssh/scp/sh breakage),
# and expose /usr/local/cuda/bin on PATH when present.
RUN printf '%s\n' \
      'if [ -d /usr/local/cuda/bin ]; then' \
      '    export PATH="/usr/local/cuda/bin:$PATH"' \
      'fi' > /etc/profile.d/cuda-path.sh && \
    if [ -f /etc/profile.d/container-date.sh ]; then \
      printf '%s\n' \
        'if [ -n "${BASH_VERSION:-}" ] && [[ $- == *i* ]]; then' \
        '    source /etc/startup.sh' \
        'fi' > /etc/profile.d/container-date.sh; \
    fi

# Install CernVM-FS (CVMFS) client with the standard ATLAS autofs configuration.
# In a Docker build systemd is not PID 1, so `cvmfs_config setup` may warn when
# trying to restart autofs; verify that the autofs map was written.
RUN dnf -y install https://ecsft.cern.ch/dist/cvmfs/cvmfs-release/cvmfs-release-latest.noarch.rpm && \
    dnf -y install cvmfs cvmfs-config-default autofs && \
    dnf clean all && \
    (cvmfs_config setup || true) && \
    (test -f /etc/auto.master.d/cvmfs.autofs || grep -q '/cvmfs' /etc/auto.master) && \
    cat <<'EOF' > /etc/cvmfs/default.local
# ATLAS CVMFS client configuration.
# Replaced automatically if /etc/cvmfs/default.local is imported from an
# existing server during install-server.
CVMFS_REPOSITORIES=atlas.cern.ch,atlas-condb.cern.ch,atlas-nightlies.cern.ch,sft.cern.ch,grid.cern.ch
CVMFS_HTTP_PROXY="auto;DIRECT"
CVMFS_QUOTA_LIMIT=20000
EOF

# Enable standard server services.
RUN systemctl enable sshd.service NetworkManager.service chronyd.service autofs.service && \
    systemctl set-default multi-user.target

# Add a systemd generator that enables root auto-login on tty1 and prints an
# installer welcome banner ONLY when booted with installer.live=1 on the kernel
# command line. On the installed server this generator does nothing.
RUN mkdir -p /usr/lib/systemd/system-generators && \
    cat <<'EOF' > /usr/lib/systemd/system-generators/live-installer-generator
#!/bin/sh
grep -qw 'installer.live=1' /proc/cmdline || exit 0
normal_dir="${1:-/run/systemd/generator}"
mkdir -p "${normal_dir}/getty@tty1.service.d"
cat <<'DROPIN' > "${normal_dir}/getty@tty1.service.d/live-autologin.conf"
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -- \\u' --noclear --autologin root %I $TERM
DROPIN
mkdir -p /run/motd.d
cat <<'MOTD' > /run/motd.d/10-server-installer.conf

========================================================================
  Live Server Installer Environment
========================================================================
  Run "install-server" to start the guided installer.
  (Run "install-server --help" for non-interactive options.)
========================================================================

MOTD
EOF
    chmod 755 /usr/lib/systemd/system-generators/live-installer-generator

# Build both the target server initramfs and the live-boot installer initramfs.
RUN set -euo pipefail; \
    kver=$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n 1); \
    test -n "$kver"; \
    if [ ! -f "/boot/vmlinuz-${kver}" ] && [ -f "/lib/modules/${kver}/vmlinuz" ]; then \
      cp -a "/lib/modules/${kver}/vmlinuz" "/boot/vmlinuz-${kver}"; \
    fi; \
    mkdir -p /installer-boot; \
    cp -a "/boot/vmlinuz-${kver}" /installer-boot/vmlinuz; \
    dracut --no-hostonly --force "/boot/initramfs-${kver}.img" "${kver}"; \
    dracut --no-hostonly \
      --add "dmsquash-live" \
      --add-drivers "squashfs overlay vfat nls_cp437 nls_iso8859-1 ext4 xfs usb-storage uas sd_mod ahci nvme virtio_blk virtio_pci virtio_scsi" \
      --force /installer-boot/initramfs-live.img "${kver}"; \
    rm -rf /root/.cache /tmp/* /var/cache/dnf /var/cache/yum

# Packaging stage used only on the build host to assemble the flash-drive
# partition image, directory bundle, or ISO. Never installed on the server.
FROM rootfs AS packager
RUN dnf -y install mtools xorriso && dnf clean all
COPY --chown=root:root --chmod=755 installer/build-medium.sh /usr/local/bin/build-medium.sh
