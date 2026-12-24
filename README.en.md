# Armbian Amlogic Image Repacker

[![Version](https://img.shields.io/badge/Version-v2.0.0-purple.svg)](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/releases/latest)
[![License: GPL-2.0-or-later](https://img.shields.io/badge/License-GPL--2.0--or--later-blue.svg)](LICENSE)
[![Shell Script](https://img.shields.io/badge/Shell_Script-Bash-green.svg)](https://www.gnu.org/software/bash/)
[![Armbian](https://img.shields.io/badge/Armbian-Focused-orange.svg)](https://www.armbian.com/)
[![Amlogic](https://img.shields.io/badge/Amlogic-Focused-blue.svg)](https://en.wikipedia.org/wiki/Amlogic)

> **Language / Idioma:** **[🟢 English]** | [Português](README.md)

Interactive Bash (`dialog`) tool to repack **Armbian** disk images into a **dual-partition MBR** layout — **`BOOT` in FAT32** + **`ROOTFS` in `ext4`** — required to boot on the vast majority of **Amlogic SoC** devices (especially TV Boxes running factory U-Boot). Accepts **1- or 2-partition** Armbian images (with `BOOT` in `ext2`, `ext4`, or `vfat` and `ROOTFS` in `ext4`, `f2fs`, `xfs`, or `nilfs2`), preserves the original pre-partition boot area, and verifies both generated filesystems before delivering the final image.

**Authors:** [Pedro Rigolin](https://github.com/pedrohrigolin) and [Fábio Haruo](https://github.com/Haruo09)

> [!NOTE]
> **Just want to convert your image right away?** Jump straight to [How to Use (Quick Start)](#-how-to-use-quick-start) and check the [Supported and Unsupported Inputs](#-supported-and-unsupported-inputs-scope) table. The sections below detail every modification made to the image, space calculations, and internal integrity safeguards.

- **Why it exists:** official Armbian images typically ship with a single `ext4` partition (or a separate `ext2`/`ext4` `/boot`, or an alternative `f2fs`/`xfs`/`nilfs2` `ROOTFS`), whereas factory U-Boot on most Amlogic TV Boxes usually looks for startup scripts (`aml_autoscript`, `s905_autoscript`, `boot.scr`) on a **first FAT32 partition (`BOOT`)** inside an **MBR (`dos`)** partition table.
- **What goes in:** an uncompressed Armbian `.img` file with an **MBR** table (`512`-byte sectors), containing either **1 partition** (`ROOTFS` with `/boot` inside it) or **2 partitions** (`BOOT` + `ROOTFS`), without ever modifying the source file (always attached and mounted read-only).
- **What comes out:** a new `.img` file in `repacked-images/` with an **MBR** table, preserved and byte-verified (`cmp`) pre-partition boot area, **`p1` in FAT32** (`256 MiB` or `512 MiB`) and **`p2` in `ext4`**, updated `armbianEnv.txt` and `/etc/fstab`, checked with `fsck.vfat` + `e2fsck`, and accompanied by its **SHA-256** hash upon exit.

```mermaid
flowchart LR
    A["Armbian Image (.img)<br/>1 or 2 MBR partitions"] -->|"Read-only analysis<br/>+ space calculation"| B["armbian-amlogic-image-repacker.sh"]
    B -->|"fdisk partitioning + boot area copy<br/>+ rsync + fsck + SHA-256"| C["New MBR Image (.img)<br/>p1: FAT32 (BOOT) + p2: ext4 (ROOTFS)"]
```

> [!WARNING]
> **Incompatibility with the default Armbian installer (`armbian-install` / `nand-sata-install`):** the built-in Armbian installer assumes a single-partition `ext4` layout and does not support the dual-partition format produced by this repacker. To install a repacked image onto internal storage (**eMMC**) or another target disk on Amlogic devices, use the dedicated installer: **[pedrohrigolin/armbian-install-amlogic](https://github.com/pedrohrigolin/armbian-install-amlogic)**.

---

## 📑 Table of Contents

- [🚀 How to Use (Quick Start)](#-how-to-use-quick-start)
  - [Requirements](#requirements)
  - [Directory structure](#directory-structure)
  - [Step by step](#step-by-step)
  - [Interactive execution screens](#interactive-execution-screens)
  - [Next steps after repacking](#next-steps-after-repacking)
- [📋 Supported and Unsupported Inputs (Scope)](#-supported-and-unsupported-inputs-scope)
  - [Accepted layouts and filesystems](#accepted-layouts-and-filesystems)
  - [Rejected formats and scenarios](#rejected-formats-and-scenarios)
- [🔄 What the Script Changes (and Preserves) in the Image](#-what-the-script-changes-and-preserves-in-the-image)
  - [What is changed in the new image](#what-is-changed-in-the-new-image)
  - [What is preserved from the original image](#what-is-preserved-from-the-original-image)
- [🔧 Technical Details and Safety Guarantees](#-technical-details-and-safety-guarantees)
  - [Generated MBR layout](#generated-mbr-layout)
  - [Space measurement and automatic resizing](#space-measurement-and-automatic-resizing)
  - [Safety and integrity safeguards](#safety-and-integrity-safeguards)
- [💻 Compatibility, Limitations, and Tested Environments](#-compatibility-limitations-and-tested-environments)
- [🩺 Logs, Troubleshooting, and How to Open an Issue](#-logs-troubleshooting-and-how-to-open-an-issue)
  - [Session logs](#session-logs)
  - [Common issues](#common-issues)
  - [How to open an Issue](#how-to-open-an-issue)
- [👥 Authors and Contributing](#-authors-and-contributing)
- [🙏 Acknowledgments](#-acknowledgments)
- [📄 License and Legal Notice](#-license-and-legal-notice)

---

## 🚀 How to Use (Quick Start)

### Requirements

1. **`root` privileges:** required to attach loop devices (`losetup`) and mount partitions. Always run with `sudo` (or from a root shell started with `su -` so `/sbin` and `/usr/sbin` are in `PATH`).
2. **Required packages (Debian / Ubuntu):** every required binary is checked before anything is created.

   ```bash
   sudo apt install ncurses-bin dialog dosfstools e2fsprogs util-linux fdisk diffutils rsync udev
   ```

   *(Binaries verified at startup: `awk`, `blkid`, `clear`, `cmp`, `dialog`, `dmesg`, `dumpe2fs`, `e2fsck`, `fdisk`, `findmnt`, `flock`, `fsck.vfat`, `losetup`, `mkfs.ext4`, `mkfs.vfat`, `mount`, `rsync`, `sha256sum`, `tput`, `truncate`, `udevadm`, and `umount`.)*

3. **Free disk space on the host PC:** at least the final size of the output image in `repacked-images/` (the script verifies free space before creating the file and refuses FAT32 output folders when the image would be `4 GiB` or larger).
4. **Reading `f2fs`, `xfs`, or `nilfs2` sources (optional):** you do **not** need `f2fs-tools`, `xfsprogs`, or `nilfs-tools` installed to repack — only the **host Linux kernel** needs read-only mount support (`mount -o ro`) for the source filesystem.

### Directory structure

All paths are resolved relative to the script's own directory, regardless of the working directory from which it is invoked:

```text
armbian-amlogic-image-repacker/
├── armbian-amlogic-image-repacker.sh
├── original-images/          ← Place your uncompressed Armbian (.img) files here
├── repacked-images/          ← Repacked images are written here
└── logs/                     ← Detailed session logs (keeps the 10 most recent)
```

*(If `original-images/`, `repacked-images/`, or `logs/` do not exist, the script creates them automatically.)*

### Step by step

```bash
# 1. Clone the repository
git clone https://github.com/pedrohrigolin/armbian-amlogic-image-repacker.git
cd armbian-amlogic-image-repacker

# 2. Decompress your Armbian image (if distributed as .img.xz or .img.gz) and copy the .img into original-images/
xz -dk /path/to/Armbian_*.img.xz
cp /path/to/Armbian_*.img original-images/

# 3. Run the repacker as root
sudo ./armbian-amlogic-image-repacker.sh
```

### Interactive execution screens

1. **Image selection (`Image Selection`):** lists all `.img` files in `original-images/` in alphabetical order alongside their binary file sizes (`GiB`/`MiB`).
2. **Read-only source analysis:** validates the MBR table, partition count, filesystem types, `/boot` symlinks, and presence of `armbianEnv.txt` and `/etc/fstab`, then measures actual payload sizes via `rsync --dry-run`. *(If the image is currently mounted or attached to a loop device on the host, the script offers to unmount and detach it cleanly before proceeding.)*
3. **`BOOT` partition size (`Boot Partition Size`):** shows the exact size of the `/boot` files in the source image and lets you pick **`512 MiB`** (recommended, extra room for multiple kernels/initrds) or **`256 MiB`**. If `256 MiB` cannot hold `/boot`, the script offers to switch to `512 MiB` automatically.
4. **Partition labels (`Partition Labels`):** pre-filled with `BOOT` (up to `11` characters) and `ROOTFS` (up to `16` characters), accepting ASCII letters, digits, `_`, and `-` (with a `Reset` button to restore defaults).
5. **Size expansion and filename conflict resolution (only when needed):**
   - If `ROOTFS` (data + block-rounding allowance + `256 MiB` free headroom) does not fit within the original image size after allocating `BOOT`, the script displays the original and required sizes and asks whether to grow the output image (`Increase` / `Exit`);
   - If `repacked_<name>.img` already exists in `repacked-images/`, lets you overwrite it (`Replace`), pick another filename with automatic `_2`, `_3`... suggestions (`Rename`), or quit (`Exit`).
6. **Final review (`Confirm`):** summarizes the source image, detected layout (including conversions such as `f2fs -> ext4`), output filename and size, partition sizes/labels, and any `ext4` features omitted due to older host `e2fsprogs`. **No file is created or overwritten until you confirm `Start` on this screen.**
7. **Completion and `SHA-256`:** after partitioning, copying, rewriting UUIDs, flushing/unmounting cleanly, and verifying both filesystems (`fsck.vfat -n` and `e2fsck -fn`), the script displays the completion dialog and prints the output path and **`SHA-256`** checksum to the cleared terminal for easy copy-pasting.

### Next steps after repacking

- **Amlogic boot scripts (`autoscripts` and DTB selection):** the repacker reorganizes partitions and updates `armbianEnv.txt` and `/etc/fstab`, but **does not inject** TV Box multiboot scripts. If your source image does not already carry compatible `aml_autoscript`, `s905_autoscript`, and `boot.scr` files on `BOOT` (or if you need to configure `fdtfile=` for your board's DTB), see **[pedrohrigolin/amlogic-bootscripts-Armbian](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian)**.
- **Installing to internal storage (`eMMC`) or another disk:** to transfer the system booted from USB/SD onto the device's internal eMMC, use **[pedrohrigolin/armbian-install-amlogic](https://github.com/pedrohrigolin/armbian-install-amlogic)** (which includes injectors that can prepare either the repacked `.img` file directly or an already flashed USB/SD drive).

---

## 📋 Supported and Unsupported Inputs (Scope)

The output is **always identical**: an **MBR (`dos`)** table with `512`-byte sectors, **`p1` in FAT32**, and **`p2` in `ext4`**. The tables below list every input layout accepted or rejected by the repacker.

### Accepted layouts and filesystems

| Source image layout | Partition 1 (`p1`) | Partition 2 (`p2`) | Typical Armbian use cases |
| :--- | :--- | :--- | :--- |
| **1 MBR partition** (`512` B/sector) | **`ROOTFS`** in `ext4`, `f2fs`, `xfs`, or `nilfs2` *(with `/boot` inside `p1`)* | — | Standard official Armbian images (`BOOTFS_TYPE=none`, `ROOTFS_TYPE=ext4`) or single-partition custom builds. |
| **2 MBR partitions** (`512` B/sector) | **`BOOT`** in `ext2`, `ext4`, or `vfat` *(containing `armbianEnv.txt`, no `/EFI` folder)* | **`ROOTFS`** in `ext4`, `f2fs`, `xfs`, or `nilfs2` *(containing `/etc/fstab`)* | Armbian builds with a dedicated `/boot` (`ext2`/`ext4`/`fat`), images using alternative root filesystems (`f2fs`/`xfs`/`nilfs2`), or **repacking an already converted dual-partition image** (e.g., resizing `BOOT` from `256 MiB` to `512 MiB` or changing labels). |

### Rejected formats and scenarios

| Input / Condition | Behavior | Technical reason |
| :--- | :--- | :--- |
| **GPT partition table** or unpartitioned raw image | **Rejected** | Scope is strictly MBR (`dos`). On GPT images, sectors `1..33` hold the GPT header/entries, conflicting with MBR boot area preservation. |
| **UEFI images / EFI System Partition** (FAT `p1` with `/EFI` directory) | **Rejected** | UEFI images keep `/boot` inside `ROOTFS` and boot via GRUB/EFI rather than U-Boot + `armbianEnv.txt`. |
| **`0` or `3+` partitions**, sectors `!= 512` B, or size `> 2 TiB` | **Rejected** | Outside the structural contract of MBR Armbian images (`32-bit` LBA with `512`-byte sectors). |
| **`btrfs`** (`ROOTFS`) | **Rejected** | Subvolumes (`@`, `@home`, `@var`, snapshots), `subvol=` mount flags, and read-only log-tree replay prevent safe generic conversion without risking empty directories. |
| **LUKS (`crypto_LUKS`)**, **LVM (`LVM2_member`)**, or **NFS** | **Rejected** | Require cryptographic unlocking, `initramfs`/`crypttab` rebuilding, host Volume Group activation, or have no local `ROOTFS`. |
| **Compressed archives** (`.img.xz`, `.img.gz`, `.zip`) | **Not listed** | Only uncompressed `.img` files in `original-images/` appear in the menu. Decompress first with `xz -d` or `gunzip`. |
| **Missing `armbianEnv.txt` or `/etc/fstab`** *(or swapped partitions)* | **Rejected** | Validated upfront before any user prompts (with a dedicated diagnostic if `armbianEnv.txt` is found inside `p2` on a 2-partition image). |
| **Dirty journal or log** (`needs_recovery` on `ext2`/`ext4`, or pending `xfs` log) | **Rejected** | Because the original image is attached read-only (`losetup -r`), pending journals cannot be replayed. Repair a **copy** of the image first. |
| **Absolute or broken symlinks inside `/boot`** | **Rejected** | FAT32 cannot store symlinks (`rsync -L` dereferences targets). An absolute symlink would resolve against the host PC, and a broken symlink has no target to copy. |
| **`/boot` payload exceeding `95%` of `512 MiB`** (~`486.4 MiB`) | **Rejected** | `512 MiB` is the maximum `BOOT` partition size; remove old kernels/initrds from the source image first. |

---

## 🔄 What the Script Changes (and Preserves) in the Image

To ensure full predictability when booting or auditing a repacked image, here is every change applied to the output and everything preserved from the input.

### What is changed in the new image

1. **Partition table and new UUIDs:**
   - A fresh 2-partition MBR (`dos`) table is written with `fdisk` and formatted from scratch (`mkfs.vfat -F 32` and `mkfs.ext4`), assigning **new UUIDs** to `BOOT` and `ROOTFS`.
2. **`/armbianEnv.txt` (on the `BOOT` partition):**
   - Every existing `rootdev` and `rootfstype` line (commented lines included) is deleted, and the new entries are appended:
     ```ini
     rootdev=UUID=<new-rootfs-uuid>
     rootfstype=ext4
     ```
   - **When converting a non-`ext4` `ROOTFS` (`f2fs`, `xfs`, or `nilfs2`):** if `armbianEnv.txt` contains `rootflags=...` or `rootfstype=...` inside `extraargs=` or `extraboardargs=`, or a standalone `rootflags=...` line, the script **warns during analysis** and **strips only those options from the new image** (preserving all other kernel parameters on those lines) so `ext4` does not fail to mount due to foreign filesystem flags. When the source `ROOTFS` is already `ext4`, `extraargs` and `extraboardargs` are never touched.
   - No `.bak` files are left inside the image; full before-and-after contents are recorded in the session log.
3. **`/etc/fstab` (on the `ROOTFS` partition):**
   - Replaced with the standardized dual-partition template (the original `fstab` and `UUID`/`LABEL` match diagnostics are logged beforehand):
     ```fstab
     # <file system> <mount point> <type> <options> <dump> <pass>
     tmpfs /tmp tmpfs defaults,nosuid 0 0
     UUID=<new-rootfs-uuid> / ext4 defaults,noatime,commit=120,errors=remount-ro 0 1
     UUID=<new-boot-uuid> /boot vfat defaults,noatime,umask=0077 0 2
     ```
   - `commit=120` matches Armbian's journal commit interval to reduce flash wear on SD/eMMC, and `umask=0077` restricts FAT32 `/boot` file access to `root` only.
4. **Symlink dereferencing and metadata exclusions on `/boot`:**
   - Because FAT32 has no symlink support, relative Armbian symlinks in `/boot` (`Image`, `uInitrd`, `dtb`, etc.) are copied as real files/directories (`rsync -rtL --no-owner --no-group --no-perms`).
   - When `/boot` comes from an `ext2`/`ext4` partition, `lost+found` is excluded; when it comes from a `vfat` partition, Windows system folders (`System Volume Information`, `$RECYCLE.BIN`, `RECYCLER`, `RECYCLED`, `FOUND.000`...) are excluded.

### What is preserved from the original image

- **The original image in `original-images/`:** attached strictly with `losetup -r` and mounted with `mount -o ro` — not a single byte of the input file is modified.
- **Pre-partition boot area (MBR boot code + MBR gap):**
  - Whenever the first source partition starts after sector `1` (e.g., sector `8192` / `4 MiB` or `32768` / `16 MiB`, where Armbian stores SPL/U-Boot), the script copies the MBR boot code (`bytes 0–439`, leaving `bytes 440–511` intact for the new disk signature and partition table) and sectors `1` through `SRC_P1_START - 1`, verifying both regions byte-for-byte with `cmp`.
  - `p1` on the new image starts at the exact same start sector as the source image (with a minimum floor of sector `2048` / `1 MiB`).
- **`ext4` filesystem traits (`features`, block size, and inode size):**
  - When the source `ROOTFS` is `ext4`, `dumpe2fs -h` reads its exact feature flags, block size, and inode size, and the new `ROOTFS` is created via `mkfs.ext4 -O none,<features>` — preventing newer host `e2fsprogs` defaults from enabling features unsupported by the target ARM kernel.
  - When the source `ROOTFS` is `f2fs`, `xfs`, or `nilfs2`, a conservative `ext4` profile compatible with Linux kernels since `3.18` is used (omitting recent features like `orphan_file` and `metadata_csum_seed`).
  - In both cases, `probe_ext4_features` dry-tests each feature against the host's `mkfs.ext4 -n` and drops only features an older host `e2fsprogs` cannot create, reporting them on the review screen and in the log.
- **Permissions, numeric ownership, ACLs, xattrs, and hard links on `ROOTFS`:** copied intact via `rsync -aAXH --numeric-ids --exclude='/boot/*' --exclude='/lost+found'` (keeping an empty `/boot` mount-point directory on `ROOTFS`).

---

## 🔧 Technical Details and Safety Guarantees

### Generated MBR layout

| Region / Partition | MBR Type / FS | Default Label | Start (`512`-B sectors) | Size / End | Flags / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **MBR + Boot Area** | MBR code + raw | — | Sector `0` (`bytes 0–439`) and `1 .. P1_START - 1` | Up to `P1_START - 1` | Copied from source and verified with `cmp` (`bytes 440–511` belong to the new MBR table). |
| **Partition 1 (`p1`)** | `0x0c` (W95 FAT32 LBA) / `FAT32` | `BOOT` *(editable, 1–11 chars)* | `max(SRC_P1_START, 2048)` | `256 MiB` or `512 MiB` | Active `boot` (`*`) flag; explicitly formatted with `mkfs.vfat -F 32`. |
| **Partition 2 (`p2`)** | `0x83` (Linux) / `ext4` | `ROOTFS` *(editable, 1–16 chars)* | `P1_START + BOOT_SECTORS` | To end of image | Formatted with `mkfs.ext4 -O none,...` using source traits or conservative profile. |

Because interactive `fdisk` can exit `0` even after rejecting an out-of-range sector prompt, the script re-reads the written table (`fdisk -l -o Boot,Start,Sectors,Id`) and verifies partition count, boot flag, start sectors, sector count, and type `0x0c` before proceeding.

### Space measurement and automatic resizing

Before creating any file, the repacker runs `rsync --dry-run --stats` using the exact option arrays of the real copy (`Total transferred file size`, counting hard-linked files once):

- **`BOOT`:** treats **`95%`** of the partition as usable capacity (reserving room for FAT tables and cluster slack).
- **`ROOTFS`:** computes `data + (2048 bytes × regular files) + (4096 bytes × directories) + 256 MiB free headroom` and compares it against **`95%`** of `p2`'s raw capacity (reserving room for `ext4` inode tables and journal).
- If `ROOTFS` fits within the original `.img` size, the output size stays unchanged; otherwise, the minimum required size is computed with integer ceiling division rounded up to the next whole `MiB` (up to the `2 TiB` MBR ceiling) and offered for confirmation.

### Safety and integrity safeguards

- **Single-instance lock (`flock`):** atomic lock on `/tmp/armbian-amlogic-image-repacker.lock` via file descriptor `200` (automatically released by the kernel even on `SIGKILL`).
- **Cache-free superblock probing (`blkid -p`):** every `PTTYPE`, `TYPE`, `UUID`, and `LABEL` read bypasses the `blkid` cache, avoiding stale data from recycled loop device numbers.
- **Assisted release of busy images (`ensure_image_free`):** checks via `losetup -j` whether the input image (or an existing output image chosen for replacement) is attached or mounted — including subvolumes and bind mounts — and offers clean unmounting without `umount -l`, listing holding processes (`PID` and command name via `/proc`) if busy.
- **Source overwrite guard (`-ef`) and incomplete image removal (`IMAGE_IN_PROGRESS`):** blocks any output path sharing the same device/inode as the original image; on any error, `SIGINT` (`Ctrl+C`), `SIGTERM`, or dropped SSH session (`SIGHUP`) during image creation, `on_exit` ignores further signals while flushing, unmounts everything, and **deletes the incomplete `.img` file** so a broken image can never be flashed by mistake.
- **Checked unmounting and mandatory `fsck` on the success path:** runs `sync` and unmounts all session mounts **without lazy fallback** (`unmount_checked`), runs `fsck.vfat -n` on `p1` and `e2fsck -fn` on `p2`, detaches loop devices, computes `SHA-256` on the final bytes, and restores ownership of the `.img` and `.log` to the invoking `sudo` user (`SUDO_UID:SUDO_GID`).

---

## 💻 Compatibility, Limitations, and Tested Environments

- **Host operating system:** developed and tested on **Debian** and **Ubuntu** (and derivatives). Works on other modern Linux distributions providing `bash >= 4.3`, `util-linux` (`fdisk`, `losetup -P`, `findmnt`, `blkid -p`), `e2fsprogs`, `dosfstools`, `rsync`, `diffutils`, `dialog`, and `udev`.
- **Running under WSL2 / containers:** requires a kernel with partitioned loop device support, working `udev` (or automatic `/dev/loopXpY` node creation), and enabled filesystem drivers (`vfat`, `ext4`, plus `f2fs`, `xfs`, or `nilfs2` in `/proc/filesystems` when converting from those formats).
- **Validated target devices and images:** tested with Armbian images targeting Amlogic `GXL` (`S905X`), `G12A` (`S905X2`), `SM1` (`S905X3`), and `SC2` (`S905X4`) devices alongside [`amlogic-bootscripts-Armbian`](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian) and [`armbian-install-amlogic`](https://github.com/pedrohrigolin/armbian-install-amlogic).
- **Known limitations:**
  - Converting `ROOTFS` from `f2fs`, `xfs`, or `nilfs2` to `ext4` assumes the image's kernel/initramfs has `ext4` support enabled (standard in official Armbian kernels; custom kernels built without `CONFIG_EXT4_FS` will not boot);
  - Read-only mounts (`losetup -r` + `mount -o ro`) of `f2fs` and `nilfs2` read the last committed checkpoint without replaying uncommitted data;
  - Images that use only `extlinux.conf`, with no `armbianEnv.txt`, are rejected. Amlogic SBCs have not been tested on hardware.  
  - First-generation Amlogic `GXBB` (`S905`) boards and devices requiring proprietary partition schemes outside MBR `FAT32 + ext4` may require board-specific bootloader adjustments outside this tool's scope.

---

## 🩺 Logs, Troubleshooting, and How to Open an Issue

### Session logs

Every run writes a full trace to `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` (nothing is printed over the `dialog` UI, and VT console kernel messages are temporarily silenced with `dmesg -n 1` and restored upon exit). Log rotation automatically keeps the **10 most recent logs**.

### Common issues

- **`CRITICAL ERROR: command(s) not found` even though packages are installed:** you likely switched to root with `su` (without `-`), inheriting a `PATH` lacking `/sbin` and `/usr/sbin`. Run with `sudo ./armbian-amlogic-image-repacker.sh` or start the root shell via `su -`.
- **`No .img files found`:** make sure the file sits directly inside `original-images/` (not inside a subfolder) and has already been decompressed (`.img`, not `.img.xz` or `.img.gz`).
- **`the filesystem of the original image was not cleanly unmounted` (or `mount -o ro` fails on `xfs`/`f2fs`/`nilfs2`):**
  1. Check `/proc/filesystems` (or run `sudo modprobe f2fs` / `xfs` / `nilfs2`) to confirm your host kernel supports the source filesystem;
  2. If the source filesystem was shut down uncleanly, make a **copy** of the `.img` file, attach the copy with `sudo losetup -fP --show copy.img`, repair its partition with the appropriate tool (`e2fsck -fp`, `xfs_repair`, `fsck.f2fs`), detach with `sudo losetup -d /dev/loopX`, and run the repacker on the repaired copy.
- **`the /boot of the original image has symbolic links that cannot be copied`:** `/boot` contains a dangling symlink or an absolute symlink (`/something`). Fix the symlink in the source image to use a relative target within `/boot`.

### How to open an Issue

Found a bug or unexpected failure? Open a report on **[GitHub Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues)** including:

1. **Target device model / board and SoC** (e.g., `HTV H8` TV Box — Amlogic `S905X4`, SBC, etc.);
2. **Source image used** (exact Armbian filename, version/kernel, official vs. custom build, and its partition/filesystem layout);
3. **Host PC environment** (Linux distribution, kernel version, and whether running natively, in a VM, or under WSL2);
4. **Full session log** from `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` (plus any screen message or UART serial log if reporting a post-repack boot failure).

For general questions, ideas, or testing feedback, use **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.

---

## 👥 Authors and Contributing

- **[Pedro Rigolin](https://github.com/pedrohrigolin)** — Lead author and maintainer
- **[Fábio Haruo](https://github.com/Haruo09)** — Co-author

Bug fixes, code improvements, and bilingual documentation enhancements are welcome. Before opening a Pull Request, please read the code style, static verification (`bash -n` and `shellcheck -S warning`), and scope guidelines in the **[Contribution Guide (CONTRIBUTING.en.md)](CONTRIBUTING.en.md)**.

---

## 🙏 Acknowledgments

Special thanks to the **Brazilian Federal Revenue Service (*Receita Federal*)**, **IFSP — Campus Salto**, and **[Projeto TVBox](https://github.com/projetotvbox)** for providing the hardware, equipment loans, and the opportunity to develop this project.

Key technical references studied or used throughout development:
- **[Armbian](https://www.armbian.com/)** and **[Armbian Build Framework (`armbian/build`)](https://github.com/armbian/build)** — base OS, image partitioning logic (`partitioning.sh`), filesystem options, and `armbianEnv.txt` conventions;
- **[Das U-Boot — Amlogic Boot Flow](https://docs.u-boot.org/en/latest/board/amlogic/boot-flow.html)** — boot sequence documentation and pre-partition layout on Amlogic SoCs;
- **[devmfc](https://github.com/devmfc)** and **[pedrohrigolin/amlogic-bootscripts-Armbian](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian)** — startup scripts (`autoscripts` and `boot.scr`) for FAT32 boot partitions on Amlogic devices;
- **[ophub/amlogic-s9xxx-armbian](https://github.com/ophub/amlogic-s9xxx-armbian)** — studied as an early reference in the Amlogic ecosystem.

---

## 📄 License and Legal Notice

Copyright (C) 2026 Pedro Rigolin and Fábio Haruo.

This project is distributed under the **GNU General Public License v2.0 or later (`GPL-2.0-or-later`)** — see the full text in [LICENSE](LICENSE).

**Legal notice:** This software manipulates disk images, loop devices, partition tables, and filesystems with `root` privileges. Although it operates on `.img` files and mounts the source image strictly read-only, always keep backups of your original files and carefully verify the review screen before starting. The software is provided "as is", without warranty of any kind; use it entirely at your own risk.
