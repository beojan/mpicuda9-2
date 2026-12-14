# Installing a Container on a Server

This guide explains how to turn one of the local Docker images from this repository into a bootable UEFI flash-drive installer, export configuration from an existing server, and install a normal, mutable AlmaLinux or Rocky Linux 9 system onto bare-metal hardware.

The installed server keeps the container's MPI stack and tools, adds a Linux kernel, `systemd`, GRUB2, `sshd`, `NetworkManager`, and ATLAS CVMFS (configured with `autofs`), and installs the CUDA toolkit and NVIDIA GPU driver over the network during installation.

## Prerequisites

- **Build machine**: Docker with the `buildx` plugin and a local image built with `./build-containers.sh` (list available images with `docker image ls`). You do not need root privileges on the build machine to create the installer image.
- **Flash drive**: A USB drive with a free partition large enough to hold the installer image (typically 2 to 4 GiB, formatted or overwritten as FAT32). Other partitions on the same flash drive are left untouched.
- **Target server**: A 64-bit x86 server that boots in UEFI mode, with network access during installation to download the CUDA toolkit and NVIDIA driver (unless you build an offline image with `--offline-cuda`).

## Step 1: Build the installer image

On your build machine, run `build-installer.sh` with no arguments to pick one of your local Docker images from a menu:

```bash
./build-installer.sh
```

You can also pass a short name (`mpich`, `ompi`, or `mpich-cuda`, matching `./build-containers.sh`) or any local Docker `name:tag`:

```bash
./build-installer.sh ompi
```

By default (`--format part-img`), it writes a single-partition FAT32 UEFI image named `server-installer.part.img` in the current directory.

Common build options:

- `--format dir`: Write the installer files into a directory (`./server-installer`) so you can copy them onto an existing FAT32 partition instead of using `dd`.
- `--format iso`: Build a bootable UEFI ISO (`./server-installer.iso`) for Ventoy or a dedicated USB drive.
- `--offline-cuda`: Bake the CUDA toolkit and NVIDIA driver into the flash-drive image for servers without internet access during installation. Because `build-installer.sh` compresses the OS filesystem into a single `LiveOS/squashfs.img` file, it will stop with an error if that file exceeds FAT32's 4 GiB limit. If that happens, re-run with `--compression xz` or `--format iso`.
- `--no-firmware`: Skip `linux-firmware` to make the image smaller (useful for virtual machines).

## Step 2: Write the installer to a flash-drive partition

Plug in your flash drive and identify the target partition (for example `/dev/sdb2`):

```bash
lsblk -o NAME,SIZE,FSTYPE,PARTTYPENAME,MOUNTPOINT
```

Make sure that partition is unmounted and at least as large as `server-installer.part.img`. Check the image size with `ls -lh server-installer.part.img`.

Write the image to that single partition (replace `/dev/sdX` with your flash drive and `N` with the partition number):

```bash
sudo umount /dev/sdXN 2>/dev/null || true
sudo dd if=server-installer.part.img of=/dev/sdXN bs=4M status=progress conv=fsync
```

Set the partition's GPT flag to EFI System Partition so UEFI firmware can boot from it:

```bash
sudo parted /dev/sdX set N esp on
```

If you used `--format dir` instead of the default `--format part-img`, label an existing FAT32 partition `MPI_INSTALL`, mark it as an EFI System Partition, mount it, copy the files, and unmount it:

```bash
sudo fatlabel /dev/sdXN MPI_INSTALL
sudo parted /dev/sdX set N esp on
sudo mkdir -p /mnt/usb
sudo mount /dev/sdXN /mnt/usb
sudo cp -a server-installer/. /mnt/usb/
sudo umount /mnt/usb
```

## Step 3: Export configuration from the existing server

Before wiping the server, save its existing accounts, `/etc/fstab`, SSH host keys, network configuration, and `/etc/cvmfs/default.local`.

Plug the flash drive into the running server, mount the installer partition, and run the export script stored on it:

```bash
sudo mkdir -p /mnt/usb
sudo mount /dev/sdXN /mnt/usb
sudo /mnt/usb/installer/export-server-config.sh
```

Because the script runs from the flash drive, it automatically saves the archive into `/mnt/usb/config/server-config-<hostname>-<date>.tar.gz`. Use `--include PATH` (repeatable) to save extra files or directories, such as `/etc/slurm` or `/etc/exports`:

```bash
sudo /mnt/usb/installer/export-server-config.sh --include /etc/slurm
```

The archive is written with `0600` permissions because it contains `/etc/shadow` and private SSH host keys. Unmount the flash drive when the command finishes:

```bash
sudo umount /mnt/usb
```

## Step 4: Boot from the flash drive and install

1. Reboot the server, open the UEFI boot menu, and boot from the flash drive.
2. Select **Install Server (Live Installer)** at the GRUB menu. The live environment logs in automatically as `root` on `tty1`.
3. Check that the server has network access for installing CUDA and the NVIDIA driver:

   ```bash
   ip -br addr
   ping -c 1 developer.download.nvidia.com
   ```

   If the network is not configured automatically via DHCP, configure it with `nmcli` (for example `nmcli dev status` and `nmcli con up ...`).
4. Run `install-server` to start the guided menu:

   ```bash
   install-server
   ```

   The menu lists your internal disks (excluding the live flash drive), lets you choose between wiping a whole disk or reusing existing partitions (such as keeping `/home` or `/data`), picks the NVIDIA GPU driver option, and automatically finds any config archive saved in `/config/` on the flash drive (or lets you pick if there are several). It prints the full plan and asks you to type `yes` before touching any disk.

   For non-interactive installs, you can pass flags directly:

   ```bash
   # Wipe and partition a whole disk
   install-server --target /dev/nvme0n1

   # Install onto existing root and EFI partitions
   install-server --root-part /dev/nvme0n1p2 --efi-part /dev/nvme0n1p1 --no-format-efi
   ```

### How configuration import works

- **Accounts**: By default, `install-server` keeps system accounts (`UID`/`GID` below 1000) from the new image, merges regular users and groups (`UID`/`GID` 1000 and above) along with supplementary group memberships (such as `wheel`), and imports `root`'s password hash. Pass `--replace-accounts` to copy `/etc/passwd`, `shadow`, `group`, and `gshadow` verbatim instead.
- **`/etc/fstab`**: Fresh UUID entries are written for `/` and `/boot/efi`, and all other mount entries (data disks, `/home`, NFS mounts, swap) are copied from the exported `fstab`, except an old `/boot`, which would hide the new kernel. Missing mount points are created. The original file is kept at `/etc/fstab.imported`.
- **Other settings**: SSH host keys, `sshd_config`, `sudoers`, `hostname`, `hosts`, NetworkManager connections, timezone/locale, `/root/.ssh`, `/etc/cvmfs/default.local`, and any `--include` paths are restored automatically.

### Useful `install-server` options

- `--cuda-version 13.4`: Pin a specific CUDA toolkit version instead of `latest` (ignored if the container already includes `/usr/local/cuda`).
- `--nvidia-driver open|proprietary|none`: Choose the NVIDIA kernel driver (`open` is the default for Turing/Ampere/Ada/Hopper/Blackwell GPUs; use `proprietary` for older GPUs or `none` for toolkit only).
- `--skip-cuda`: Skip installing CUDA and the NVIDIA driver.
- `--cvmfs-proxy "http://squid.example:3128;DIRECT"`: Override `CVMFS_HTTP_PROXY` in `/etc/cvmfs/default.local`.
- `--cvmfs-quota 20000`: Override `CVMFS_QUOTA_LIMIT` (in MiB).
- `--fs ext4`: Format the root partition as `ext4` instead of `xfs`.
- `--ssh-key /path/to/key.pub`: Add an SSH public key to `/root/.ssh/authorized_keys`.
- `--import PATH` / `--no-import`: Point to a specific config bundle or directory, or disable auto-import.

## Step 5: Reboot and verify

When `install-server` finishes, remove the flash drive and reboot:

```bash
reboot
```

After the server boots into the new installation, verify the GPU driver, CUDA toolkit, and ATLAS CVMFS:

```bash
nvidia-smi
nvcc --version
cvmfs_config probe atlas.cern.ch
ls /cvmfs/atlas.cern.ch
```
