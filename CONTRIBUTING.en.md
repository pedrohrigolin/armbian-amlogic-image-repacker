# Contribution Guide

> **Language / Idioma:** **[🟢 English]** | [Português](CONTRIBUTING.md)

Thank you for contributing to **`armbian-amlogic-image-repacker`**. This guide defines the project scope, required technical standards for script and bilingual documentation changes, the Pull Request workflow, and how to report bugs on [Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues) or start technical conversations on [Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions).

---

## 1. Project Scope

The repacker has a focused purpose: converting **1- or 2-partition** MBR Armbian images (`512`-byte sectors; `BOOT` in `none`, `ext2`, `ext4`, or `vfat`; `ROOTFS` in `ext4`, `f2fs`, `xfs`, or `nilfs2`) into a **dual-partition MBR** layout with **`BOOT` in FAT32** + **`ROOTFS` in `ext4`**.

> [!IMPORTANT]
> **Before proposing structural changes or new formats:**
> - **In scope:** bug fixes, robustness and diagnostic improvements, compatibility across Linux utility versions (`util-linux`, `e2fsprogs`, `dosfstools`, `rsync`, `dialog`), and bilingual documentation improvements.
> - **Out of scope by design:** GPT partition tables, UEFI/ESP images, `btrfs` (subvolumes), LUKS containers, LVM volumes, NFS root, and board-specific bootloader/autoscript injection (which belong in [`amlogic-bootscripts-Armbian`](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian) and [`armbian-install-amlogic`](https://github.com/pedrohrigolin/armbian-install-amlogic)).
> - If you want to discuss an idea before writing code, open a thread on **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.

---

## 2. Mandatory Code Standards and Checks

All repacker code lives in [`armbian-amlogic-image-repacker.sh`](armbian-amlogic-image-repacker.sh), organized into numbered sections (`1` through `8`) followed by a linear `MAIN FLOW` (where every function only calls functions defined above it).

- **Code language:** write all variable/function names, comments, docblocks, `dialog` strings, log messages, and commit messages strictly in **English**.
- **Mandatory static analysis:** every script change must pass with zero errors and zero warnings under:
  ```bash
  bash -n armbian-amlogic-image-repacker.sh
  shellcheck -S warning armbian-amlogic-image-repacker.sh
  ```
- **Complete docblocks on every function:** keep a `#` comment block immediately above every function explaining what it does and why (decisions, constraints, and pitfalls), followed by applicable fields: `Arguments:`, `Globals read:`, `Globals modified:`, `Outputs:`, `Returns:`, and `Aborts:`.
- **Local variables and exit-status capture:** declare function-scoped variables with `local` and separate declaration from command-substitution assignment (`local out` followed by `out=$(...)`) so return codes are never masked. Functions that abort via `dialog_throw_error` must never be invoked inside `$(...)` subshells.
- **Logging:** never print directly to `stdout`/`stderr` while the TUI is active (the terminal belongs to `dialog`; post-exit messages use `EXIT_NOTE`). Use the script's logging helpers (`log`, `log_debug`, `log_warn`, `log_error`, `log_var`, and `log_header`).
- **Dialog sizing (`dialog_size`):** never pass hardcoded dimensions directly to `dialog`. Call `dialog_size <height> <width> [list_height]` outside `$(...)` and expand `"${DIALOG_SIZE[@]}"` in the `dialog` invocation, keeping `--backtitle "$BACKTITLE"` and verifying layout on an `80x24` terminal.
- **Non-negotiable safety invariants:**
  - Never open, attach, or mount the source image writable (`losetup -r` and `mount -o ro` at all times);
  - Use `blkid -p` to bypass stale `blkid` cache entries on recycled loop devices;
  - Preserve `probe_ext4_features` validation and read-back verification of the MBR table written by `fdisk`;
  - Never use `umount -l` on the success path (`unmount_checked` enforces clean unmounting prior to `verify_new_filesystems` with `fsck.vfat -n` and `e2fsck -fn`);
  - Keep `IMAGE_IN_PROGRESS` and the `on_exit` trap deleting any incomplete output image on error or signal (`INT`, `TERM`, `HUP`).

---

## 3. Contributing Documentation

- **Mandatory bilingual parity:** every documentation change must update both languages in the same Pull Request (`README.md` ↔ `README.en.md` and `CONTRIBUTING.md` ↔ `CONTRIBUTING.en.md`).
- **Units and formatting:** always use exact binary units (`KiB`, `MiB`, `GiB`, `TiB`) and `512`-byte sectors. Keep GitHub alerts (`> [!NOTE]`, `> [!WARNING]`, `> [!IMPORTANT]`) separated by regular content (never consecutive or nested).
- **Links and anchors:** verify all `#...` Table of Contents anchors in both languages, as generated heading slugs differ between Portuguese and English.

---

## 4. Pull Request Workflow and Commit Convention

### Step by step

1. Fork `https://github.com/pedrohrigolin/armbian-amlogic-image-repacker` and clone your fork locally:
   ```bash
   git clone https://github.com/<your-username>/armbian-amlogic-image-repacker.git
   cd armbian-amlogic-image-repacker
   ```
2. Create a topic branch from `main` (e.g., `fix/fstab-check`, `feat/improve-mount-diagnostics`, `docs/clarify-requirements`).
3. Make your changes, validate with `bash -n` and `shellcheck -S warning`, and test with real images as well as error/cancellation paths.
4. Push the branch to your fork (`git push origin <your-branch>`) and open a Pull Request targeting `main` on `pedrohrigolin/armbian-amlogic-image-repacker`.

### Commit message convention

Commits follow **Conventional Commits** in **English** (`feat:`, `fix:`, `refactor:`, `docs:`, `chore:`), with a concise imperative subject line and a body explaining what changed and why:

```text
fix: strip foreign root options on conversion and harden mount checks

- Remove rootflags and rootfstype from extraargs and extraboardargs when
  converting a non-ext4 ROOTFS to ext4, keeping all other kernel parameters
- Match whole-device bind mounts and subvolumes in list_loop_mounts
- Bypass the blkid cache with -p when probing PTTYPE in read_source_layout
```

### Pre-PR checklist

- [ ] `bash -n armbian-amlogic-image-repacker.sh` and `shellcheck -S warning armbian-amlogic-image-repacker.sh` pass with zero errors and warnings
- [ ] No `.img`, `.log`, `.bak`, or local test helper scripts included in the commit (`git status` clean)
- [ ] Tested against a real Armbian image (including filesystem verification and target device boot when applicable)
- [ ] Docblocks updated on any added or modified functions
- [ ] PT-BR ↔ EN parity preserved if documentation was touched

---

## 5. Reporting Bugs and Using Discussions

- **Bug reports:** open an issue on **[GitHub Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues)** providing:
  1. Target device model / board and SoC (e.g., `HTV H8` — Amlogic `S905X4`);
  2. Source Armbian image (filename, version/kernel, and partition/filesystem layout);
  3. Host PC environment (Linux distribution, kernel version, and native vs. VM vs. WSL2);
  4. Full session log from `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` and exact steps to reproduce.
- **Questions, ideas, and technical discussions:** use **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.
