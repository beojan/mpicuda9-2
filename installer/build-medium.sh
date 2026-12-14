#!/usr/bin/env bash
# Copyright (C) 2002-2026 CERN for the benefit of the ATLAS collaboration

# Assemble the bootable server installer medium inside the packager container.
# Reads the clean rootfs tar stream (from `docker export`) on stdin and writes
# the requested output format (part-img, dir, or iso) into /out.
#
# Usage:
#   build-medium.sh <format> <output_name> <compression> <owner_uid> <owner_gid> [label]

set -Eeuo pipefail

format=${1:?missing format (part-img|dir|iso)}
output_name=${2:?missing output name}
compression=${3:-zstd}
owner_uid=${4:-0}
owner_gid=${5:-0}
fs_label=${6:-MPI_INSTALL}

build_root="/tmp/medium-build"
rootfs_dir="$build_root/rootfs"
medium_dir="$build_root/medium"
rm -rf -- "$build_root"
mkdir -p "$rootfs_dir" "$medium_dir/EFI/BOOT" "$medium_dir/boot" "$medium_dir/LiveOS" "$medium_dir/config" "$medium_dir/installer"

echo "INFO: Extracting exported rootfs"
tar --numeric-owner -xpf - -C "$rootfs_dir"

# Copy kernel and live initramfs to the boot medium, then remove /installer-boot
# from the rootfs before compressing it into squashfs.img.
echo "INFO: Preparing kernel, live initramfs, and UEFI bootloader"
[[ -f $rootfs_dir/installer-boot/vmlinuz ]] || { echo "error: missing /installer-boot/vmlinuz" >&2; exit 1; }
[[ -f $rootfs_dir/installer-boot/initramfs-live.img ]] || { echo "error: missing /installer-boot/initramfs-live.img" >&2; exit 1; }

cp -a -- "$rootfs_dir/installer-boot/vmlinuz" "$medium_dir/boot/vmlinuz"
cp -a -- "$rootfs_dir/installer-boot/initramfs-live.img" "$medium_dir/boot/initramfs.img"
rm -rf -- "$rootfs_dir/installer-boot"

# Copy helper scripts onto the medium so they can be run directly from the
# mounted flash-drive partition on an existing server before rebooting.
cp -a -- "$rootfs_dir/usr/local/sbin/export-server-config" "$medium_dir/installer/export-server-config.sh"
cp -a -- "$rootfs_dir/usr/local/sbin/install-server" "$medium_dir/installer/install-server.sh"
cat > "$medium_dir/config/README.txt" <<'EOF'
Place a server-config-*.tar.gz archive created by export-server-config.sh in
this directory. When you boot the server from this flash drive and run
install-server, it will automatically detect and import the archive.
EOF

# Locate shim and grubx64.efi inside the rootfs.
shim_efi=
grub_efi=
for p in \
    "$rootfs_dir"/boot/efi/EFI/*/shimx64.efi \
    "$rootfs_dir"/usr/lib/shim/*/shimx64.efi; do
    if [[ -f $p ]]; then
        shim_efi=$p
        break
    fi
done
for p in \
    "$rootfs_dir"/boot/efi/EFI/*/grubx64.efi \
    "$rootfs_dir"/boot/efi/EFI/BOOT/grubx64.efi; do
    if [[ -f $p ]]; then
        grub_efi=$p
        break
    fi
done
[[ -n $shim_efi ]] || { echo "error: shimx64.efi not found in rootfs" >&2; exit 1; }
[[ -n $grub_efi ]] || { echo "error: grubx64.efi not found in rootfs" >&2; exit 1; }

cp -f -- "$shim_efi" "$medium_dir/EFI/BOOT/BOOTX64.EFI"
cp -f -- "$grub_efi" "$medium_dir/EFI/BOOT/grubx64.efi"

# Write GRUB configuration. Place copies in /EFI/BOOT and vendor directories so
# signed EL9 grubx64.efi always finds it regardless of its compiled-in prefix.
grub_cfg="$medium_dir/EFI/BOOT/grub.cfg"
cat > "$grub_cfg" <<EOF
set default="0"
set timeout=5

search --no-floppy --label --set=root ${fs_label}

menuentry "Install Server (Live Installer)" {
    linux /boot/vmlinuz root=live:LABEL=${fs_label} rd.live.image rd.live.dir=/LiveOS rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1 installer.live=1 quiet
    initrd /boot/initramfs.img
}

menuentry "Install Server (Verbose / Debug)" {
    linux /boot/vmlinuz root=live:LABEL=${fs_label} rd.live.image rd.live.dir=/LiveOS rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1 installer.live=1
    initrd /boot/initramfs.img
}
EOF

for vendor in almalinux rocky centos redhat; do
    mkdir -p "$medium_dir/EFI/$vendor"
    cp -f -- "$grub_cfg" "$medium_dir/EFI/$vendor/grub.cfg"
done
mkdir -p "$medium_dir/boot/grub2"
cp -f -- "$grub_cfg" "$medium_dir/boot/grub2/grub.cfg"

# Compress the rootfs into LiveOS/squashfs.img.
echo "INFO: Compressing root filesystem with ${compression}"
case $compression in
    zstd)
        mksquashfs "$rootfs_dir" "$medium_dir/LiveOS/squashfs.img" \
            -comp zstd -Xcompression-level 15 -b 1M -noappend
        ;;
    xz)
        mksquashfs "$rootfs_dir" "$medium_dir/LiveOS/squashfs.img" \
            -comp xz -b 1M -Xbcj x86 -noappend
        ;;
    *)
        echo "error: unsupported compression: $compression (expected zstd or xz)" >&2
        exit 1
        ;;
esac

# Free extracted rootfs space before creating the final image.
rm -rf -- "$rootfs_dir"

squash_bytes=$(stat -c '%s' "$medium_dir/LiveOS/squashfs.img")
fat32_limit=$((4294967295))

case $format in
    part-img)
        if ((squash_bytes >= fat32_limit)); then
            echo "error: LiveOS/squashfs.img is $((squash_bytes / 1048576)) MiB, which exceeds FAT32's 4095 MiB file size limit." >&2
            echo "hint:  Retry with --compression xz, or use --format iso." >&2
            exit 1
        fi

        echo "INFO: Creating FAT32 UEFI bootable partition image"
        total_kb=$(du -sk "$medium_dir" | awk '{print $1}')
        # Add 128 MiB headroom for FAT tables and user config bundles in /config/.
        img_mb=$(( (total_kb / 1024) + 128 ))
        out_img="/out/${output_name}"
        rm -f -- "$out_img"
        truncate -s "${img_mb}M" "$out_img"
        mkfs.vfat -F 32 -n "$fs_label" "$out_img" >/dev/null

        # Populate the FAT32 image unprivileged using mtools.
        export MTOOLS_SKIP_CHECK=1
        mcopy -i "$out_img" -s "$medium_dir"/* ::/

        chown "${owner_uid}:${owner_gid}" "$out_img"
        ;;

    dir)
        echo "INFO: Writing installer directory bundle"
        out_dir="/out/${output_name}"
        rm -rf -- "$out_dir"
        mkdir -p "$out_dir"
        cp -a -- "$medium_dir"/. "$out_dir"/
        chown -R "${owner_uid}:${owner_gid}" "$out_dir"
        ;;

    iso)
        echo "INFO: Creating bootable UEFI ISO image"
        # Build a small EFI System Partition image for El Torito UEFI boot.
        efi_img="$build_root/efiboot.img"
        truncate -s 16M "$efi_img"
        mkfs.vfat -F 16 -n EFIBOOT "$efi_img" >/dev/null
        export MTOOLS_SKIP_CHECK=1
        mcopy -i "$efi_img" -s "$medium_dir/EFI" ::/

        out_iso="/out/${output_name}"
        rm -f -- "$out_iso"
        xorriso -as mkisofs \
            -iso-level 3 \
            -V "$fs_label" \
            -J -R \
            -e efiboot.img \
            -no-emul-boot \
            -isohybrid-gpt-basdat \
            -o "$out_iso" \
            -graft-points \
            "efiboot.img=$efi_img" \
            "/=$medium_dir"
        chown "${owner_uid}:${owner_gid}" "$out_iso"
        ;;

    *)
        echo "error: unsupported format: $format (expected part-img, dir, or iso)" >&2
        exit 1
        ;;
esac

echo "INFO: Finished creating ${output_name}"
