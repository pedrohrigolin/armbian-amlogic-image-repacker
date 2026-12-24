#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later

# ==============================================================================
# ARMBIAN AMLOGIC IMAGE REPACKER (UNOFFICIAL)
# @uthor: Fábio Haruo and Pedro Rigolin
# ==============================================================================

# ------------------------------------------------------------------------------
# ROOT PRIVILEGE CHECK
# This script requires root privileges to attach loop devices and mount images.
# ------------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
  echo "Please run as root!"
  exit 1
fi

# ------------------------------------------------------------------------------
# COMMAND CHECK
# Every command the repacker needs is checked by name before anything is created. Many of them live
# in sbin directories, which are missing from the PATH of a shell started with "su" (without "-"),
# and the repacker would only notice it in the middle of the work. Not checked: the rest of
# coreutils (besides sha256sum and truncate), grep, sed, findutils and the other packages that are
# always installed on Debian and Ubuntu.
# Packages (Debian/Ubuntu): ncurses-bin, dialog, dosfstools, e2fsprogs, util-linux, fdisk,
# diffutils, rsync and udev.
# ------------------------------------------------------------------------------
REQUIRED_COMMANDS=(awk blkid clear cmp dialog dmesg dumpe2fs e2fsck fdisk findmnt flock fsck.vfat losetup mkfs.ext4 mkfs.vfat mount rsync sha256sum tput truncate udevadm umount)

MISSING_COMMANDS=()

for cmd in "${REQUIRED_COMMANDS[@]}"; do

    command -v "$cmd" &>/dev/null || MISSING_COMMANDS+=("$cmd")

done

if [ ${#MISSING_COMMANDS[@]} -ne 0 ]; then

    echo "CRITICAL ERROR: command(s) not found: ${MISSING_COMMANDS[*]}"
    echo "Install them with: apt install ncurses-bin dialog dosfstools e2fsprogs util-linux fdisk diffutils rsync udev"
    echo "If the packages are installed, the PATH of this shell may lack /sbin and /usr/sbin."
    echo "Run the repacker with sudo (or start the shell with 'su -') and try again."
    exit 1

fi

# ------------------------------------------------------------------------------
# SINGLE INSTANCE LOCK
# Prevents two repackers from running at the same time (they would write the same output image).
# Uses file descriptor 200 with flock for atomic locking. Because the lock is tied to the open file
# descriptor rather than to the existence of LOCK_FILE on disk, the kernel releases it automatically
# even if the process dies from SIGKILL or power loss.
# ------------------------------------------------------------------------------
LOCK_FILE="/tmp/armbian-amlogic-image-repacker.lock"

exec 200>"$LOCK_FILE"

flock -n -x 200 || {
    echo ""
    echo "################################################################"
    echo " CRITICAL ERROR: THE REPACKER IS ALREADY RUNNING!"
    echo "################################################################"
    echo ""
    echo "Another instance of this script is holding the lock."
    echo "Please finish or kill the previous process before starting a new one."
    echo ""
    exit 1
}

# ------------------------------------------------------------------------------
# DIRECTORIES
# Resolved from the location of the script, not from the current directory, so the images and the
# logs are always in the same place no matter where the repacker is started from.
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ORIGINAL_IMAGES_DIR="$SCRIPT_DIR/original-images"
REPACKED_IMAGES_DIR="$SCRIPT_DIR/repacked-images"

# ------------------------------------------------------------------------------
# SESSION VARIABLES
# Unique session ID based on PID, used to name the work directory of this session.
# Work directory contains all mount points for this session.
# ------------------------------------------------------------------------------
SESSION_ID="armbian-amlogic-image-repacker-$$"
WORK_DIR="/mnt/$SESSION_ID"

# Mount points: the ROOT partition of the original image, its BOOT partition (only when the original
# has a separate /boot) and the BOOT and ROOT partitions of the repacked image
MNT_SRC_ROOT="${WORK_DIR}/src_root"
MNT_SRC_BOOT="${WORK_DIR}/src_boot"
MNT_TGT_BOOT="${WORK_DIR}/tgt_boot"
MNT_TGT_ROOT="${WORK_DIR}/tgt_root"

# Loop devices: the repacked image and the original image. Empty until attached
LOOP_TGT=""
LOOP_SRC=""

# Path of the output image while it is being written. It is set when the file is created and
# cleared when the image is complete: an exit with an error while it is set means the image is
# incomplete, and on_exit removes it so that nobody flashes it by mistake
IMAGE_IN_PROGRESS=""

BACKTITLE="Armbian Amlogic Image Repacker - UNOFFICIAL SCRIPT - by Fábio Haruo and Pedro Rigolin"


# ------------------------------------------------------------------------------
# RSYNC OPTIONS (single source of truth)
# BOOT is FAT32: no symlinks (-L copies their targets), no owners and no permissions. Where the
# original /boot comes from only changes what is left out (choose_boot_rsync_opts adds it): the
# lost+found of an ext2/ext4 partition, and what Windows creates on a FAT partition.
# ROOT keeps everything; /boot lives on its own partition and lost+found is created by mkfs.
# ------------------------------------------------------------------------------
RSYNC_BOOT_OPTS=(-rtL --no-owner --no-group --no-perms)
RSYNC_BOOT_EXCLUDES_EXT=(--exclude='/lost+found')
RSYNC_BOOT_EXCLUDES_VFAT=(--exclude='/System Volume Information' --exclude='/$RECYCLE.BIN' --exclude='/RECYCLER' --exclude='/RECYCLED' --exclude='/FOUND.[0-9][0-9][0-9]')
RSYNC_ROOT_OPTS=(-aAXH --numeric-ids --exclude='/boot/*' --exclude='/lost+found')

# ------------------------------------------------------------------------------
# EXT4 PROFILE FOR OTHER FILESYSTEMS
# When the ROOT of the original image is not ext4 (f2fs, xfs or nilfs2) there are no ext4 traits to
# copy, so the new ROOTFS is created with a fixed conservative profile: only features that every
# kernel since 3.18 mounts. Features that are new in e2fsprogs (orphan_file, metadata_csum_seed...)
# are left out on purpose: an older ARM kernel cannot mount a filesystem that has them.
# ------------------------------------------------------------------------------
FALLBACK_EXT4_FEATURES="has_journal,ext_attr,resize_inode,dir_index,filetype,extent,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize,metadata_csum"
FALLBACK_EXT4_BLOCK_SIZE=4096
FALLBACK_EXT4_INODE_SIZE=256

# ------------------------------------------------------------------------------
# SPACE CHECK (same rules as the installer)
# rsync --dry-run measures the bytes of data that will be copied, with the same options as the real
# copy. On top of that:
#   BOOT: only 95% of the partition is usable (FAT tables and cluster rounding). It is never larger
#         than BOOT_MAX_MIB: a bigger /boot means files that should be removed from the original image.
#   ROOT: data + allowance per file and per directory (block rounding) + 256 MiB that must stay
#         free; only 95% of the partition is usable (ext4 inode tables and journal).
# ------------------------------------------------------------------------------
BOOT_USABLE_PERCENT=95
BOOT_MAX_MIB=512
ROOT_USABLE_PERCENT=95
ROOT_HEADROOM_BYTES=$((256 * 1048576))
WASTE_PER_FILE=2048
WASTE_PER_DIR=4096

# Scope of the repacker: MBR images with 512-byte sectors, up to 2 TiB (32-bit sector numbers)
MBR_MAX_BYTES=2199023255552

# Default labels of the two partitions (the user can change them before the image is made)
DEFAULT_BOOT_LABEL="BOOT"
DEFAULT_ROOT_LABEL="ROOTFS"

# Empty destination of the dry-runs
CHECK_DST_DIR="${WORK_DIR}/dry_run_dst"

# Lines of armbianEnv.txt that carry kernel options of the root filesystem
FOREIGN_ROOTARGS_REGEX='^[[:space:]]*(extraargs|extraboardargs)=(|"|.*[[:space:]]"?)(rootflags|rootfstype)=|^[[:space:]]*rootflags='

# Facts about the original image, filled by section 6, section 7 and the main flow. Empty until then
SRC_PTTYPE=""
SRC_PARTS=""
SRC_P1_START=""
SRC_BOOT_DEV=""
SRC_BOOT_FSTYPE=""
SRC_BOOT_DIR=""
SRC_ROOT_DEV=""
SRC_ROOT_FSTYPE=""
EXT4_FEATURES=""
EXT4_FEATURES_DROPPED=""
EXT4_BLOCK_SIZE=""
EXT4_INODE_SIZE=""
EXT4_TRAITS_ORIGIN=""
BOOT_USED_BYTES=""
ROOT_USED_BYTES=""
ROOT_NEED_BYTES=""

# Choices of the user and their checks, filled by the functions of section 8
BOOT_LABEL=""
ROOT_LABEL=""
REPLACE_EXISTING=0
NAME_ERROR=""

# ------------------------------------------------------------------------------
# DIALOG THEME (Rosé Pine)
# Written to a temporary file by the main flow and exported as DIALOGRC, so every dialog uses it.
# No leading or trailing spaces, only standard ANSI color names.
# ------------------------------------------------------------------------------
THEME=""

THEME_CONTENT="use_shadow = ON
use_colors = ON
screen_color = (MAGENTA,BLACK,OFF)
dialog_color = (BLACK,WHITE,OFF)
title_color = (MAGENTA,WHITE,ON)
border_color = (BLUE,WHITE,ON)
button_active_color = (WHITE,BLUE,OFF)
button_inactive_color = (WHITE,BLUE,OFF)

item_selected_color = (WHITE,MAGENTA,ON)"

# ==============================================================================
# FUNCTIONS
# Defined in the order they depend on each other: a function only uses the ones above it.
#
#   1. Logging                      4. Exit handling
#   2. Formatting helpers           5. Dialog helpers
#   3. Terminal and dialog size     6. Image validation
#                                   7. Image guards, source analysis and space check
#                                   8. Output name, labels and review
# ==============================================================================

# ==============================================================================
# 1. LOGGING
# ==============================================================================

# ------------------------------------------------------------------------------
# LOGGING FUNCTIONS
# All operations are logged to a file in LOG_DIR (nothing is printed: the screen belongs to dialog).
# log(): Appends timestamped messages to the log file (default: INFO level).
# log_debug(): Detailed debug information for troubleshooting.
# log_error(): Error messages with ERROR prefix.
# log_warn(): Warning messages with WARN prefix.
# log_var(): Dumps variable name, value, and whether it is set or empty.
# log_header(): Creates a visual separator for major phases in the log.
# The newest LOG_KEEP logs are kept; the name has a fixed-width timestamp, so the order of the
# names is the order of the sessions.
# ------------------------------------------------------------------------------
LOG_DIR="$SCRIPT_DIR/logs"
LOG_FILE="$LOG_DIR/armbian-repacker_$(date +%Y%m%d_%H%M%S).log"
LOG_KEEP=10

# Writes an informational message with a timestamp to LOG_FILE.
# Uses printf '%s' so backslashes in file paths or external config lines are logged literally.
# Arguments: $1 - message text.
# Globals read: LOG_FILE.
# Returns: exit status of printf.
log() {
    printf '[%s] [INFO]  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

# Writes a debug message with a timestamp to LOG_FILE for command traces and internal state dumps.
# Arguments: $1 - message text.
# Globals read: LOG_FILE.
# Returns: exit status of printf.
log_debug() {
    printf '[%s] [DEBUG] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

# Writes an error message with a timestamp to LOG_FILE without exiting (callers decide whether to
# abort via dialog_throw_error or recover).
# Arguments: $1 - message text.
# Globals read: LOG_FILE.
# Returns: exit status of printf.
log_error() {
    printf '[%s] [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

# Writes a warning message with a timestamp to LOG_FILE for non-fatal anomalies, fallbacks, or
# user cancellations.
# Arguments: $1 - message text.
# Globals read: LOG_FILE.
# Returns: exit status of printf.
log_warn() {
    printf '[%s] [WARN]  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

# Logs a variable name, value and whether it is set or empty via Bash indirect expansion (${!var_name}).
# Arguments: $1 - name of a variable available in the current shell.
# Globals read: LOG_FILE, plus the variable named by $1.
# Returns: exit status of printf.
log_var() {
    local var_name="$1"
    local var_value="${!var_name}"
    local var_status="SET"
    [ -z "$var_value" ] && var_status="EMPTY"
    printf "[%s] [DEBUG] VAR: %s = '%s' [%s]\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$var_name" "$var_value" "$var_status" >> "$LOG_FILE"
}

# Writes a visual separator and title for a major phase to LOG_FILE.
# Arguments: $1 - section title.
# Globals read: LOG_FILE.
# Returns: exit status of the last echo.
log_header() {
    echo -e "\n================================================================================" >> "$LOG_FILE"
    printf '   %s\n' "$1" >> "$LOG_FILE"
    echo -e "================================================================================\n" >> "$LOG_FILE"
}

# Creates LOG_DIR and removes the oldest logs, so that the log of this session makes LOG_KEEP.
# Only regular files with the name pattern of the repacker are touched (symlinks are skipped). Must
# run before LOG_FILE for the current session is created, so LOG_KEEP - 1 previous logs remain.
# Globals read: LOG_DIR, LOG_KEEP.
# Returns: 0 on success; 1 when LOG_DIR cannot be created.
log_rotate() {

    local entry
    local i
    local -a logs=()

    mkdir -p "$LOG_DIR" || return 1

    for entry in "$LOG_DIR"/armbian-repacker_*.log; do

        if [ -f "$entry" ] && [ ! -L "$entry" ]; then
            logs+=("$entry")
        fi

    done

    for (( i = 0; i < ${#logs[@]} - (LOG_KEEP - 1); i++ )); do

        rm -f "${logs[i]}"

    done

}

# ==============================================================================
# 2. FORMATTING HELPERS
# Pure helpers with no state: sizes, durations and text.
# ==============================================================================

# Formats an elapsed duration in seconds as "HH:MM:SS" for session timing summaries.
# Arguments: $1 - non-negative integer number of seconds.
# Outputs: "HH:MM:SS" string on stdout.
# Returns: 0.
format_hms() {

    printf '%02d:%02d:%02d' $(( $1 / 3600 )) $(( $1 % 3600 / 60 )) $(( $1 % 60 ))

}

# Formats a byte count using binary IEC units (KiB, MiB, GiB...) and a byte suffix so displayed
# sizes match the binary units used by partitioning and BOOTSIZE.
# Arguments: $1 - non-negative byte count.
# Outputs: a formatted value such as "1.5GiB" on stdout; falls back to "<bytes> bytes" when numfmt
# cannot format the value.
# Returns: 0.
fmt_bytes() {

    numfmt --to=iec-i --suffix=B --round=nearest --format=%.1f "$1" 2>/dev/null || echo "$1 bytes"

}

# ==============================================================================
# 3. TERMINAL AND DIALOG SIZE
# ==============================================================================

# Dialog sizing (see dialog_size). The margin leaves room for the backtitle, the shadow of the box and
# some padding: measured with dialog, 6 rows and 8 columns leave at least one free line above and below
# the box and three free columns at its left. The minimum keeps the result usable on a tiny terminal.
DIALOG_MARGIN_ROWS=6
DIALOG_MARGIN_COLS=8
DIALOG_MIN_ROWS=10
DIALOG_MIN_COLS=40
DIALOG_SIZE=()

# Size of the terminal, set by get_terminal_size; the fallback is used when it cannot be measured
TERMINAL_FALLBACK_ROWS=24
TERMINAL_FALLBACK_COLS=80
TERMINAL_ROWS=0
TERMINAL_COLS=0
TERMINAL_SIZE_WARNED=0

# Measures the terminal and sets TERMINAL_ROWS and TERMINAL_COLS. stty reads the terminal of stdin, and
# /dev/tty covers a stdin that was redirected. A size is accepted only when both numbers are positive
# (a serial console often reports 0 0); the 10# prefix prevents leading zeros from being parsed as octal.
# When nothing works, the fallback size is set, the failure is logged (only once per run, the size is
# measured again at every call so terminal resizes take effect) and 1 is returned.
# Globals read: LINES, COLUMNS, TERMINAL_FALLBACK_ROWS, TERMINAL_FALLBACK_COLS, TERMINAL_SIZE_WARNED,
#               LOG_FILE.
# Globals modified: TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0 when a positive terminal size was measured; 1 when falling back to defaults.
get_terminal_size() {

    local method
    local size
    local rows
    local cols

    for method in stty_stdin stty_tty environment; do

        case "$method" in
            stty_stdin)     size=$(stty size 2>/dev/null) ;;
            stty_tty)       size=$( { stty size < /dev/tty; } 2>/dev/null) ;;
            environment)    size="${LINES:-} ${COLUMNS:-}" ;;
        esac

        read -r rows cols <<< "$size"

        if [[ "$rows" =~ ^[0-9]{1,6}$ && "$cols" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$rows))" -gt 0 ] && [ "$((10#$cols))" -gt 0 ]; then

            TERMINAL_ROWS=$(( 10#$rows ))
            TERMINAL_COLS=$(( 10#$cols ))

            return 0

        fi

    done

    TERMINAL_ROWS=$TERMINAL_FALLBACK_ROWS
    TERMINAL_COLS=$TERMINAL_FALLBACK_COLS

    if [ "$TERMINAL_SIZE_WARNED" -eq 0 ]; then

        TERMINAL_SIZE_WARNED=1
        log_warn "Could not measure the terminal: using ${TERMINAL_ROWS}x${TERMINAL_COLS} for the size of the dialogs."

    fi

    return 1

}

# Chooses the size of a dialog from the maximum the caller wants and from the size of the terminal.
# The terminal minus a margin (DIALOG_MARGIN_ROWS and DIALOG_MARGIN_COLS) is the largest size a dialog
# gets. Each dimension is decided on its own:
#   - a number that fits is kept; a number that does not fit becomes the size that fits
#   - auto, a missing or an invalid value becomes the size that fits (an invalid one is also logged)
#   - 0 is passed as it is: dialog sizes that dimension by itself, with no margin
# The optional third value is the height of the list of a menu, checklist or radiolist. When the height
# had to be reduced, the list is reduced in the same proportion (never below 1 line). With auto, the list
# is the height of the dialog minus 8, as in the build script of Armbian; a number is also kept within it
# when the height is auto.
# Sets DIALOG_SIZE (array): height, width and, when a third value was given, the height of the list.
# Use it as "${DIALOG_SIZE[@]}" right after the call. Must be called in the current shell (never inside
# a $(...) subshell), otherwise DIALOG_SIZE and TERMINAL_SIZE_WARNED updates would be lost.
# Arguments: $1 - height; $2 - width; $3 - height of the list (optional).
# Globals read: DIALOG_MARGIN_ROWS, DIALOG_MARGIN_COLS, DIALOG_MIN_ROWS, DIALOG_MIN_COLS,
#               TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_FALLBACK_ROWS, TERMINAL_FALLBACK_COLS,
#               TERMINAL_SIZE_WARNED, LOG_FILE.
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0.
dialog_size() {

    local -a requested=("${1:-}" "${2:-}" "${3:-}")
    local -a names=("height" "width" "list height")
    local -a kind=()
    local -a value=()
    local avail_h
    local avail_w
    local h
    local w
    local l
    local asked
    local i

    for i in 0 1 2; do

        if [ -z "${requested[i]}" ] || [ "${requested[i]}" = "auto" ]; then

            kind[i]="auto"

        elif [[ "${requested[i]}" =~ ^[0-9]{1,6}$ ]]; then

            value[i]=$(( 10#${requested[i]} ))
            kind[i]="num"
            [ "${value[i]}" -eq 0 ] && kind[i]="zero"

        else

            kind[i]="auto"
            log_warn "dialog_size: invalid ${names[i]} '${requested[i]}': using the calculated size."

        fi

    done

    get_terminal_size

    avail_h=$(( TERMINAL_ROWS - DIALOG_MARGIN_ROWS ))
    avail_w=$(( TERMINAL_COLS - DIALOG_MARGIN_COLS ))

    [ "$avail_h" -lt "$DIALOG_MIN_ROWS" ] && avail_h=$DIALOG_MIN_ROWS
    [ "$avail_w" -lt "$DIALOG_MIN_COLS" ] && avail_w=$DIALOG_MIN_COLS

    case "${kind[0]}" in
        zero)   h=0 ;;
        num)    h=${value[0]}; [ "$h" -gt "$avail_h" ] && h=$avail_h ;;
        *)      h=$avail_h ;;
    esac

    case "${kind[1]}" in
        zero)   w=0 ;;
        num)    w=${value[1]}; [ "$w" -gt "$avail_w" ] && w=$avail_w ;;
        *)      w=$avail_w ;;
    esac

    DIALOG_SIZE=("$h" "$w")

    if [ "$#" -ge 3 ]; then

        case "${kind[2]}" in

            zero)

                l=0
                ;;

            num)

                l=${value[2]}

                if [ "${kind[0]}" = "num" ] && [ "$h" -lt "${value[0]}" ]; then

                    # The height was reduced: the list follows in the same proportion
                    l=$(( l * h / value[0] ))

                elif [ "${kind[0]}" = "auto" ] && [ "$l" -gt $(( h - 8 )) ]; then

                    l=$(( h - 8 ))

                fi

                [ "$l" -lt 1 ] && l=1
                ;;

            *)

                l=0

                if [ "$h" -ne 0 ]; then

                    l=$(( h - 8 ))
                    [ "$l" -lt 1 ] && l=1

                fi
                ;;

        esac

        DIALOG_SIZE+=("$l")

    fi

    asked="'${1:-}' '${2:-}'"
    [ "$#" -ge 3 ] && asked+=" '$3'"

    log_debug "dialog_size: terminal ${TERMINAL_ROWS}x${TERMINAL_COLS}, asked $asked, result ${DIALOG_SIZE[*]}"

}

# ==============================================================================
# 4. EXIT HANDLING
# ==============================================================================

# Epoch seconds at the start of the session (set where the session header is written). on_exit
# uses it to log the total time. Empty until then, so an exit before that logs nothing.
SCRIPT_START=""

# Set when something must be printed AFTER the screen is cleared, otherwise it would be erased
EXIT_NOTE=""

# Kernel log level of the console. The kernel prints messages (loop devices, mounts, filesystem
# errors) straight to a text console (VT) and they would be drawn over the dialogs. The level is
# lowered to 1 while the repacker runs and set back to this value by on_exit. 7 is the kernel
# default, used if the current value cannot be read
ORIGINAL_LOG_LEVEL=$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null)

[[ "$ORIGINAL_LOG_LEVEL" =~ ^[0-7]$ ]] || ORIGINAL_LOG_LEVEL=7

# ------------------------------------------------------------------------------
# CLEANUP FUNCTION
# Unmounts all partitions, detaches the loop devices and removes the work directory.
# Called on exit (trap) and after verify_new_filesystems on the success path. Uses lazy unmount (-l)
# as fallback for stubborn mounts during error recovery. The work directory is removed with
# --one-file-system: a mount that is still there is never entered, so the content of an image can
# never be deleted by this step. The loop devices are cleared after they are detached, so a second
# call finds nothing to do (idempotent).
# Globals read: WORK_DIR, MNT_TGT_ROOT, MNT_TGT_BOOT, MNT_SRC_ROOT, MNT_SRC_BOOT, LOG_FILE.
# Globals modified: LOOP_TGT, LOOP_SRC (reset to empty strings once detached).
# Returns: 0.
# ------------------------------------------------------------------------------
cleanup_mounts() {

    if [ -z "$WORK_DIR" ]; then return; fi

    umount "$MNT_TGT_ROOT" "$MNT_TGT_BOOT" "$MNT_SRC_ROOT" "$MNT_SRC_BOOT" 2>/dev/null

    umount -l "$MNT_TGT_ROOT" "$MNT_TGT_BOOT" "$MNT_SRC_ROOT" "$MNT_SRC_BOOT" 2>/dev/null

    if [ -n "$LOOP_TGT" ]; then

        losetup -d "$LOOP_TGT" 2>/dev/null || log_warn "Could not detach the loop device $LOOP_TGT."
        LOOP_TGT=""

    fi

    if [ -n "$LOOP_SRC" ]; then

        losetup -d "$LOOP_SRC" 2>/dev/null || log_warn "Could not detach the loop device $LOOP_SRC."
        LOOP_SRC=""

    fi

    if [ -d "$WORK_DIR" ]; then
        rmdir "$WORK_DIR" 2>/dev/null || rm -rf --one-file-system "$WORK_DIR" 2>/dev/null
    fi

}

# Cleans up mounts and loop devices, removes the incomplete image, restores the terminal and kernel
# console log level, and exits with the status ($?) that triggered the EXIT, INT, TERM or HUP trap.
# Prints LOG_FILE only when it exists on disk, so an early failure before log creation never points
# to a missing file.
# Globals read: BACKTITLE, IMAGE_IN_PROGRESS, SCRIPT_START, THEME, ORIGINAL_LOG_LEVEL, EXIT_NOTE,
#               LOG_FILE, WORK_DIR, MNT_TGT_ROOT, MNT_TGT_BOOT, MNT_SRC_ROOT, MNT_SRC_BOOT.
# Globals modified: LOOP_TGT, LOOP_SRC, EXIT_NOTE, DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS,
#                   TERMINAL_SIZE_WARNED.
# Aborts: always terminates the process with the exit status ($?) that triggered the trap.
on_exit() {

    local rc=$?
    local elapsed

    # The signals are ignored from here until the process ends: the unmount of an image that has just
    # received the copy can take a long time to flush, and a second Ctrl+C (or a SIGTERM, or a dropped
    # SSH session) must not kill the cleanup halfway. Ignored signals are inherited by umount and
    # losetup, so they are not killed either
    trap - EXIT
    trap '' INT TERM HUP
    tput cnorm 2>/dev/null

    # Ctrl+C or SIGTERM while the image is being written: the steps below can take a while and the
    # screen would show nothing, so the user may think the repacker froze and close the terminal
    if { [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; } && [ -n "$IMAGE_IN_PROGRESS" ]; then

        dialog_size 11 60

        dialog --backtitle "$BACKTITLE" \
            --title "Wait" \
            --infobox "\nInterrupt received. Finishing the steps in progress...\n\nUnmounting the images and removing the incomplete one. This can take a while.\n\nDo not close the terminal." \
            "${DIALOG_SIZE[@]}"

    fi

    cleanup_mounts

    # An exit with an error while the output image was being written leaves a file that looks like an
    # image and is not one
    if [ "$rc" -ne 0 ] && [ -n "$IMAGE_IN_PROGRESS" ]; then

        rm -f -- "$IMAGE_IN_PROGRESS"

        log_warn "The repacking did not finish: the incomplete image $IMAGE_IN_PROGRESS was removed."
        EXIT_NOTE="The repacking did not finish. The incomplete image was removed."

    fi

    if [ -n "$SCRIPT_START" ]; then
        elapsed=$(( $(date +%s) - SCRIPT_START ))
        log "Session ended at $(date '+%d/%m/%Y %H:%M:%S'). Total time: $(format_hms "$elapsed") (exit status $rc)."
    fi

    [ -n "$THEME" ] && rm -f "$THEME"

    dmesg -n "$ORIGINAL_LOG_LEVEL" 2>/dev/null

    clear
    echo "Repacker finished or interrupted."

    [ -n "$EXIT_NOTE" ] && echo "$EXIT_NOTE"

    [ -f "$LOG_FILE" ] && echo "Log of this session: $LOG_FILE"

    exit "$rc"

}

trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Keeps the kernel messages out of the dialogs (restored by on_exit)
dmesg -n 1 2>/dev/null

# ==============================================================================
# 5. DIALOG HELPERS
# Messages with a fixed look. Every size goes through dialog_size.
# Each helper has a default size (the constants below) and accepts an optional height and width
# after the message, for a message that needs more room or less. A value that is not passed (or is
# empty) uses the default; "auto" and the other values are handled by dialog_size.
# ==============================================================================

# Default size (height and width) of each helper
DIALOG_ERROR_HEIGHT=12
DIALOG_ERROR_WIDTH=60
DIALOG_WAIT_HEIGHT=7
DIALOG_WAIT_WIDTH=60
DIALOG_WARNING_HEIGHT=14
DIALOG_WARNING_WIDTH=64
DIALOG_CONFIRM_HEIGHT=12
DIALOG_CONFIRM_WIDTH=64

# Shows an error dialog and ends the repacker with status 1 (on_exit does the cleanup and removes
# IMAGE_IN_PROGRESS when set). Must be called outside $(...) command substitutions so exit 1
# terminates the main shell rather than only a subshell.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
# Globals read: DIALOG_ERROR_HEIGHT, DIALOG_ERROR_WIDTH, BACKTITLE, LOG_FILE (plus dialog_size globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Aborts: always exits the script with status 1.
dialog_throw_error() {

    local message="$1"
    local height="${2:-$DIALOG_ERROR_HEIGHT}"
    local width="${3:-$DIALOG_ERROR_WIDTH}"

    log_error "Fatal error: $message"

    dialog_size "$height" "$width"

    dialog --backtitle "$BACKTITLE" \
           --title "Error" \
           --ok-label "OK" \
           --msgbox "\n$message\n\nLog of this session: $LOG_FILE" \
           "${DIALOG_SIZE[@]}"

    exit 1

}

# Ends the repacker with an error dialog when the previous command failed. It must be the first
# thing that runs after that command, because it reads its exit status ($?) before anything else.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
# Globals read: $? of the preceding command, LOG_FILE, DIALOG_ERROR_HEIGHT, DIALOG_ERROR_WIDTH,
#               BACKTITLE.
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED (on failure).
# Returns: 0 when the preceding command exited with 0.
# Aborts: exits the script with status 1 via dialog_throw_error when the preceding command failed.
dialog_assert_exit_status() {

    local status=$?
    local message="$1"
    local height="${2:-}"
    local width="${3:-}"

    if [ "$status" -ne 0 ]; then

        log_error "Command failed with exit status $status."
        dialog_throw_error "$message" "$height" "$width"

    fi

}

# Shows a non-blocking status box (--infobox) while a long step runs; it does not wait for a key.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
# Globals read: DIALOG_WAIT_HEIGHT, DIALOG_WAIT_WIDTH, BACKTITLE, LOG_FILE (plus dialog_size globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: exit status of dialog.
dialog_show_wait() {

    local message="$1"
    local height="${2:-$DIALOG_WAIT_HEIGHT}"
    local width="${3:-$DIALOG_WAIT_WIDTH}"

    log "Wait message: $message"

    dialog_size "$height" "$width"

    dialog --backtitle "$BACKTITLE" \
           --title "Please Wait" \
           --infobox "\n$message" \
           "${DIALOG_SIZE[@]}"

}

# Shows a yellow warning dialog (--colors with \Z3...\Zn) and waits for OK without aborting.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
# Globals read: DIALOG_WARNING_HEIGHT, DIALOG_WARNING_WIDTH, BACKTITLE, LOG_FILE (plus dialog_size
#               globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: exit status of dialog.
dialog_show_warning() {

    local message="$1"
    local height="${2:-$DIALOG_WARNING_HEIGHT}"
    local width="${3:-$DIALOG_WARNING_WIDTH}"

    log_warn "Warning shown to the user: $message"

    dialog_size "$height" "$width"

    dialog --backtitle "$BACKTITLE" \
           --title "⚠ Warning" \
           --ok-label "OK" \
           --colors \
           --msgbox "\n\Z3$message\Zn" \
           "${DIALOG_SIZE[@]}"

}

# Asks a question with two buttons and waits for the answer.
# Arguments: $1 - message text; $2 - label of the first button; $3 - label of the second button;
# $4 - height (optional); $5 - width (optional); $6 - "no" to make the second button the default
# one (optional).
# Globals read: DIALOG_CONFIRM_HEIGHT, DIALOG_CONFIRM_WIDTH, BACKTITLE, LOG_FILE (plus dialog_size
#               globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0 when the first button is chosen; 1 for the second button or Esc.
dialog_confirm() {

    local message="$1"
    local yes_label="$2"
    local no_label="$3"
    local height="${4:-$DIALOG_CONFIRM_HEIGHT}"
    local width="${5:-$DIALOG_CONFIRM_WIDTH}"
    local default_button="${6:-}"
    local default_option=()
    local status

    if [ "$default_button" = "no" ]; then
        default_option=(--defaultno)
    fi

    log "Question shown to the user: $message"

    dialog_size "$height" "$width"

    dialog --backtitle "$BACKTITLE" \
           --title "Confirm" \
           "${default_option[@]}" \
           --yes-label "$yes_label" \
           --no-label "$no_label" \
           --yesno "\n$message" \
           "${DIALOG_SIZE[@]}"

    status=$?

    log "Answer: $([ "$status" -eq 0 ] && echo "$yes_label" || echo "$no_label") (dialog exit status $status)"

    [ "$status" -eq 0 ]

}

# Like dialog_confirm, with a middle button (--extra-button, whose dialog exit status 3 is mapped
# to return code 2).
# Arguments: $1 - message text; $2, $3, $4 - labels of the first, middle and last buttons;
# $5 - height (optional); $6 - width (optional).
# Globals read: DIALOG_CONFIRM_HEIGHT, DIALOG_CONFIRM_WIDTH, BACKTITLE, LOG_FILE (plus dialog_size
#               globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0 for the first button, 2 for the middle one, and 1 for the last one or for Esc.
dialog_confirm_extra() {

    local message="$1"
    local first_label="$2"
    local middle_label="$3"
    local last_label="$4"
    local height="${5:-$DIALOG_CONFIRM_HEIGHT}"
    local width="${6:-$DIALOG_CONFIRM_WIDTH}"
    local status

    log "Question shown to the user: $message"

    dialog_size "$height" "$width"

    dialog --backtitle "$BACKTITLE" \
           --title "Confirm" \
           --yes-label "$first_label" \
           --extra-button --extra-label "$middle_label" \
           --no-label "$last_label" \
           --yesno "\n$message" \
           "${DIALOG_SIZE[@]}"

    status=$?

    log "Answer: dialog exit status $status ($first_label=0, $middle_label=3, $last_label=1)"

    if [ "$status" -eq 0 ]; then
        return 0
    elif [ "$status" -eq 3 ]; then
        return 2
    fi

    return 1

}

# ==============================================================================
# 6. IMAGE VALIDATION
# ==============================================================================

# Reads the devices and the filesystem types of the partitions of the original image, and ends the
# repacker with an error when a type is not one the repacker can read. With one partition it is the
# ROOT (with /boot inside it). With two partitions the first is the BOOT (ext2, ext4 or vfat) and the
# second is the ROOT. The ROOT can be ext4, f2fs, xfs or nilfs2. The image has to be attached already
# (LOOP_SRC): the types are detected on the partition nodes with blkid -p (low-level superblock
# probe, bypassing the blkid cache so recycled loop device numbers never return stale types), so the
# image is attached only once, read-only, and never changed.
# Globals read: SRC_PARTS, LOOP_SRC, LOG_FILE.
# Globals modified: SRC_BOOT_DEV, SRC_ROOT_DEV, SRC_ROOT_FSTYPE, SRC_BOOT_FSTYPE.
# Returns: 0 when all expected partition nodes exist and have supported filesystems.
# Aborts: exits with status 1 via dialog_throw_error if a partition node is missing or a filesystem
#         type is unsupported.
read_source_filesystems() {

    if [ "$SRC_PARTS" -eq 2 ]; then
        SRC_BOOT_DEV="${LOOP_SRC}p1"
        SRC_ROOT_DEV="${LOOP_SRC}p2"
    else
        SRC_BOOT_DEV=""
        SRC_ROOT_DEV="${LOOP_SRC}p1"
    fi

    # The partition nodes are created by udev: the image can be attached and a node still be missing
    if [ -n "$SRC_BOOT_DEV" ] && [ ! -b "$SRC_BOOT_DEV" ]; then
        dialog_throw_error "Error: partition device $SRC_BOOT_DEV was not created."
    fi

    if [ ! -b "$SRC_ROOT_DEV" ]; then
        dialog_throw_error "Error: partition device $SRC_ROOT_DEV was not created."
    fi

    SRC_ROOT_FSTYPE=$(blkid -p -o value -s TYPE "$SRC_ROOT_DEV" 2>>"$LOG_FILE")

    if [ -n "$SRC_BOOT_DEV" ]; then
        SRC_BOOT_FSTYPE=$(blkid -p -o value -s TYPE "$SRC_BOOT_DEV" 2>>"$LOG_FILE")
    else
        SRC_BOOT_FSTYPE="none"
    fi

    log_debug "Variable [SRC_BOOT_DEV] = '${SRC_BOOT_DEV:-<none>}'"
    log_debug "Variable [SRC_BOOT_FSTYPE] = '${SRC_BOOT_FSTYPE:-<empty>}'"
    log_debug "Variable [SRC_ROOT_DEV] = '$SRC_ROOT_DEV'"
    log_debug "Variable [SRC_ROOT_FSTYPE] = '${SRC_ROOT_FSTYPE:-<empty>}'"

    if [ -z "$SRC_BOOT_DEV" ]; then

        if ! [[ "$SRC_ROOT_FSTYPE" =~ ^(ext4|f2fs|xfs|nilfs2)$ ]]; then
            dialog_throw_error "Expected ext4, f2fs, xfs or nilfs2 on the first partition of the image, but found '${SRC_ROOT_FSTYPE:-none}'."
        fi

    else

        if ! [[ "$SRC_BOOT_FSTYPE" =~ ^(ext2|ext4|vfat)$ ]]; then
            dialog_throw_error "Expected ext2, ext4 or vfat on the first partition (/boot) of the image, but found '${SRC_BOOT_FSTYPE:-none}'."
        fi

        if ! [[ "$SRC_ROOT_FSTYPE" =~ ^(ext4|f2fs|xfs|nilfs2)$ ]]; then
            dialog_throw_error "Expected ext4, f2fs, xfs or nilfs2 on the second partition (root) of the image, but found '${SRC_ROOT_FSTYPE:-none}'."
        fi

    fi

    log "Filesystem validation passed: boot $SRC_BOOT_FSTYPE, root $SRC_ROOT_FSTYPE"

}

# ==============================================================================
# 7. IMAGE GUARDS, SOURCE ANALYSIS AND SPACE CHECK
# Read the facts of the original image, guard images in use, measure what has to be copied, and
# verify unmounting and new filesystems at completion. Functions here set the globals declared at the
# top (SRC_*, EXT4_*, *_BYTES) and are called outside $( ), so that an error ends the repacker
# through dialog_throw_error. Each docblock states whether the function operates on the image file,
# the attached read-only loop devices, or the mounted partitions.
# ==============================================================================

# Reads the type of the partition table, the number of partitions and the start sector of the first
# partition of the original image, and checks that the image is inside the scope of the repacker: an
# MBR (dos) table with one or two partitions and 512-byte sectors. The lowest start is used in case
# the table is out of order. Runs directly on ORIGINAL_IMAGE before losetup, and filters fdisk output
# to numeric tokens so trailing diagnostic warnings are never counted as extra partitions.
# Globals read: ORIGINAL_IMAGE, LOG_FILE.
# Globals modified: SRC_PTTYPE, SRC_PARTS, SRC_P1_START.
# Returns: 0 when the partition table is within scope.
# Aborts: exits with status 1 via dialog_throw_error if PTTYPE is not "dos", partition count is not
#         1 or 2, start sector cannot be parsed, or logical/physical sector size is not 512 bytes.
read_source_layout() {

    local starts

    SRC_PTTYPE=$(blkid -p -o value -s PTTYPE "$ORIGINAL_IMAGE" 2>>"$LOG_FILE")

    starts=$(LC_ALL=C fdisk -l -o Start "$ORIGINAL_IMAGE" 2>>"$LOG_FILE" \
        | awk '/^ *Start/ {f=1; next} f && $1 ~ /^[0-9]+$/ {print $1}' | sort -n)

    SRC_PARTS=$(grep -c . <<< "$starts")
    SRC_P1_START=$(head -n 1 <<< "$starts")

    log_debug "Variable [SRC_PTTYPE] = '${SRC_PTTYPE:-<empty>}'"
    log_debug "Variable [SRC_PARTS] = '$SRC_PARTS'"
    log_debug "Variable [SRC_P1_START] = '${SRC_P1_START:-<empty>}'"

    if [ "$SRC_PTTYPE" != "dos" ]; then
        dialog_throw_error "Error: the partition table of the original image is '${SRC_PTTYPE:-none}'.\n\nThis repacker only supports images with an MBR (dos) partition table."
    fi

    if [ "$SRC_PARTS" -ne 1 ] && [ "$SRC_PARTS" -ne 2 ]; then
        dialog_throw_error "Error: the original image has $SRC_PARTS partitions.\n\nThis repacker expects an image with one partition (the root, with /boot inside it) or two (/boot and the root)."
    fi

    if ! [[ "$SRC_P1_START" =~ ^[0-9]+$ ]]; then
        dialog_throw_error "Error: cannot read the partition table of the original image."
    fi

    if ! LC_ALL=C fdisk -l "$ORIGINAL_IMAGE" 2>>"$LOG_FILE" | grep -q 'Sector size (logical/physical): 512 bytes / 512 bytes'; then
        dialog_throw_error "Error: the original image does not use 512-byte sectors.\n\nThis repacker only supports 512-byte sectors."
    fi

}

# Tells if the output of dumpe2fs -h has the needs_recovery feature: the filesystem was not cleanly
# unmounted and its journal was not replayed. Accepts captured text so callers do not run dumpe2fs
# twice on the same device.
# Arguments: $1 - the output of dumpe2fs -h.
# Returns: 0 if "needs_recovery" is present; 1 otherwise.
needs_journal_recovery() {

    local info="$1"

    sed -n 's/^Filesystem features:[[:space:]]*//p' <<< "$info" | tr ' ' '\n' | grep -qx 'needs_recovery'

}

# Reads the ext4 traits of a partition of the original image: the features, the block size
# and the inode size. The new ROOTFS is created with exactly these, so that it never has a feature
# that the original image does not have (the defaults of mkfs.ext4 change with the version of
# e2fsprogs of the PC, and a kernel that does not know a feature cannot mount the filesystem).
# Features that only mean "the filesystem is in use" (needs_recovery, orphan_present, journal_dev,
# recover) are stripped because mkfs.ext4 cannot or must not create a fresh filesystem with them.
# Arguments: $1 - the partition device (e.g. the ROOT of the original image).
# Globals read: LOG_FILE.
# Globals modified: EXT4_FEATURES, EXT4_BLOCK_SIZE, EXT4_INODE_SIZE.
# Returns: 0 on success.
# Aborts: exits with status 1 via dialog_throw_error if the filesystem needs journal recovery or if
#         features, block size, or inode size cannot be read.
read_ext4_traits() {

    local dev="$1"
    local info

    info=$(LC_ALL=C dumpe2fs -h "$dev" 2>>"$LOG_FILE")

    # The original image is attached read-only, so a journal that needs recovery cannot be replayed and
    # the read-only mount fails with a message that says nothing about the cause
    if needs_journal_recovery "$info"; then
        dialog_throw_error "Error: the filesystem of the original image was not cleanly unmounted (it needs journal recovery).\n\nThe repacker reads the image read-only and cannot recover it. Attach a COPY of the image (losetup -fP --show), run e2fsck -fp on its partition, detach it and try again." 15 70
    fi

    EXT4_FEATURES=$(sed -n 's/^Filesystem features:[[:space:]]*//p' <<< "$info" \
        | tr ' ' '\n' | grep -vxE 'needs_recovery|orphan_present|journal_dev|recover|' | paste -sd,)

    EXT4_BLOCK_SIZE=$(awk -F: '$1 == "Block size" {gsub(/[[:space:]]/, "", $2); print $2}' <<< "$info")

    EXT4_INODE_SIZE=$(awk -F: '$1 == "Inode size" {gsub(/[[:space:]]/, "", $2); print $2}' <<< "$info")

    log_debug "Variable [EXT4_FEATURES] = '${EXT4_FEATURES:-<empty>}'"
    log_debug "Variable [EXT4_BLOCK_SIZE] = '${EXT4_BLOCK_SIZE:-<empty>}'"
    log_debug "Variable [EXT4_INODE_SIZE] = '${EXT4_INODE_SIZE:-<empty>}'"

    if [ -z "$EXT4_FEATURES" ] || ! [[ "$EXT4_BLOCK_SIZE" =~ ^[0-9]+$ ]] || ! [[ "$EXT4_INODE_SIZE" =~ ^[0-9]+$ ]]; then
        dialog_throw_error "Error: cannot read the ext4 features of the original image."
    fi

}

# Keeps only the ext4 features that the mkfs.ext4 of this PC can create, so that an older e2fsprogs
# does not stop the repacker. mkfs.ext4 -n validates a feature set on an empty sparse file without
# formatting it. Some features only work with others (resize_inode needs sparse_super...), so the
# features are added one by one, in as many rounds as needed until a round adds nothing.
# Globals read: WORK_DIR, EXT4_FEATURES, EXT4_BLOCK_SIZE, EXT4_INODE_SIZE, LOG_FILE.
# Globals modified: EXT4_FEATURES, EXT4_FEATURES_DROPPED.
# Returns: 0 when at least one feature is accepted.
# Aborts: exits with status 1 via dialog_throw_error if the sparse probe file cannot be created or
#         if mkfs.ext4 rejects every feature.
probe_ext4_features() {

    local probe_file="$WORK_DIR/ext4_probe.img"
    local -a pending=()
    local -a rejected=()
    local accepted=""
    local added=1
    local feature

    if ! truncate -s 64M "$probe_file" 2>>"$LOG_FILE"; then
        dialog_throw_error "Error: cannot create the temporary file to check the ext4 features."
    fi

    read -r -a pending <<< "${EXT4_FEATURES//,/ }"

    while [ "$added" -eq 1 ]; do

        added=0
        rejected=()

        for feature in "${pending[@]}"; do

            if mkfs.ext4 -n -F -O "none,${accepted:+$accepted,}$feature" -b "$EXT4_BLOCK_SIZE" -I "$EXT4_INODE_SIZE" "$probe_file" >/dev/null 2>&1; then
                accepted="${accepted:+$accepted,}$feature"
                added=1
            else
                rejected+=("$feature")
            fi

        done

        pending=("${rejected[@]}")

    done

    rm -f "$probe_file"

    # Not a single feature: the problem is mkfs.ext4 itself, not the age of this PC
    if [ -z "$accepted" ]; then
        dialog_throw_error "Error: the mkfs.ext4 of this PC accepts none of the ext4 features of the new ROOTFS."
    fi

    EXT4_FEATURES="$accepted"
    EXT4_FEATURES_DROPPED="${pending[*]}"

    log_debug "Variable [EXT4_FEATURES] = '$EXT4_FEATURES'"
    log_debug "Variable [EXT4_FEATURES_DROPPED] = '${EXT4_FEATURES_DROPPED:-<empty>}'"

}

# Chooses the ext4 traits of the new ROOTFS. When the ROOT of the original image is ext4 they are the
# ones of that image (read_ext4_traits, which also refuses an image that needs journal recovery).
# For any other filesystem there is nothing to copy and the conservative profile is used. Both paths
# run probe_ext4_features so an older host e2fsprogs degrades cleanly before any image is created.
# Globals read: SRC_ROOT_FSTYPE, SRC_ROOT_DEV, FALLBACK_EXT4_FEATURES, FALLBACK_EXT4_BLOCK_SIZE,
#               FALLBACK_EXT4_INODE_SIZE, WORK_DIR, LOG_FILE.
# Globals modified: EXT4_FEATURES, EXT4_FEATURES_DROPPED, EXT4_BLOCK_SIZE, EXT4_INODE_SIZE,
#                   EXT4_TRAITS_ORIGIN.
# Returns: 0 on success.
# Aborts: exits with status 1 via dialog_throw_error if read_ext4_traits or probe_ext4_features fails.
choose_ext4_traits() {

    if [ "$SRC_ROOT_FSTYPE" = "ext4" ]; then

        read_ext4_traits "$SRC_ROOT_DEV"

        EXT4_TRAITS_ORIGIN="from the original image"

    else

        EXT4_FEATURES="$FALLBACK_EXT4_FEATURES"
        EXT4_BLOCK_SIZE="$FALLBACK_EXT4_BLOCK_SIZE"
        EXT4_INODE_SIZE="$FALLBACK_EXT4_INODE_SIZE"
        EXT4_TRAITS_ORIGIN="from the conservative profile"

        log "The ROOT of the original image is $SRC_ROOT_FSTYPE: the new ROOTFS uses the conservative ext4 profile"
        log_debug "Variable [EXT4_FEATURES] = '$EXT4_FEATURES'"
        log_debug "Variable [EXT4_BLOCK_SIZE] = '$EXT4_BLOCK_SIZE'"
        log_debug "Variable [EXT4_INODE_SIZE] = '$EXT4_INODE_SIZE'"

    fi

    # Both profiles are checked: an older PC never stops the repacker because of a feature
    probe_ext4_features

    if [ -n "$EXT4_FEATURES_DROPPED" ]; then

        EXT4_TRAITS_ORIGIN+=", without the unsupported ones"
        log_warn "The mkfs.ext4 of this PC does not support these ext4 features, they are left out: $EXT4_FEATURES_DROPPED"

    fi

}

# Ends the repacker with an error when the ext2/ext4 BOOT partition of the original image needs
# journal recovery: a read-only mount cannot replay it, and a /boot read without it can miss files
# (an ext2 partition upgraded with a journal can carry needs_recovery too).
# Arguments: $1 - the BOOT partition device.
# Globals read: LOG_FILE.
# Returns: 0 when no journal recovery is pending.
# Aborts: exits with status 1 via dialog_throw_error if needs_recovery is set.
assert_boot_clean() {

    local dev="$1"
    local info

    info=$(LC_ALL=C dumpe2fs -h "$dev" 2>>"$LOG_FILE")

    if needs_journal_recovery "$info"; then
        dialog_throw_error "Error: the /boot partition of the original image was not cleanly unmounted (it needs journal recovery).\n\nThe repacker reads the image read-only and cannot recover it. Attach a COPY of the image (losetup -fP --show), run e2fsck -fp on its first partition, detach it and try again." 15 70
    fi

}

# Ends the repacker with an error when the first partition of the original image is an EFI System
# Partition (a FAT partition with an EFI directory). Those images are for UEFI machines and keep
# /boot inside the ROOT: the repacker supports ARM images with an MBR and an armbianEnv.txt only.
# It uses SRC_BOOT_FSTYPE and SRC_BOOT_DIR, so the BOOT partition has to be mounted already.
# Globals read: SRC_BOOT_FSTYPE, SRC_BOOT_DIR.
# Returns: 0 when the boot partition is not an EFI System Partition.
# Aborts: exits with status 1 via dialog_throw_error when SRC_BOOT_FSTYPE is "vfat" and
#         "$SRC_BOOT_DIR/EFI" exists.
assert_boot_not_esp() {

    if [ "$SRC_BOOT_FSTYPE" = "vfat" ] && [ -d "$SRC_BOOT_DIR/EFI" ]; then
        dialog_throw_error "Error: the first partition of the original image is an EFI System Partition (it has an EFI directory).\n\nThis repacker only supports ARM images with an MBR partition table and a /boot with armbianEnv.txt. UEFI images are not supported."
    fi

}

# Ends the repacker with an error when the /boot of the original image has symbolic links that cannot
# be copied right. The BOOT partition is FAT and cannot hold links, so rsync copies what each link
# points to (-L). An absolute link (-lname '/*') would be followed on this PC and not in the image,
# and a broken link (-xtype l) has nothing to copy. The links of Armbian (Image, uInitrd, dtb...)
# are relative.
# Globals read: SRC_BOOT_DIR, LOG_FILE.
# Returns: 0 when every symlink in SRC_BOOT_DIR is relative and resolves to an existing target.
# Aborts: exits with status 1 via dialog_throw_error if any absolute or dangling symlink is found.
assert_boot_links() {

    local bad

    bad=$(find "$SRC_BOOT_DIR" -type l \( -lname '/*' -o -xtype l \) -printf '  %P -> %l\n' 2>>"$LOG_FILE" | head -n 5)

    if [ -n "$bad" ]; then
        dialog_throw_error "Error: the /boot of the original image has symbolic links that cannot be copied:\n\n${bad//$'\n'/\\n}\n\nThe BOOT partition is FAT, so each link is copied as the file it points to. A link with an absolute path would be followed on this PC, and a broken link has nothing to copy. Fix the links in the original image and try again."
    fi

}

# Records in the log what the /etc/fstab of the original image declares for / and /boot, and whether
# it matches the partitions that were found. Diagnosis only: the repacker writes a new fstab, so
# nothing here ever stops it. Only UUID= and LABEL= can be checked on a PC (device paths like
# /dev/mmcblk* refer to target hardware).
# Globals read: MNT_SRC_ROOT, SRC_ROOT_DEV, SRC_BOOT_DEV, LOG_FILE.
# Returns: 0 (never aborts).
log_original_fstab() {

    local source
    local mount_point
    local dev
    local part
    local tag
    local value
    local found

    while read -r source mount_point _ || [ -n "$source" ]; do

        if [[ "$source" == \#* ]]; then
            continue
        fi

        case "$mount_point" in
            /)      dev="$SRC_ROOT_DEV"; part="ROOT" ;;
            /boot)  dev="$SRC_BOOT_DEV"; part="boot" ;;
            *)      continue ;;
        esac

        if [ -z "$dev" ]; then
            log_warn "Original fstab: $mount_point = $source (does NOT match: the original image has no boot partition)"
            continue
        fi

        case "$source" in
            UUID=*)   tag="UUID" ;;
            LABEL=*)  tag="LABEL" ;;
            *)        log "Original fstab: $mount_point = $source (not resolved)"; continue ;;
        esac

        value="${source#*=}"
        value="${value//\"/}"
        found=$(blkid -p -s "$tag" -o value "$dev" 2>>"$LOG_FILE")

        # UUIDs are not case sensitive, labels are
        if [ "$value" = "$found" ] || { [ "$tag" = "UUID" ] && [ "${value,,}" = "${found,,}" ]; }; then
            log "Original fstab: $mount_point = $source (matches the $part partition)"
        else
            log_warn "Original fstab: $mount_point = $source (does NOT match: the $part partition has $tag '${found:-<none>}')"
        fi

    done < "$MNT_SRC_ROOT/etc/fstab"

}

# Warns when armbianEnv.txt has rootflags or rootfstype and the ROOT of the original image is not
# ext4: those options were set for the old filesystem and remove_foreign_rootargs takes them out.
# Standalone rootfstype= lines are not warned about because every non-ext4 Armbian image has one and
# the standard rootdev/rootfstype rewrite already replaces it.
# Globals read: SRC_ROOT_FSTYPE, FOREIGN_ROOTARGS_REGEX, SRC_BOOT_DIR, LOG_FILE (plus
#               dialog_show_warning globals).
# Globals modified: DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED (when warning).
# Returns: 0.
warn_foreign_rootargs() {

    local lines

    if [ "$SRC_ROOT_FSTYPE" = "ext4" ]; then
        return 0
    fi

    lines=$(grep -E "$FOREIGN_ROOTARGS_REGEX" "$SRC_BOOT_DIR/armbianEnv.txt" 2>>"$LOG_FILE")

    if [ -n "$lines" ]; then
        log_warn "armbianEnv.txt has rootflags or rootfstype set for $SRC_ROOT_FSTYPE, they will be removed: $lines"
        dialog_show_warning "armbianEnv.txt has rootflags or rootfstype, set for $SRC_ROOT_FSTYPE:\n\n$lines\n\nThe new ROOTFS is ext4 and may not boot with them, so they will be removed from the new image. The other options are kept." 18 70
    fi

}

# Takes rootflags and rootfstype out of extraargs and extraboardargs (the last one on the kernel
# command line wins, and ext4 refuses the options of other filesystems) and removes a rootflags
# line, which a custom boot script could read. The other options of the lines are kept; the sed
# branch loop (:a ... ta) removes multiple occurrences on the same line.
# Arguments: $1 - armbianEnv.txt of the new image.
# Globals read: LOG_FILE.
# Returns: exit status of sed (checked by the caller with dialog_assert_exit_status).
remove_foreign_rootargs() {

    sed -i -E \
        -e '/^[[:space:]]*(extraargs|extraboardargs)=/{:a;s/(^[[:space:]]*[a-z]+=|[[:space:]])("?)(rootflags|rootfstype)=("[^"]*"|[^[:space:]"]*)/\1\2/;ta}' \
        -e '/^[[:space:]]*rootflags=/d' \
        "$1" >> "$LOG_FILE" 2>&1

}

# Adds to RSYNC_BOOT_OPTS what is left out of the copy of /boot, according to where it comes from:
# the lost+found of an ext2/ext4 partition, or what Windows creates on a FAT partition. A /boot that
# is inside the ROOT (SRC_BOOT_FSTYPE "none") needs nothing more. Runs before measure_boot so the
# dry-run measurement and the real rsync copy share the exact same options array.
# Globals read: SRC_BOOT_FSTYPE, RSYNC_BOOT_EXCLUDES_EXT, RSYNC_BOOT_EXCLUDES_VFAT, LOG_FILE.
# Globals modified: RSYNC_BOOT_OPTS.
# Returns: 0.
choose_boot_rsync_opts() {

    case "$SRC_BOOT_FSTYPE" in
        ext2|ext4)
            RSYNC_BOOT_OPTS+=("${RSYNC_BOOT_EXCLUDES_EXT[@]}")
            ;;
        vfat)
            RSYNC_BOOT_OPTS+=("${RSYNC_BOOT_EXCLUDES_VFAT[@]}")
            ;;
    esac

    log_debug "Variable [RSYNC_BOOT_OPTS] = '${RSYNC_BOOT_OPTS[*]}'"

}

# Runs rsync with the given options plus --dry-run --stats against the empty CHECK_DST_DIR and prints
# ONLY the summary lines. Returns the exit status of rsync via PIPESTATUS[0] (the pipeline would
# otherwise return grep's). LC_ALL=C keeps the --stats labels in English regardless of host locale.
# The size used is "Total transferred file size": it counts hard-linked files once, like the real
# copy does. "Total file size" counts every link, and overestimates the space on images with many.
# Arguments: $1 - source directory; the other arguments - rsync options.
# Globals read: CHECK_DST_DIR, LOG_FILE.
# Outputs: "Number of files..." and "Total transferred file size..." lines on stdout.
# Returns: exit status of rsync.
rsync_dry_run_stats() {

    local src="$1"
    local rc

    shift

    LC_ALL=C rsync "$@" --dry-run --stats "$src"/ "$CHECK_DST_DIR"/ 2>>"$LOG_FILE" \
        | grep -E '^(Number of files|Total transferred file size)'

    rc=${PIPESTATUS[0]}

    return "$rc"

}

# Measures the files that go to the BOOT partition (the /boot of the original image), using the
# already finalized RSYNC_BOOT_OPTS so dereferenced symlink targets (-L) are counted and excluded
# metadata folders are ignored.
# Globals read: RSYNC_BOOT_OPTS, SRC_BOOT_DIR, CHECK_DST_DIR, LOG_FILE.
# Globals modified: BOOT_USED_BYTES.
# Returns: 0 on success.
# Aborts: exits with status 1 via dialog_throw_error if rsync fails or BOOT_USED_BYTES cannot be parsed.
measure_boot() {

    local stats
    local rc

    log_debug "Executing command: rsync ${RSYNC_BOOT_OPTS[*]} --dry-run --stats $SRC_BOOT_DIR/ $CHECK_DST_DIR/"

    stats=$(rsync_dry_run_stats "$SRC_BOOT_DIR" "${RSYNC_BOOT_OPTS[@]}")
    rc=$?

    log_debug "BOOT dry-run summary (rsync exit status $rc): $(tr '\n' ' ' <<< "$stats")"

    if [ "$rc" -ne 0 ]; then
        dialog_throw_error "Error: cannot measure the /boot of the original image.\n\nDoes the image have a /boot directory?"
    fi

    BOOT_USED_BYTES=$(grep '^Total transferred file size' <<< "$stats" | tr -dc '0-9')

    if ! [[ "$BOOT_USED_BYTES" =~ ^[0-9]+$ ]]; then
        dialog_throw_error "Error: cannot read the size of the /boot of the original image."
    fi

    log "BOOT: the files to copy have $BOOT_USED_BYTES bytes"

}

# Measures the files that go to the ROOTFS partition (everything except /boot) and the space the
# partition needs for them: the data, an allowance for block rounding per file and per directory
# (small files still occupy whole filesystem blocks on ext4), and the headroom that must stay free.
# Globals read: RSYNC_ROOT_OPTS, MNT_SRC_ROOT, CHECK_DST_DIR, WASTE_PER_FILE, WASTE_PER_DIR,
#               ROOT_HEADROOM_BYTES, LOG_FILE.
# Globals modified: ROOT_USED_BYTES, ROOT_NEED_BYTES.
# Returns: 0 on success.
# Aborts: exits with status 1 via dialog_throw_error if rsync fails or ROOT_USED_BYTES cannot be parsed.
measure_root() {

    local stats
    local rc
    local files
    local regular
    local dirs
    local waste

    log_debug "Executing command: rsync ${RSYNC_ROOT_OPTS[*]} --dry-run --stats $MNT_SRC_ROOT/ $CHECK_DST_DIR/"

    stats=$(rsync_dry_run_stats "$MNT_SRC_ROOT" "${RSYNC_ROOT_OPTS[@]}")
    rc=$?

    log_debug "ROOT dry-run summary (rsync exit status $rc): $(tr '\n' ' ' <<< "$stats")"

    if [ "$rc" -ne 0 ]; then
        dialog_throw_error "Error: cannot measure the root filesystem of the original image."
    fi

    ROOT_USED_BYTES=$(grep '^Total transferred file size' <<< "$stats" | tr -dc '0-9')

    if ! [[ "$ROOT_USED_BYTES" =~ ^[0-9]+$ ]]; then
        dialog_throw_error "Error: cannot read the size of the root filesystem of the original image."
    fi

    # Falls back to the total number of files if this rsync does not print the breakdown
    files=$(sed -nE 's/^Number of files: ([0-9,]+).*/\1/p' <<< "$stats" | tr -d ',')
    regular=$(sed -nE 's/.*reg: ([0-9,]+).*/\1/p' <<< "$stats" | tr -d ',')
    dirs=$(sed -nE 's/.*dir: ([0-9,]+).*/\1/p' <<< "$stats" | tr -d ',')

    waste=$(( ${regular:-${files:-0}} * WASTE_PER_FILE + ${dirs:-0} * WASTE_PER_DIR ))

    ROOT_NEED_BYTES=$(( ROOT_USED_BYTES + waste + ROOT_HEADROOM_BYTES ))

    log "ROOT: data=$ROOT_USED_BYTES bytes | block allowance=$waste | headroom=$ROOT_HEADROOM_BYTES | needed=$ROOT_NEED_BYTES"

}

# Prints one "<mountpoint length>\t<device>\t<mountpoint>" line for every mount of the given loop
# devices and of their partitions, deepest mountpoint first so that nested mounts are released in the
# right order. Matching "l" followed by "p" (partitions) or "[" (bind mounts and subvolumes mounted
# directly on an unpartitioned loop device) also prevents "/dev/loop1" from matching "/dev/loop10".
# A device mounted in N places yields N lines. Prints nothing when none is mounted.
# Arguments: $@ - loop device paths (e.g. /dev/loop0).
# Outputs: tab-separated "<length>\t<device>\t<mountpoint>" lines on stdout, sorted longest first.
# Returns: 0.
list_loop_mounts() {

    local loop
    local dev
    local mp

    for loop in "$@"; do

        # An empty name would match every source that starts with "p" (proc, pstore)
        [ -n "$loop" ] || continue

        findmnt -rn -o SOURCE,TARGET 2>/dev/null \
            | awk -v l="$loop" '$1 == l || index($1, l "p") == 1 || index($1, l "[") == 1 {print $1, $2}'

    done | while read -r dev mp; do

        # findmnt -r escapes spaces and other characters of the mount point as \xNN
        mp=$(printf '%b' "$mp")

        printf '%s\t%s\t%s\n' "${#mp}" "$dev" "$mp"

    done | sort -t $'\t' -k1,1nr

}

# Prints the processes that use a mount point (as current directory, executable, open file or
# mapped file), one "<pid> (<name>)" per line. Scans /proc directly so optional packages like lsof
# or psmisc (fuser) are not required, and requires either an exact match or a trailing "/" so
# sibling directories sharing a prefix (e.g. /mnt/img2 vs /mnt/img) do not false-match.
# Arguments: $1 - mount point.
# Outputs: "<pid> (<comm>)" lines on stdout.
# Returns: 0.
list_mount_holders() {

    local mp="$1"
    local p

    for p in /proc/[0-9]*; do

        if { readlink "$p/cwd" "$p/exe" "$p"/fd/* 2>/dev/null
             awk '{ $1 = $2 = $3 = $4 = $5 = ""; sub(/^ +/, ""); print }' "$p/maps" 2>/dev/null
           } | awk -v m="$mp" 'index($0, m "/") == 1 || $0 == m { found = 1; exit } END { exit !found }'; then

            printf '%s (%s)\n' "${p#/proc/}" "$(cat "$p/comm" 2>/dev/null)"

        fi

    done

}

# Unmounts a mount point. Never lazy or forced: that would leave the image busy and bring back the
# late failures. LC_ALL=C keeps umount error diagnostics in English for dialogs and logs.
# Arguments: $1 - mount point.
# Globals modified: RELEASE_ERR (set to umount's combined stdout/stderr).
# Returns: exit status of umount.
release_mount() {

    RELEASE_ERR=$(LC_ALL=C umount "$1" 2>&1)

}

# Makes sure an image file is not attached to a loop device, and so not mounted. If it is, asks whether
# to release it: every mount is unmounted (never lazy or forced) and the loop devices are detached. A
# busy mount shows which processes hold it and lets the user close them and retry. Queries losetup -j,
# which matches by kernel backing inode so attachments created via symlinks or relative paths are also
# found. The repacker never works on an image that is not free: when it cannot be freed within 20
# passes (protecting against desktop automounters re-mounting immediately), it stops.
# Arguments: $1 - image file; $2 - what the image is, for the messages.
# Globals read: LOG_FILE (plus dialog_confirm and dialog_throw_error globals).
# Globals modified: RELEASE_ERR, EXIT_NOTE, DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS,
#                   TERMINAL_SIZE_WARNED.
# Returns: 0 once no loop device is attached to $1.
# Aborts: exits with status 0 when the user chooses "Exit"; exits with status 1 via dialog_throw_error
#         if the image is still attached after 20 passes.
ensure_image_free() {

    local file="$1"
    local what="$2"
    local pass
    local loop
    local entries
    local line
    local dev
    local mp
    local list
    local count
    local holders
    local -a loop_list
    local -a mount_lines

    for ((pass = 1; pass <= 20; pass++)); do

        mapfile -t loop_list < <(losetup -j "$file" -n -O NAME 2>/dev/null | sed '/^$/d')

        if [ "${#loop_list[@]}" -eq 0 ]; then
            log "$what is not attached to any loop device."
            return 0
        fi

        entries=$(list_loop_mounts "${loop_list[@]}")

        if [ "$pass" -eq 1 ]; then

            # The dialog shows at most 12 entries (it must fit the screen); the log gets all of them
            list=""
            count=0

            log_warn "$what is in use: ${#loop_list[@]} loop device(s) attached"

            for loop in "${loop_list[@]}"; do

                log_warn "  attached: $loop"

                count=$((count + 1))

                if [ "$count" -le 12 ]; then
                    list+="\n  $loop  (attached)"
                fi

            done

            if [ -n "$entries" ]; then

                mapfile -t mount_lines <<< "$entries"

                for line in "${mount_lines[@]}"; do

                    IFS=$'\t' read -r _ dev mp <<< "$line"

                    log_warn "  $dev -> $mp"

                    count=$((count + 1))

                    if [ "$count" -le 12 ]; then
                        list+="\n  $dev  ->  $mp"
                    fi

                done

            fi

            if [ "$count" -gt 12 ]; then
                list+="\n  ... and $((count - 12)) more"
            fi

            if ! dialog_confirm "$what is in use:\n$list\n\nThe repacker needs it free.\nUnmount and detach it now?" "Unmount" "Exit" 20 70; then

                log "Cancelled by the user: $what is in use."
                EXIT_NOTE="Nothing was modified."
                exit 0

            fi

        fi

        if [ -n "$entries" ]; then

            mapfile -t mount_lines <<< "$entries"

            for line in "${mount_lines[@]}"; do

                IFS=$'\t' read -r _ dev mp <<< "$line"

                while true; do

                    log "Trying to unmount $mp"

                    if release_mount "$mp"; then
                        break
                    fi

                    log_warn "Failed to unmount $mp: $RELEASE_ERR"

                    holders=$(list_mount_holders "$mp" | head -n 10)

                    if [ -z "$holders" ]; then
                        holders="(none identified)"
                    fi

                    log_warn "Processes using $mp: $(tr '\n' ' ' <<< "$holders")"

                    if ! dialog_confirm "Failed to unmount $mp:\n${RELEASE_ERR//$'\n'/\\n}\n\nProcesses using it:\n${holders//$'\n'/\\n}\n\nClose them (from another terminal or the desktop), then choose Retry." "Retry" "Exit" 20 70; then

                        log "Cancelled by the user: could not unmount $mp."
                        EXIT_NOTE="Nothing was modified."
                        exit 0

                    fi

                done

            done

        fi

        for loop in "${loop_list[@]}"; do

            while true; do

                log "Trying to detach $loop"

                if RELEASE_ERR=$(LC_ALL=C losetup -d "$loop" 2>&1); then
                    break
                fi

                log_warn "Failed to detach $loop: $RELEASE_ERR"

                if ! dialog_confirm "Failed to detach $loop:\n${RELEASE_ERR//$'\n'/\\n}\n\nSolve it, then choose Retry." "Retry" "Exit" 14 70; then

                    log "Cancelled by the user: could not detach $loop."
                    EXIT_NOTE="Nothing was modified."
                    exit 0

                fi

            done

        done

    done

    # Passes are repeated because something may attach or mount the image again as fast as it is released
    # (an automounter). The cap is a safety net against that.
    log_error "Could not free $what."

    dialog_throw_error "Error: could not free $what.\n\nUnmount it and detach its loop devices by hand (umount, then losetup -d) and run the repacker again." 13 66

}

# Success path only. Flushes everything and unmounts every mount of the two loop devices of the
# session (the mount points of the repacker and anything else that mounted them, like a desktop
# automounter) WITHOUT the lazy fallback, retrying for a few seconds in case something still holds
# one. If a mount stays, the image may not be clean, so the repacker stops (dialog_throw_error
# removes the image).
# Globals read: LOOP_TGT, LOOP_SRC, LOG_FILE.
# Returns: 0 when all mounts of LOOP_TGT and LOOP_SRC have been cleanly unmounted.
# Aborts: exits with status 1 via dialog_throw_error if any mount remains busy after 5 attempts.
unmount_checked() {

    local attempt
    local entries
    local line
    local mp
    local remaining
    local -a mount_lines

    log "Flushing data to the image (sync)"
    sync

    for ((attempt = 1; attempt <= 5; attempt++)); do

        entries=$(list_loop_mounts "$LOOP_TGT" "$LOOP_SRC")

        if [ -z "$entries" ]; then
            log "All mount points were unmounted"
            return 0
        fi

        mapfile -t mount_lines <<< "$entries"

        for line in "${mount_lines[@]}"; do

            IFS=$'\t' read -r _ _ mp <<< "$line"

            log_debug "Executing command: umount $mp (attempt $attempt)"
            umount "$mp" >> "$LOG_FILE" 2>&1

        done

        if [ -z "$(list_loop_mounts "$LOOP_TGT" "$LOOP_SRC")" ]; then
            log "All mount points were unmounted"
            return 0
        fi

        sleep 1

    done

    remaining=$(list_loop_mounts "$LOOP_TGT" "$LOOP_SRC" | cut -f3 | paste -sd' ' -)

    log_error "Could not unmount: $remaining"

    dialog_throw_error "Error: cannot unmount: $remaining\n\nThe image was not finished cleanly, so it will be removed." 12 66

}

# Read-only check of the two filesystems of the finished image. Nothing is mounted at this point.
# Runs before IMAGE_IN_PROGRESS is cleared so any filesystem corruption detected by fsck.vfat -n or
# e2fsck -fn (-f forces a check even on a clean superblock; -n prevents writes) aborts and deletes
# the defective image.
# Globals read: LOOP_TGT, LOG_FILE.
# Returns: 0 when both filesystems pass verification.
# Aborts: exits with status 1 via dialog_assert_exit_status if either fsck check fails.
verify_new_filesystems() {

    log "Checking the BOOT filesystem (fsck.vfat -n)"
    fsck.vfat -n "${LOOP_TGT}p1" >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: the check of the BOOT filesystem found problems.\n\nThe image will be removed. See the log for details."

    log "Checking the ROOTFS filesystem (e2fsck -fn)"
    e2fsck -fn "${LOOP_TGT}p2" >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: the check of the ROOTFS filesystem found problems.\n\nThe image will be removed. See the log for details."

    log "Both filesystems are clean"

}

# Prints the usable bytes of a BOOT partition after reserving room for FAT tables and cluster slack.
# Arguments: $1 - size of the partition in MiB.
# Globals read: BOOT_USABLE_PERCENT.
# Outputs: usable byte count on stdout.
# Returns: 0.
boot_usable_bytes() {

    echo $(( $1 * 1048576 * BOOT_USABLE_PERCENT / 100 ))

}

# Checks whether the /boot of the original image fits in a BOOT partition of the given size.
# Arguments: $1 - size of the partition in MiB.
# Globals read: BOOT_USED_BYTES, BOOT_USABLE_PERCENT.
# Returns: 0 when BOOT_USED_BYTES fits within the usable capacity; 1 otherwise.
boot_fits() {

    [ "$BOOT_USED_BYTES" -le "$(boot_usable_bytes "$1")" ]

}

# ==============================================================================
# 8. OUTPUT NAME, LABELS AND REVIEW
# The questions that shape the new image. Each one is asked in a loop: an invalid answer shows what is
# wrong and asks again, it never ends the repacker. Cancel ends it, like the other menus.
# ==============================================================================

# Prints a string without the spaces at its start and at its end using pure Bash parameter expansion
# (avoids spawning external processes inside dialog validation loops).
# Arguments: $1 - the string.
# Outputs: trimmed string on stdout.
# Returns: 0.
trim_spaces() {

    local text="$1"

    text="${text#"${text%%[![:space:]]*}"}"
    text="${text%"${text##*[![:space:]]}"}"

    echo "$text"

}

# Checks whether the text is a valid label of the BOOT partition (FAT32: 1 to 11 ASCII characters).
# Only letters, digits, _ and - are accepted: they work in both filesystems (mkfs.vfat rejects many
# other characters and mke2fs truncates long labels). LC_ALL=C ensures [A-Za-z] matches ASCII letters
# only, never locale-specific accented characters.
# Arguments: $1 - the label.
# Returns: 0 when valid; 1 otherwise.
valid_boot_label() {

    local LC_ALL=C

    [[ "$1" =~ ^[A-Za-z0-9_-]{1,11}$ ]]

}

# Checks whether the text is a valid label of the ROOTFS partition (ext4: 1 to 16 ASCII bytes).
# LC_ALL=C guarantees 1 character equals 1 byte so labels never exceed ext4's 16-byte volume-name
# field (which mke2fs would otherwise truncate silently).
# Arguments: $1 - the label.
# Returns: 0 when valid; 1 otherwise.
valid_root_label() {

    local LC_ALL=C

    [[ "$1" =~ ^[A-Za-z0-9_-]{1,16}$ ]]

}

# Asks for the labels of the two partitions. Sets BOOT_LABEL and ROOT_LABEL, in the case the user
# typed (Armbian itself uses lowercase labels). On validation error, keeps the user's current edits
# in the form so fixing one field does not discard the other. Reset (dialog exit code 3) puts the
# defaults back in the fields.
# Globals read: DEFAULT_BOOT_LABEL, DEFAULT_ROOT_LABEL, BACKTITLE, LOG_FILE (plus dialog_size and
#               dialog_show_warning globals).
# Globals modified: BOOT_LABEL, ROOT_LABEL, EXIT_NOTE, DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS,
#                   TERMINAL_SIZE_WARNED.
# Returns: 0 when valid labels are accepted.
# Aborts: exits with status 0 when the user cancels or presses Esc.
ask_labels() {

    local boot="$DEFAULT_BOOT_LABEL"
    local root="$DEFAULT_ROOT_LABEL"
    local values
    local status
    local error
    local -a fields

    while true; do

        dialog_size 16 70 2

        values=$(dialog --backtitle "$BACKTITLE" \
            --title "Partition Labels" \
            --ok-label "Accept" \
            --extra-button --extra-label "Reset" \
            --cancel-label "Cancel" \
            --form "\nLabels of the two partitions. Use letters, digits, _ and - only.\n\nBOOT: up to 11 characters.\nROOTFS: up to 16 characters.\n\nEdit with Backspace/Delete. Reset goes back to $DEFAULT_BOOT_LABEL and $DEFAULT_ROOT_LABEL." \
            "${DIALOG_SIZE[@]}" \
            "BOOT label:" 1 1 "$boot" 1 16 12 11 \
            "ROOTFS label:" 2 1 "$root" 2 16 17 16 \
            3>&1 1>&2 2>&3)

        status=$?

        log_debug "Variable [LABELS_DIALOG_EXIT_STATUS] = '$status'"

        if [ "$status" -eq 3 ]; then

            log "Labels reset to the defaults"

            boot="$DEFAULT_BOOT_LABEL"
            root="$DEFAULT_ROOT_LABEL"

            continue

        fi

        if [ "$status" -ne 0 ]; then

            log_warn "User cancelled the labels selection"
            EXIT_NOTE="Nothing was modified."
            exit 0

        fi

        mapfile -t fields <<< "$values"

        boot=$(trim_spaces "${fields[0]:-}")
        root=$(trim_spaces "${fields[1]:-}")

        error=""

        if ! valid_boot_label "$boot"; then
            error="BOOT label: 1 to 11 characters, only letters, digits, _ and -."
        elif ! valid_root_label "$root"; then
            error="ROOTFS label: 1 to 16 characters, only letters, digits, _ and -."
        fi

        if [ -n "$error" ]; then

            log_warn "Invalid labels (BOOT='$boot' ROOTFS='$root'): $error"

            dialog_show_warning "$error\n\nPlease correct it."

            continue

        fi

        BOOT_LABEL="$boot"
        ROOT_LABEL="$root"

        log "Labels chosen: BOOT='$BOOT_LABEL' ROOTFS='$ROOT_LABEL'"

        return 0

    done

}

# Prints the first free name for the new image when the default one is taken:
# repacked_<name>_2.img, then _3, and so on. Tests -L alongside -e because -e returns false on a
# broken symlink, whose directory entry still exists and would block file creation.
# Globals read: IMAGE_NAME, REPACKED_IMAGES_DIR.
# Outputs: unused filename (basename with .img) on stdout.
# Returns: 0.
suggest_output_name() {

    local base="${IMAGE_NAME%.img}"
    local number=2
    local name="repacked_${base}_${number}.img"

    while [ -e "$REPACKED_IMAGES_DIR/$name" ] || [ -L "$REPACKED_IMAGES_DIR/$name" ]; do

        number=$((number + 1))
        name="repacked_${base}_${number}.img"

    done

    echo "$name"

}

# Checks the name of the new image file. Counts UTF-8 bytes (wc -c) rather than characters because
# Linux filesystems limit filenames to 255 bytes (NAME_MAX), and blocks path separators, control
# characters, leading "." (hidden files, ".", ".."), leading "-" (CLI flag confusion), and existing
# entries (including broken symlinks via -L).
# Arguments: $1 - the file name (with .img).
# Globals read: REPACKED_IMAGES_DIR.
# Globals modified: NAME_ERROR (empty when valid, human-readable reason otherwise).
# Returns: 0 when valid; 1 otherwise.
validate_output_name() {

    local name="$1"
    local bytes

    NAME_ERROR=""

    bytes=$(printf '%s' "$name" | wc -c)

    if [ "$name" = ".img" ]; then
        NAME_ERROR="The name is empty."
    elif [ "$bytes" -gt 255 ]; then
        NAME_ERROR="The name is too long (255 bytes at most)."
    elif [[ "$name" == */* ]] || [[ "$name" == *\\* ]]; then
        NAME_ERROR="The name cannot contain / or \\."
    elif [[ "$name" =~ [[:cntrl:]] ]]; then
        NAME_ERROR="The name cannot contain control characters."
    elif [[ "$name" == .* ]] || [[ "$name" == -* ]]; then
        NAME_ERROR="The name cannot start with . or -."
    elif [ -e "$REPACKED_IMAGES_DIR/$name" ] || [ -L "$REPACKED_IMAGES_DIR/$name" ]; then
        NAME_ERROR="A file with this name already exists in the repacked images folder."
    fi

    [ -z "$NAME_ERROR" ]

}

# Asks for the name of the new image. Sets IMAGE. Reset (dialog exit code 3) puts the suggested
# name back in the field. Unlike top-level menus, Cancel returns 1 instead of exiting so
# resolve_output_image can return the user to the Replace / Rename / Exit prompt.
# Globals read: IMAGE_NAME, REPACKED_IMAGES_DIR, BACKTITLE, LOG_FILE (plus dialog_size and
#               dialog_show_warning globals).
# Globals modified: IMAGE, NAME_ERROR, DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS,
#                   TERMINAL_SIZE_WARNED.
# Returns: 0 when a valid unused name was accepted; 1 when the user cancelled.
ask_output_name() {

    local suggested
    local name
    local text
    local status

    suggested=$(suggest_output_name)
    name="$suggested"

    while true; do

        dialog_size 13 76

        text=$(dialog --backtitle "$BACKTITLE" \
            --title "Name of the New Image" \
            --ok-label "Accept" \
            --extra-button --extra-label "Reset" \
            --cancel-label "Cancel" \
            --inputbox "\nName of the new image file (it is created in the repacked images folder, and .img is added when missing).\n\nReset goes back to the suggested name." \
            "${DIALOG_SIZE[@]}" "$name" \
            3>&1 1>&2 2>&3)

        status=$?

        log_debug "Variable [NAME_DIALOG_EXIT_STATUS] = '$status'"

        if [ "$status" -eq 3 ]; then

            log "Name reset to the suggested one: $suggested"

            name="$suggested"

            continue

        fi

        if [ "$status" -ne 0 ]; then

            log "The user cancelled the new name"

            return 1

        fi

        name=$(trim_spaces "$text")

        # The extension is .img in lowercase: a missing one is added and .IMG or .Img is normalized
        if [[ "${name,,}" == *.img ]]; then
            name="${name%.*}.img"
        else
            name="${name}.img"
        fi

        if ! validate_output_name "$name"; then

            log_warn "Invalid name '$name': $NAME_ERROR"

            dialog_show_warning "$NAME_ERROR\n\nPlease choose another name."

            # What was typed stays in the field, without the .img that was added
            name=$(trim_spaces "$text")

            continue

        fi

        IMAGE="$REPACKED_IMAGES_DIR/$name"

        log "New image name: $name"

        return 0

    done

}

# Settles what happens when the new image already exists: replace it (after making sure it is free) or
# use another name. The file that is the original image itself (-ef compares device and inode, catching
# symlinks, hard links, and bind mounts), or a directory, cannot be replaced.
# Globals read: ORIGINAL_IMAGE, IMAGE_NAME, REPACKED_IMAGES_DIR, BACKTITLE, LOG_FILE.
# Globals modified: IMAGE, REPLACE_EXISTING, NAME_ERROR, RELEASE_ERR, EXIT_NOTE, DIALOG_SIZE,
#                   TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0 once IMAGE points to a free new path or an existing file cleared for replacement.
# Aborts: exits with status 0 when the user chooses "Exit" (here or inside ensure_image_free); exits
#         with status 1 via ensure_image_free if an existing output image cannot be released.
resolve_output_image() {

    local reason
    local answer

    REPLACE_EXISTING=0

    while [ -e "$IMAGE" ] || [ -L "$IMAGE" ]; do

        reason=""

        if [ -d "$IMAGE" ]; then
            reason="is a directory"
        elif [ "$ORIGINAL_IMAGE" -ef "$IMAGE" ]; then
            reason="is the original image itself"
        fi

        if [ -n "$reason" ]; then

            if ! dialog_confirm "This name cannot be used:\n$IMAGE\n\nIt $reason, so it cannot be replaced.\n\nChoose another name?" "Rename" "Exit" 13 76; then

                EXIT_NOTE="Nothing was modified."
                exit 0

            fi

            # Cancelling the name dialog asks the question again
            ask_output_name

            continue

        fi

        dialog_confirm_extra "The repacked image already exists:\n$IMAGE" "Replace" "Rename" "Exit" 12 76
        answer=$?

        case "$answer" in

            0)
                ensure_image_free "$IMAGE" "The repacked image"
                REPLACE_EXISTING=1
                log "The existing image will be replaced"
                return 0
                ;;

            2)
                # Cancelling the name dialog asks the question again
                ask_output_name
                ;;

            *)
                EXIT_NOTE="Nothing was modified."
                exit 0
                ;;

        esac

    done

}

# The last dialog, with everything that was chosen. Nothing is created before the user starts it:
# every step before this point only read the original image or ran dry-runs, so choosing Exit leaves
# the filesystem untouched.
# Globals read: OUTPUT_SIZE, P2_START, REPLACE_EXISTING, ORIGINAL_SIZE, SRC_ROOT_FSTYPE, SRC_PARTS,
#               SRC_BOOT_FSTYPE, IMAGE_NAME, IMAGE, BOOT_MIB, BOOT_LABEL, BOOT_USED_BYTES,
#               ROOT_LABEL, ROOT_USED_BYTES, EXT4_FEATURES_DROPPED, LOG_FILE (plus dialog_confirm
#               globals).
# Globals modified: EXIT_NOTE, DIALOG_SIZE, TERMINAL_ROWS, TERMINAL_COLS, TERMINAL_SIZE_WARNED.
# Returns: 0 when the user chooses "Start".
# Aborts: exits with status 0 when the user chooses "Exit" or presses Esc.
show_review() {

    local root_size
    local file_note="a new file"
    local size_note=""
    local layout_note
    local root_note
    local text
    local height=18

    root_size=$(( OUTPUT_SIZE - P2_START * 512 ))

    if [ "$REPLACE_EXISTING" -eq 1 ]; then
        file_note="REPLACES the existing file"
    fi

    if [ "$OUTPUT_SIZE" -gt "$ORIGINAL_SIZE" ]; then
        size_note=" (original: $(fmt_bytes "$ORIGINAL_SIZE"))"
    fi

    root_note="$SRC_ROOT_FSTYPE"

    if [ "$SRC_ROOT_FSTYPE" != "ext4" ]; then
        root_note="$SRC_ROOT_FSTYPE -> ext4"
    fi

    if [ "$SRC_PARTS" -eq 2 ]; then
        layout_note="2 partitions (boot: $SRC_BOOT_FSTYPE, rootfs: $root_note)"
    else
        layout_note="1 partition ($root_note)"
    fi

    text="Original image:\n  $IMAGE_NAME\n  layout: $layout_note\nNew image:\n  $(basename "$IMAGE")\n  size $(fmt_bytes "$OUTPUT_SIZE")$size_note - $file_note\n\nBOOT    FAT32  ${BOOT_MIB} MiB  label $BOOT_LABEL  (files: $(fmt_bytes "$BOOT_USED_BYTES"))\nROOTFS  ext4   $(fmt_bytes "$root_size")  label $ROOT_LABEL  (data: $(fmt_bytes "$ROOT_USED_BYTES"))"

    if [ -n "$EXT4_FEATURES_DROPPED" ]; then
        text+="\n\next4 features left out (not supported by this PC):\n$EXT4_FEATURES_DROPPED"
        height=22
    fi

    log "Review: original=$IMAGE_NAME layout=${SRC_PARTS}p(${SRC_BOOT_FSTYPE}/${SRC_ROOT_FSTYPE}) new=$IMAGE size=$OUTPUT_SIZE boot=${BOOT_MIB}MiB/$BOOT_LABEL rootfs=${root_size}B/$ROOT_LABEL replace=$REPLACE_EXISTING"

    if ! dialog_confirm "$text" "Start" "Exit" "$height" 78; then

        log "Cancelled by the user at the review"
        EXIT_NOTE="Nothing was modified."
        exit 0

    fi

}

# ==============================================================================
# MAIN FLOW
# From here on the script runs: only the functions above are used.
# ==============================================================================

# log_rotate runs before LOG_FILE is created so it prunes old logs down to LOG_KEEP - 1 first;
# EXIT_NOTE carries any failure message across the screen clear in on_exit
log_rotate || { EXIT_NOTE="CRITICAL ERROR: could not create the log directory $LOG_DIR."; exit 1; }

echo "" > "$LOG_FILE"

DATE_TIME=$(date '+%d/%m/%Y %H:%M:%S')
SCRIPT_START=$(date +%s)

log_header "New Repack Session: $DATE_TIME"

log "Collecting System Info..."
log "Process ID: $$"
log "User: $(whoami) (UID: $EUID)"
log_debug "Hostname: $(hostname)"
log_debug "Script directory: $SCRIPT_DIR"
log_debug "Shell: $SHELL ($BASH_VERSION)"
log_debug "Operating System: $(uname -s) $(uname -r) $(uname -m)"
log_debug "CPU Cores: $(nproc)"
log_debug "Total Memory: $(awk '/^MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo)"
log_debug "Available Disk Space (script directory): $(df -h "$SCRIPT_DIR" | awk 'NR==2 {print $4}')"
log_debug "fdisk: $(fdisk --version 2>&1 | head -n1)"
log_debug "rsync: $(rsync --version 2>&1 | head -n1)"

log_var WORK_DIR
log_var ORIGINAL_IMAGES_DIR
log_var REPACKED_IMAGES_DIR

# The theme is written to a temporary file (removed by on_exit) and exported, so that every dialog
# uses it without setting DIALOGRC at each call
THEME=$(mktemp)

printf "%s\n" "$THEME_CONTENT" > "$THEME"

export DIALOGRC="$THEME"

log_debug "Dialog theme file: $THEME"

log_header "DIRECTORY STRUCTURE CHECK"

if [ ! -d "$ORIGINAL_IMAGES_DIR" ]; then
    log_warn "Original images directory does not exist: $ORIGINAL_IMAGES_DIR"
    log "FS Operation: CREATE on '$ORIGINAL_IMAGES_DIR' - Creating directory"

    mkdir -p "$ORIGINAL_IMAGES_DIR"

    log_error "Directory created but no images available"
    dialog_throw_error "The directory '$ORIGINAL_IMAGES_DIR' did not exist and was created.\nPlease add your Armbian .img files to it and run the script again."

else
    log "Original images directory exists: $ORIGINAL_IMAGES_DIR"
fi

if [ ! -d "$REPACKED_IMAGES_DIR" ]; then
    log_warn "Repacked images directory does not exist: $REPACKED_IMAGES_DIR"
    log "FS Operation: CREATE on '$REPACKED_IMAGES_DIR' - Creating directory"
    mkdir -p "$REPACKED_IMAGES_DIR"
    log "Created repacked images directory"
else
    log "Repacked images directory exists: $REPACKED_IMAGES_DIR"
fi


# The folder must be writable: a read-only filesystem or a missing permission is found now, not after
# the analysis of the image
WRITE_TEST=$(mktemp -p "$REPACKED_IMAGES_DIR" ".write-test.XXXXXX" 2>>"$LOG_FILE")

if [ -z "$WRITE_TEST" ]; then
    dialog_throw_error "Error: cannot write to the repacked images folder:\n$REPACKED_IMAGES_DIR"
fi

rm -f -- "$WRITE_TEST"

log_header "IMAGE DISCOVERY"

# Collect .img files into an array of (Tag Description) pairs for dialog --menu.
# find -print0 + sort -z via process substitution handles filenames with spaces or newlines, avoids
# literal "*.img" expansion on an empty folder, and populates OPTIONS in the current shell.
OPTIONS=()

log "Scanning for .img files in $ORIGINAL_IMAGES_DIR"
log_debug "Executing command: find $ORIGINAL_IMAGES_DIR -maxdepth 1 -name '*.img' -print0"

while IFS= read -r -d $'\0' file; do

    FILENAME=$(basename "$file")
    log_debug "Found image file: $FILENAME"

    # Tag: filename | Description: size of the file
    OPTIONS+=("$FILENAME" "$(fmt_bytes "$(stat -c%s "$file")")")

done < <(find "$ORIGINAL_IMAGES_DIR" -maxdepth 1 -name "*.img" -print0 | sort -z)

log_debug "Variable [IMAGES_FOUND] = '$((${#OPTIONS[@]}/2))'"
if [ ${#OPTIONS[@]} -gt 0 ]; then
    log_debug "AVAILABLE_IMAGES: ${OPTIONS[*]}"
fi

# Check if any images were found
if [ ${#OPTIONS[@]} -eq 0 ]; then
    log_error "No .img files found in directory"
    dialog_throw_error "No .img files found in '$ORIGINAL_IMAGES_DIR'. Please add some images and try again."
fi

log "Found $((${#OPTIONS[@]}/2)) image(s)"

log_header "USER IMAGE SELECTION"

# Image selection menu. dialog_size runs outside the command substitution: it sets DIALOG_SIZE, and
# a subshell would lose it
log "Displaying image selection dialog to user"

dialog_size "auto" "auto" "auto"

IMAGE_NAME=$(dialog --backtitle "$BACKTITLE" \
    --title "Image Selection" \
    --ok-label "Select" \
    --cancel-label "Cancel" \
    --menu "\nSelect an .img file to process:" \
    "${DIALOG_SIZE[@]}" \
    "${OPTIONS[@]}" \
    3>&1 1>&2 2>&3)

EXIT_STATUS="$?"
log_debug "Variable [DIALOG_EXIT_STATUS] = '$EXIT_STATUS'"

if [ "$EXIT_STATUS" -ne 0 ]; then
    log_warn "User cancelled image selection"
    EXIT_NOTE="Nothing was modified."
    exit 0
fi

log_debug "Variable [SELECTED_IMAGE] = '$IMAGE_NAME'"
log "User selected: $IMAGE_NAME"

ORIGINAL_IMAGE="$ORIGINAL_IMAGES_DIR/$IMAGE_NAME"
log_debug "Variable [ORIGINAL_IMAGE_PATH] = '$ORIGINAL_IMAGE'"

log_header "IMAGE VALIDATION"

dialog_show_wait "Validating image file. Please wait..."

if [ ! -f "$ORIGINAL_IMAGE" ] || [ ! -r "$ORIGINAL_IMAGE" ]; then
    dialog_throw_error "Error: $IMAGE_NAME is not a readable file."
fi

# The repacker only works on images that are free: an attached or mounted one is released, with the
# consent of the user, or refused
ensure_image_free "$ORIGINAL_IMAGE" "The original image"

# Scope of the repacker (MBR, one or two partitions, 512-byte sectors): checked before anything is attached
read_source_layout

log_header "SOURCE IMAGE ANALYSIS"

dialog_show_wait "Reading the original image. Please wait..."

log "Creating mount point directories"
log_debug "Executing command: mkdir -p $MNT_SRC_ROOT $MNT_SRC_BOOT $MNT_TGT_BOOT $MNT_TGT_ROOT $CHECK_DST_DIR"
mkdir -p "$MNT_SRC_ROOT" "$MNT_SRC_BOOT" "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" "$CHECK_DST_DIR"
dialog_assert_exit_status "Error: cannot create working directories."
log "Mount directories created"

# The original image is attached read-only: it must never be modified
log "Setting up read-only loop device for original image"
log_debug "Executing command: losetup -r -fP --show $ORIGINAL_IMAGE"
LOOP_SRC=$(losetup -r -fP --show "$ORIGINAL_IMAGE" 2>>"$LOG_FILE")
dialog_assert_exit_status "Error: cannot setup loop device for original image."
log "Loop device attached: $LOOP_SRC"

# Wait for udev to create the partition nodes
udevadm settle --timeout=30 >> "$LOG_FILE" 2>&1

# The devices and the filesystem types of the original image (it also checks the partition nodes)
read_source_filesystems

# Before mounting: the ext4 traits of the new ROOTFS. An ext4 original that needs journal recovery
# cannot be mounted read-only, so it is refused here
choose_ext4_traits

if [[ "$SRC_BOOT_FSTYPE" =~ ^ext[24]$ ]]; then
    assert_boot_clean "$SRC_BOOT_DEV"
fi

ROOT_MOUNT_ERROR="Error: cannot mount the original image partition read-only."

if [ "$SRC_ROOT_FSTYPE" != "ext4" ]; then
    ROOT_MOUNT_ERROR="Error: cannot mount the $SRC_ROOT_FSTYPE root of the original image read-only.\n\nThe usual causes: this PC's kernel has no support for $SRC_ROOT_FSTYPE (see /proc/filesystems), or the filesystem was not cleanly unmounted and has a log that a read-only image cannot replay. Check a COPY of the image with the tools of that filesystem."
fi

log "Mounting original image partition (read-only)"
log_debug "Executing command: mount -o ro $SRC_ROOT_DEV $MNT_SRC_ROOT"
mount -o ro "$SRC_ROOT_DEV" "$MNT_SRC_ROOT" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "$ROOT_MOUNT_ERROR"
log "Mounted $SRC_ROOT_DEV -> $MNT_SRC_ROOT"

# f2fs and nilfs2 are mounted without replaying anything: what is read is their last checkpoint
if [ "$SRC_ROOT_FSTYPE" = "f2fs" ] || [ "$SRC_ROOT_FSTYPE" = "nilfs2" ]; then
    log_warn "The $SRC_ROOT_FSTYPE root was mounted read-only without any recovery: the files are those of its last checkpoint"
fi

# The /boot of the original image is in its own partition or inside the ROOT
if [ -n "$SRC_BOOT_DEV" ]; then
    log "Mounting original image boot partition (read-only)"
    log_debug "Executing command: mount -o ro $SRC_BOOT_DEV $MNT_SRC_BOOT"
    mount -o ro "$SRC_BOOT_DEV" "$MNT_SRC_BOOT" >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: cannot mount the boot partition of the original image read-only."
    log "Mounted $SRC_BOOT_DEV -> $MNT_SRC_BOOT"
    SRC_BOOT_DIR="$MNT_SRC_BOOT"
else
    SRC_BOOT_DIR="$MNT_SRC_ROOT/boot"
fi

log_debug "Variable [SRC_BOOT_DIR] = '$SRC_BOOT_DIR'"

# An EFI System Partition is not a /boot: this repacker is for ARM images with an MBR only
assert_boot_not_esp

# The files the repacker has to rewrite: failing now costs seconds, failing later costs the whole copy
if [ ! -f "$SRC_BOOT_DIR/armbianEnv.txt" ]; then
    if [ "$SRC_PARTS" -eq 2 ] && [ -f "$MNT_SRC_ROOT/boot/armbianEnv.txt" ]; then
        dialog_throw_error "Error: armbianEnv.txt is not in the first partition of the original image, but in /boot of the second one.\n\nWith 2 partitions, the repacker expects the first one to be /boot." 12 70
    fi
    dialog_throw_error "Error: the original image has no /boot/armbianEnv.txt.\n\nIt does not look like an Armbian image for Amlogic devices."
fi

if [ ! -f "$MNT_SRC_ROOT/etc/fstab" ]; then
    dialog_throw_error "Error: the original image has no /etc/fstab."
fi

# What the original fstab declares goes to the log
log_original_fstab

# Options for the old filesystem (rootflags/rootfstype) cannot stay on an ext4 ROOTFS: warn now, strip later
warn_foreign_rootargs

# The symbolic links of /boot become files on the FAT partition: bad links are found before the copy
assert_boot_links

# What is left out of the copy of /boot depends on where the original /boot comes from
choose_boot_rsync_opts

dialog_show_wait "Measuring the boot files. Please wait..."

measure_boot

dialog_show_wait "Measuring the root filesystem. This may take a while..."

measure_root

log_header "BOOT PARTITION SIZE SELECTION"

# BOOT partition size menu. The sizes are MiB (binary), the same unit Armbian uses for BOOTSIZE
log "Displaying boot partition size selection dialog"

dialog_size 17 75 8

BOOT_SIZE=$(dialog --backtitle "$BACKTITLE" \
    --title "Boot Partition Size" \
    --ok-label "Accept" \
    --cancel-label "Cancel" \
    --menu "\nThe /boot of this image has $(fmt_bytes "$BOOT_USED_BYTES") of files.\n\nSelect the desired size for the BOOT partition:" \
    "${DIALOG_SIZE[@]}" \
    "512MiB" "512 MiB (Recommended for most users)" \
    "256MiB" "256 MiB (Armbian default, less room for kernels)" \
    3>&1 1>&2 2>&3)

EXIT_STATUS="$?"
log_debug "Variable [DIALOG_EXIT_STATUS] = '$EXIT_STATUS'"

if [ "$EXIT_STATUS" -ne 0 ]; then
    log_warn "User cancelled boot size selection"
    EXIT_NOTE="Nothing was modified."
    exit 0
fi

log_debug "Variable [SELECTED_BOOT_SIZE] = '$BOOT_SIZE'"
log "User selected boot size: $BOOT_SIZE"

BOOT_MIB="${BOOT_SIZE%MiB}"

# The BOOT partition must hold the /boot of the original image. A bigger partition is offered when
# the chosen one is too small; when not even the biggest one holds it, the files have to be reduced
if ! boot_fits "$BOOT_MIB"; then

    log_warn "The /boot ($BOOT_USED_BYTES bytes) does not fit in $BOOT_MIB MiB ($(boot_usable_bytes "$BOOT_MIB") usable bytes)"

    if [ "$BOOT_MIB" -lt "$BOOT_MAX_MIB" ] && boot_fits "$BOOT_MAX_MIB"; then

        if dialog_confirm "The /boot of this image has $(fmt_bytes "$BOOT_USED_BYTES") of files, but only $(fmt_bytes "$(boot_usable_bytes "$BOOT_MIB")") of a ${BOOT_MIB} MiB partition can be used.\n\nUse ${BOOT_MAX_MIB} MiB for the BOOT partition?" "Use ${BOOT_MAX_MIB} MiB" "Exit" 13 66; then

            BOOT_MIB="$BOOT_MAX_MIB"
            BOOT_SIZE="${BOOT_MAX_MIB}MiB"

            log "Boot size changed to $BOOT_SIZE"

        else

            EXIT_NOTE="Nothing was modified."
            exit 0

        fi

    else

        dialog_throw_error "The /boot of this image has $(fmt_bytes "$BOOT_USED_BYTES") of files, more than fits in a ${BOOT_MAX_MIB} MiB partition.\n\nRemove files from the /boot of the original image (old kernels and initrd images) and run the repacker again." 13 66

    fi

fi

log_header "PARTITION LABELS"

BOOT_LABEL="$DEFAULT_BOOT_LABEL"
ROOT_LABEL="$DEFAULT_ROOT_LABEL"

ask_labels

log_header "IMAGE LAYOUT AND SIZE"

IMAGE="$REPACKED_IMAGES_DIR/repacked_$IMAGE_NAME"
log_debug "Variable [OUTPUT_IMAGE_PATH] = '$IMAGE'"

# The first partition starts where it started in the original image (preserving room for any SoC
# bootloader stored before p1), but never before sector 2048 (1 MiB alignment)
if [ "$SRC_P1_START" -gt 2048 ]; then
    P1_START="$SRC_P1_START"
else
    P1_START=2048
fi

BOOT_SECTORS=$(( BOOT_MIB * 2048 ))
P2_START=$(( P1_START + BOOT_SECTORS ))

log_debug "Variable [P1_START] = '$P1_START'"
log_debug "Variable [BOOT_SECTORS] = '$BOOT_SECTORS'"
log_debug "Variable [P2_START] = '$P2_START'"

log_debug "Executing command: stat -c%s $ORIGINAL_IMAGE"
ORIGINAL_SIZE=$(stat -c%s "$ORIGINAL_IMAGE")
log_debug "Variable [ORIGINAL_SIZE_BYTES] = '$ORIGINAL_SIZE'"

# The output has the size of the original image when the root filesystem fits in it
OUTPUT_SIZE="$ORIGINAL_SIZE"
ROOT_CAPACITY=$(( OUTPUT_SIZE - P2_START * 512 ))
ROOT_USABLE=$(( ROOT_CAPACITY * ROOT_USABLE_PERCENT / 100 ))

log "ROOT: needed=$ROOT_NEED_BYTES bytes | usable with the size of the original image=$ROOT_USABLE bytes"

if [ "$ROOT_NEED_BYTES" -gt "$ROOT_USABLE" ]; then

    # Integer ceiling division: derive raw partition bytes from usable bytes, then round NEW_SIZE up
    # to the next whole MiB (1,048,576 bytes)
    ROOT_CAPACITY_NEEDED=$(( (ROOT_NEED_BYTES * 100 + ROOT_USABLE_PERCENT - 1) / ROOT_USABLE_PERCENT ))
    NEW_SIZE=$(( P2_START * 512 + ROOT_CAPACITY_NEEDED ))
    NEW_SIZE=$(( (NEW_SIZE + 1048575) / 1048576 * 1048576 ))

    log_warn "The root filesystem does not fit in an image of $OUTPUT_SIZE bytes: it needs $NEW_SIZE bytes"

    if [ "$NEW_SIZE" -gt "$MBR_MAX_BYTES" ]; then

        dialog_throw_error "The root filesystem needs an image of $(fmt_bytes "$NEW_SIZE"), more than the 2 TiB that an MBR partition table can address.\n\nReduce the size of the original image and run the repacker again." 13 66

    fi

    if dialog_confirm "The root filesystem does not fit in an image of the same size as the original.\n\nOriginal image:  $(fmt_bytes "$ORIGINAL_SIZE")\nNew image:       $(fmt_bytes "$NEW_SIZE")\n\nThe new size holds the files, the BOOT partition and at least $((ROOT_HEADROOM_BYTES / 1048576)) MiB of free space.\n\nIncrease the size of the image?" "Increase" "Exit" 16 70; then

        OUTPUT_SIZE="$NEW_SIZE"

        log "Output image size increased to $OUTPUT_SIZE bytes"

    else

        EXIT_NOTE="Nothing was modified."
        exit 0

    fi

fi

if [ "$OUTPUT_SIZE" -gt "$MBR_MAX_BYTES" ]; then

    dialog_throw_error "The new image would have $(fmt_bytes "$OUTPUT_SIZE"), more than the 2 TiB that an MBR partition table can address.\n\nReduce the size of the original image and run the repacker again." 13 66

fi

# A FAT filesystem (reported as "msdos" by stat -f -c %T) cannot hold a file of 4 GiB (2^32 bytes) or more
HOST_FS=$(stat -f -c %T "$REPACKED_IMAGES_DIR" 2>/dev/null)
log_debug "Variable [HOST_FS] = '${HOST_FS:-<empty>}'"

if [ "$HOST_FS" = "msdos" ] && [ "$OUTPUT_SIZE" -ge 4294967296 ]; then

    dialog_throw_error "The repacked images folder is on a FAT filesystem, which cannot hold a file of $(fmt_bytes "$OUTPUT_SIZE").\n\nUse a folder on another filesystem (ext4, exFAT, NTFS) and run the repacker again." 13 66

fi

# The name of the new image: an existing file can be replaced, or another name is used
resolve_output_image

# The space of the PC where the image is written: the file is sparse at first, and a disk that is too
# small would only fail in the middle of the copy. The old image, if it is replaced, frees its space
HOST_FREE=$(df -B1 --output=avail "$REPACKED_IMAGES_DIR" 2>>"$LOG_FILE" | tail -n 1 | tr -dc '0-9')
OLD_IMAGE_SIZE=0

if [ "$REPLACE_EXISTING" -eq 1 ] && [ -f "$IMAGE" ]; then
    OLD_IMAGE_SIZE=$(stat -c%s "$IMAGE")
fi

log_debug "Variable [HOST_FREE] = '${HOST_FREE:-<empty>}'"

if [[ "$HOST_FREE" =~ ^[0-9]+$ ]] && [ "$OUTPUT_SIZE" -gt $(( HOST_FREE + OLD_IMAGE_SIZE )) ]; then

    dialog_throw_error "There is not enough free space in:\n$REPACKED_IMAGES_DIR\n\nThe image needs $(fmt_bytes "$OUTPUT_SIZE") and only $(fmt_bytes "$HOST_FREE") are free." 13 66

fi

show_review

log_header "IMAGE CREATION AND PARTITIONING"

dialog_show_wait "Creating new image file. Please wait..."

log "Creating new image file with size: $OUTPUT_SIZE bytes"
# From here on an exit with an error removes the incomplete image (see on_exit)
IMAGE_IN_PROGRESS="$IMAGE"

# The file is created from scratch: an old image must not leave its content behind
log_debug "Executing command: rm -f -- $IMAGE"
rm -f -- "$IMAGE"
dialog_assert_exit_status "Error removing the old image file."

log_debug "Executing command: truncate -s $OUTPUT_SIZE $IMAGE"
truncate -s "$OUTPUT_SIZE" "$IMAGE"
dialog_assert_exit_status "Error creating the image file."
log "Image file created successfully"

dialog_show_wait "Creating partition table. Please wait..."

# MBR partition table, written with fdisk (sectors are exact):
#   o     - new DOS partition table
#   n p 1 - partition 1 (BOOT), from P1_START to the sector before P2_START
#   t c   - type W95 FAT32 (LBA)
#   a     - boot flag on partition 1
#   n p 2 - partition 2 (ROOTFS), from P2_START to the end of the image
#   w     - write and exit
log "Creating MBR partition table: BOOT from sector $P1_START ($BOOT_SECTORS sectors), ROOTFS from sector $P2_START"
log_debug "Executing command: fdisk $IMAGE"
fdisk "$IMAGE" >> "$LOG_FILE" 2>&1 <<FDISK_INPUT
o
n
p
1
$P1_START
$(( P2_START - 1 ))
t
c
a
n
p
2
$P2_START

w
FDISK_INPUT
dialog_assert_exit_status "Error in partitioning system."

# fdisk exits 0 even when it rejects a value and asks again (an out-of-range sector makes it consume
# the next lines of the input), so the table on the image is compared with the requested one
LAYOUT=$(LC_ALL=C fdisk -l -o Boot,Start,Sectors,Id "$IMAGE" 2>>"$LOG_FILE" \
    | awk '/^Boot/ {f=1; next} f && NF {if ($1 == "*") print "*", $2, $3, $4; else print "-", $1, $2, $3}')

LAYOUT_PARTS=$(grep -c . <<< "$LAYOUT")

read -r LAYOUT_P1_BOOT LAYOUT_P1_START LAYOUT_P1_SECTORS LAYOUT_P1_ID <<< "$(sed -n '1p' <<< "$LAYOUT")"
read -r _ LAYOUT_P2_START _ <<< "$(sed -n '2p' <<< "$LAYOUT")"

log_debug "Layout check: partitions=$LAYOUT_PARTS | p1: boot=$LAYOUT_P1_BOOT start=$LAYOUT_P1_START (expected $P1_START) sectors=$LAYOUT_P1_SECTORS (expected $BOOT_SECTORS) id=$LAYOUT_P1_ID | p2: start=$LAYOUT_P2_START (expected $P2_START)"

if [ "$LAYOUT_PARTS" -ne 2 ] || [ "$LAYOUT_P1_BOOT" != "*" ] || [ "$LAYOUT_P1_START" != "$P1_START" ] || [ "$LAYOUT_P1_SECTORS" != "$BOOT_SECTORS" ] || [ "$LAYOUT_P1_ID" != "c" ] || [ "$LAYOUT_P2_START" != "$P2_START" ]; then

    dialog_throw_error "Error: the partition table written on the image does not match the requested one.\n\nExpected: BOOT at sector $P1_START ($BOOT_SECTORS sectors) and ROOTFS at sector $P2_START." 13 66

fi

log "Partition table created successfully. New layout:"
fdisk -l "$IMAGE" >> "$LOG_FILE" 2>&1

log_header "BOOT AREA COPY"

# The area between the partition table and the first partition of the original image can hold a
# bootloader. It is copied with dd, skipping bytes 440-511 of the first sector (the disk signature and
# the partition table, which belong to the new image)
if [ "$SRC_P1_START" -le 1 ]; then

    log "There is nothing between the partition table and the first partition: nothing to copy"

else

    dialog_show_wait "Copying the boot area of the original image. Please wait..."

    log "Copying the boot code (bytes 0-439)"
    log_debug "Executing command: dd if=$ORIGINAL_IMAGE of=$IMAGE bs=440 count=1 conv=notrunc"
    dd if="$ORIGINAL_IMAGE" of="$IMAGE" bs=440 count=1 conv=notrunc status=none >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: cannot copy the boot code."

    log "Copying sectors 1 to $(( SRC_P1_START - 1 ))"
    log_debug "Executing command: dd if=$ORIGINAL_IMAGE of=$IMAGE bs=512 skip=1 seek=1 count=$(( SRC_P1_START - 1 )) conv=notrunc"
    dd if="$ORIGINAL_IMAGE" of="$IMAGE" bs=512 skip=1 seek=1 count=$(( SRC_P1_START - 1 )) conv=notrunc status=none >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: cannot copy the boot area."

    log_debug "Executing command: cmp -n 440 $ORIGINAL_IMAGE $IMAGE"
    cmp -n 440 "$ORIGINAL_IMAGE" "$IMAGE" >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: the boot code of the new image differs from the original."

    log_debug "Executing command: cmp -i 512 -n $(( (SRC_P1_START - 1) * 512 )) $ORIGINAL_IMAGE $IMAGE"
    cmp -i 512 -n $(( (SRC_P1_START - 1) * 512 )) "$ORIGINAL_IMAGE" "$IMAGE" >> "$LOG_FILE" 2>&1
    dialog_assert_exit_status "Error: the boot area of the new image differs from the original."

    log "Boot area copied and verified ($(( 440 + (SRC_P1_START - 1) * 512 )) bytes)"

fi

log_header "LOOP DEVICE SETUP"

dialog_show_wait "Setting up the loop device. Please wait..."

log "Setting up loop device for repacked image"
log_debug "Executing command: losetup -fP --show $IMAGE"
LOOP_TGT=$(losetup -fP --show "$IMAGE" 2>>"$LOG_FILE")
dialog_assert_exit_status "Error: cannot setup loop device."
log "Loop device attached: $LOOP_TGT"

# Wait for udev to create the partition nodes
udevadm settle --timeout=30 >> "$LOG_FILE" 2>&1

for PART in "${LOOP_TGT}p1" "${LOOP_TGT}p2"; do

    if [ ! -b "$PART" ]; then
        dialog_throw_error "Error: partition device $PART was not created."
    fi

done

log_header "FILESYSTEM FORMATTING"

dialog_show_wait "Formatting partitions. Please wait..."

log "Formatting boot partition as FAT32"
log_debug "Executing command: mkfs.vfat -F 32 -n $BOOT_LABEL ${LOOP_TGT}p1"
mkfs.vfat -F 32 -n "$BOOT_LABEL" "${LOOP_TGT}p1" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot format boot partition."
log "Boot partition formatted successfully (FAT32, label: $BOOT_LABEL)"

# The ext4 features, the block size and the inode size are the ones of the original image (or the
# conservative profile when it is not ext4): "none" clears the defaults of this PC, and only those
# features are added back
log "Formatting rootfs partition as EXT4 (features $EXT4_TRAITS_ORIGIN)"
log_debug "Executing command: mkfs.ext4 -O none,$EXT4_FEATURES -b $EXT4_BLOCK_SIZE -I $EXT4_INODE_SIZE -L $ROOT_LABEL ${LOOP_TGT}p2"
mkfs.ext4 -O "none,$EXT4_FEATURES" -b "$EXT4_BLOCK_SIZE" -I "$EXT4_INODE_SIZE" -L "$ROOT_LABEL" "${LOOP_TGT}p2" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot format rootfs partition."
log "Rootfs partition formatted successfully (EXT4, label: $ROOT_LABEL)"

log_header "MOUNT OPERATIONS"

dialog_show_wait "Mounting partitions. Please wait..."

log "Mounting repacked boot partition"
log_debug "Executing command: mount ${LOOP_TGT}p1 $MNT_TGT_BOOT"
mount "${LOOP_TGT}p1" "$MNT_TGT_BOOT" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot mount boot partition."
log "Mounted ${LOOP_TGT}p1 -> $MNT_TGT_BOOT"

log "Mounting repacked rootfs partition"
log_debug "Executing command: mount ${LOOP_TGT}p2 $MNT_TGT_ROOT"
mount "${LOOP_TGT}p2" "$MNT_TGT_ROOT" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot mount rootfs partition."
log "Mounted ${LOOP_TGT}p2 -> $MNT_TGT_ROOT"

log_header "FILE COPY OPERATIONS"

df -h "$MNT_SRC_ROOT" "$SRC_BOOT_DIR" "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" >> "$LOG_FILE" 2>&1

dialog_show_wait "Copying boot files. This may take a few minutes..."

log "Copying boot files to the repacked boot partition"
log_debug "Executing command: rsync ${RSYNC_BOOT_OPTS[*]} --stats $SRC_BOOT_DIR/ $MNT_TGT_BOOT/"
rsync "${RSYNC_BOOT_OPTS[@]}" --stats "$SRC_BOOT_DIR/" "$MNT_TGT_BOOT/" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot copy boot files."
log "Boot files copied successfully"

dialog_show_wait "Copying root filesystem. This may take several minutes..."

log "Copying root filesystem to the repacked rootfs partition"
log_debug "Executing command: rsync ${RSYNC_ROOT_OPTS[*]} --stats $MNT_SRC_ROOT/ $MNT_TGT_ROOT/"
rsync "${RSYNC_ROOT_OPTS[@]}" --stats "$MNT_SRC_ROOT/" "$MNT_TGT_ROOT/" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot copy rootfs files."
log "Rootfs files copied successfully"

df -h "$MNT_SRC_ROOT" "$SRC_BOOT_DIR" "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" >> "$LOG_FILE" 2>&1

log_header "UUID RETRIEVAL AND CONFIGURATION"

dialog_show_wait "Configuring boot settings. Please wait..."

log "Retrieving UUIDs for new partitions"
log_debug "Executing command: blkid -p -s UUID -o value ${LOOP_TGT}p1"
NEW_UUID_BOOT=$(blkid -p -s UUID -o value "${LOOP_TGT}p1")
log_debug "Variable [NEW_UUID_BOOT] = '${NEW_UUID_BOOT:-<empty>}'"

log_debug "Executing command: blkid -p -s UUID -o value ${LOOP_TGT}p2"
NEW_UUID_ROOT=$(blkid -p -s UUID -o value "${LOOP_TGT}p2")
log_debug "Variable [NEW_UUID_ROOT] = '${NEW_UUID_ROOT:-<empty>}'"

if [ -z "$NEW_UUID_BOOT" ] || [ -z "$NEW_UUID_ROOT" ]; then
    log_error "Could not read the partition UUIDs (BOOT='${NEW_UUID_BOOT:-<empty>}', ROOT='${NEW_UUID_ROOT:-<empty>}')"
    dialog_throw_error "Error: cannot read the UUIDs of the new partitions.\n\nThe image would not boot, so it will be removed."
fi

log "BOOT UUID retrieved successfully: $NEW_UUID_BOOT"
log "ROOT UUID retrieved successfully: $NEW_UUID_ROOT"

# armbianEnv.txt: every rootdev and rootfstype line (commented ones included) is removed and the
# new ones are appended at the end. The pattern is anchored, so this step does not touch extraargs
ROOT_ENTRY_REGEX='^[[:space:]]*#*[[:space:]]*(rootdev|rootfstype)'
ARMBIAN_ENV_FILE="$MNT_TGT_BOOT/armbianEnv.txt"
log_debug "Variable [ARMBIAN_ENV_FILE] = '$ARMBIAN_ENV_FILE'"

if [ ! -f "$ARMBIAN_ENV_FILE" ]; then
    log_error "armbianEnv.txt not found at $ARMBIAN_ENV_FILE"
    dialog_throw_error "Error: armbianEnv.txt not found in the boot partition.\n\nThe image would not boot, so it will be removed."
fi

log "armbianEnv.txt content before the change:"
cat "$ARMBIAN_ENV_FILE" >> "$LOG_FILE"

log_debug "Executing command: sed -i -E '/$ROOT_ENTRY_REGEX/d' $ARMBIAN_ENV_FILE"
sed -i -E "/$ROOT_ENTRY_REGEX/d" "$ARMBIAN_ENV_FILE"
dialog_assert_exit_status "Error: cannot update armbianEnv.txt."

# Make sure the last line ends with a newline before appending
if [ -s "$ARMBIAN_ENV_FILE" ] && [ -n "$(tail -c 1 "$ARMBIAN_ENV_FILE")" ]; then
    echo >> "$ARMBIAN_ENV_FILE"
fi

cat << EOF >> "$ARMBIAN_ENV_FILE"
rootdev=UUID=$NEW_UUID_ROOT
rootfstype=ext4
EOF
dialog_assert_exit_status "Error: cannot write rootdev to armbianEnv.txt."

# Kernel options of the old root filesystem: only when the ROOT is converted to ext4
if [ "$SRC_ROOT_FSTYPE" != "ext4" ]; then
    log "Removing rootflags and rootfstype of the old filesystem from armbianEnv.txt"
    remove_foreign_rootargs "$ARMBIAN_ENV_FILE"
    dialog_assert_exit_status "Error: cannot remove the old root options from armbianEnv.txt."
fi

log "armbianEnv.txt content after the change:"
cat "$ARMBIAN_ENV_FILE" >> "$LOG_FILE"

log_header "FSTAB CONFIGURATION"

FSTAB_FILE="${MNT_TGT_ROOT:?}/etc/fstab"
log_debug "Variable [FSTAB_FILE] = '$FSTAB_FILE'"

if [ ! -f "$FSTAB_FILE" ]; then
    log_error "fstab not found at $FSTAB_FILE"
    dialog_throw_error "Error: /etc/fstab not found in the root filesystem.\n\nThe image would not mount its partitions, so it will be removed."
fi

log "fstab content before the change:"
cat "$FSTAB_FILE" >> "$LOG_FILE"

# Same options as the installer: commit=120 is the journal commit interval that Armbian uses, and
# umask=0077 leaves the files of the FAT32 /boot accessible to root only
cat << EOF > "$FSTAB_FILE"
# <file system> <mount point> <type> <options> <dump> <pass>
tmpfs /tmp tmpfs defaults,nosuid 0 0
UUID=$NEW_UUID_ROOT / ext4 defaults,noatime,commit=120,errors=remount-ro 0 1
UUID=$NEW_UUID_BOOT /boot vfat defaults,noatime,umask=0077 0 2
EOF
dialog_assert_exit_status "Error: cannot write /etc/fstab."

log "fstab content after the change:"
cat "$FSTAB_FILE" >> "$LOG_FILE"

log_header "FINAL CLEANUP AND COMPLETION"

dialog_show_wait "Flushing data and unmounting. Please wait..."

unmount_checked

dialog_show_wait "Checking the filesystems of the new image. Please wait..."

verify_new_filesystems

cleanup_mounts

# The image is complete: from here on an exit does not remove it
IMAGE_IN_PROGRESS=""

# Computed after cleanup_mounts detaches LOOP_TGT (all buffers flushed, image bytes are final; chown
# below only updates host inode metadata) and after IMAGE_IN_PROGRESS is cleared (an interrupt while
# hashing a large image never deletes the already verified output)
dialog_show_wait "Calculating the SHA-256 of the new image. Please wait..."

IMAGE_SHA256=$(sha256sum "$IMAGE" 2>>"$LOG_FILE" | awk '{ print $1 }')

# The repacker runs as root: the image and the log go back to the user who ran sudo
if [[ "${SUDO_UID:-}" =~ ^[0-9]+$ ]] && [[ "${SUDO_GID:-}" =~ ^[0-9]+$ ]] && [ "$SUDO_UID" -ne 0 ]; then

    chown "$SUDO_UID:$SUDO_GID" "$IMAGE" "$LOG_FILE" 2>>"$LOG_FILE" || log_warn "Could not change the owner of the image and of the log."

fi

log "Image repacking completed successfully!"
log_debug "Variable [OUTPUT_IMAGE] = '$IMAGE'"
log "You can find your repacked image at: $IMAGE"

{
    echo ""
    echo "================================================================================"
    echo "  REPACKING SUMMARY"
    echo "================================================================================"
    echo "Original Image: $ORIGINAL_IMAGE"
    echo "Original Layout: $SRC_PARTS partition(s), boot: $SRC_BOOT_FSTYPE, rootfs: $SRC_ROOT_FSTYPE"
    echo "Repacked Image: $IMAGE"
    echo "Image SHA-256: ${IMAGE_SHA256:-N/A}"
    echo "Boot Partition Size: $BOOT_SIZE"
    echo "Boot Partition Label: $BOOT_LABEL"
    echo "Root Partition Label: $ROOT_LABEL"
    echo "Boot Partition UUID: ${NEW_UUID_BOOT:-N/A}"
    echo "Root Partition UUID: ${NEW_UUID_ROOT:-N/A}"
    echo "Session End: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "================================================================================"
    echo ""
} >>"$LOG_FILE"

log "All operations completed successfully!"
log "Detailed log saved to: $LOG_FILE"

dialog_size 14 70

dialog --backtitle "$BACKTITLE" \
    --title "Success" \
    --ok-label "OK" \
    --msgbox "\nImage repacked successfully!\n\nOutput file:\n$IMAGE\n\nBoot UUID: ${NEW_UUID_BOOT:-N/A}\nRoot UUID: ${NEW_UUID_ROOT:-N/A}" \
    "${DIALOG_SIZE[@]}"

# Printed by on_exit after the screen is cleared, where it can be copied
EXIT_NOTE="Image: $IMAGE"$'\n'"SHA-256: ${IMAGE_SHA256:-N/A}"

exit 0
