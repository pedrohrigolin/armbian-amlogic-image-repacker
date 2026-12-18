#!/bin/bash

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
# and the repacker would only notice it in the middle of the work. Not checked: coreutils, grep,
# sed, findutils and the other packages that are always installed on Debian and Ubuntu.
# Packages (Debian/Ubuntu): pv, ncurses-bin, dialog, dosfstools, e2fsprogs, util-linux, fdisk,
# parted, rsync and udev.
# ------------------------------------------------------------------------------
REQUIRED_COMMANDS=(awk blkid clear dialog fdisk flock losetup mkfs.ext4 mkfs.vfat mount parted partprobe pv rsync tput udevadm umount)

MISSING_COMMANDS=()

for cmd in "${REQUIRED_COMMANDS[@]}"; do

    command -v "$cmd" &>/dev/null || MISSING_COMMANDS+=("$cmd")

done

if [ ${#MISSING_COMMANDS[@]} -ne 0 ]; then

    echo "CRITICAL ERROR: command(s) not found: ${MISSING_COMMANDS[*]}"
    echo "Install them with: apt install pv ncurses-bin dialog dosfstools e2fsprogs util-linux fdisk parted rsync udev"
    echo "If the packages are installed, the PATH of this shell may lack /sbin and /usr/sbin."
    echo "Run the repacker with sudo (or start the shell with 'su -') and try again."
    exit 1

fi

# ------------------------------------------------------------------------------
# SINGLE INSTANCE LOCK
# Prevents two repackers from running at the same time (they would write the same output image).
# Uses file descriptor 200 with flock for atomic locking.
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
# Unique session ID based on PID to allow safe concurrent debugging.
# Work directory contains all mount points for this session.
# ------------------------------------------------------------------------------
SESSION_ID="armbian-amlogic-image-repacker-$$"
WORK_DIR="/mnt/$SESSION_ID"

# Mount points: the ROOT partition of the original image (its /boot is inside it) and the BOOT and
# ROOT partitions of the repacked image
MNT_SRC_ROOT="${WORK_DIR}/src_root"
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
# BOOT is FAT32: no symlinks (-L copies their targets), no owners and no permissions.
# ROOT keeps everything; /boot lives on its own partition and lost+found is created by mkfs.
# ------------------------------------------------------------------------------
RSYNC_BOOT_OPTS=(-rtL --no-owner --no-group --no-perms)
RSYNC_ROOT_OPTS=(-aAXH --numeric-ids --exclude='/boot/*' --exclude='/lost+found')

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
# Arguments: $1 - message text.
log() {
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $1" >> "$LOG_FILE"
}

# Writes a debug message with a timestamp to LOG_FILE.
# Arguments: $1 - message text.
log_debug() {
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [DEBUG] $1" >> "$LOG_FILE"
}

# Writes an error message with a timestamp to LOG_FILE.
# Arguments: $1 - message text.
log_error() {
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1" >> "$LOG_FILE"
}

# Writes a warning message with a timestamp to LOG_FILE.
# Arguments: $1 - message text.
log_warn() {
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $1" >> "$LOG_FILE"
}

# Logs a variable name, value and whether it is set or empty.
# Arguments: $1 - name of a variable available in the current shell.
log_var() {
    local var_name="$1"
    local var_value="${!var_name}"
    local var_status="SET"
    [ -z "$var_value" ] && var_status="EMPTY"
    echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] [DEBUG] VAR: $var_name = '$var_value' [$var_status]" >> "$LOG_FILE"
}

# Writes a visual separator and title for a major phase to LOG_FILE.
# Arguments: $1 - section title.
log_header() {
    echo -e "\n================================================================================" >> "$LOG_FILE"
    echo -e "   $1" >> "$LOG_FILE"
    echo -e "================================================================================\n" >> "$LOG_FILE"
}

# Creates LOG_DIR and removes the oldest logs, so that the log of this session makes LOG_KEEP.
# Only regular files with the name pattern of the repacker are touched.
# Returns 1 when LOG_DIR cannot be created.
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

# Formats seconds as "HH:MM:SS".
# Arguments: $1 - seconds.
format_hms() {

    printf '%02d:%02d:%02d' $(( $1 / 3600 )) $(( $1 % 3600 / 60 )) $(( $1 % 60 ))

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
# (a serial console often reports 0 0). When nothing works, the fallback size is set, the failure is
# logged (only once per run, the size is measured again at every call) and 1 is returned.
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
# Arguments: $1 - height; $2 - width; $3 - height of the list (optional).
# Sets DIALOG_SIZE (array): height, width and, when a third value was given, the height of the list.
# Use it as "${DIALOG_SIZE[@]}" right after the call.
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

# ------------------------------------------------------------------------------
# CLEANUP FUNCTION
# Unmounts all partitions, detaches the loop devices and removes the work directory.
# Called on exit (trap). Uses lazy unmount (-l) as fallback for stubborn mounts. The work directory
# is removed with --one-file-system: a mount that is still there is never entered, so the content
# of an image can never be deleted by this step. The loop devices are cleared after they are
# detached, so a second call finds nothing to do.
# ------------------------------------------------------------------------------
cleanup_mounts() {

    if [ -z "$WORK_DIR" ]; then return; fi

    umount "$MNT_TGT_ROOT" "$MNT_TGT_BOOT" "$MNT_SRC_ROOT" 2>/dev/null

    umount -l "$MNT_TGT_ROOT" "$MNT_TGT_BOOT" "$MNT_SRC_ROOT" 2>/dev/null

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

# Cleans up mounts and loop devices, removes the incomplete image, restores the terminal and exits
# with the status that triggered the EXIT, INT, TERM or HUP trap.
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

    clear
    echo "Repacker finished or interrupted."

    [ -n "$EXIT_NOTE" ] && echo "$EXIT_NOTE"

    echo "Log of this session: $LOG_FILE"

    exit "$rc"

}

trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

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

# Shows an error dialog and ends the repacker with status 1 (on_exit does the cleanup).
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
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

# Shows a message while a step runs; it does not wait for a key.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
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

# Shows a warning dialog and waits for OK.
# Arguments: $1 - message text; $2 - height (optional); $3 - width (optional).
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

# ==============================================================================
# 6. IMAGE VALIDATION
# ==============================================================================

# Ends the repacker with an error when the first partition of an image is not the expected
# filesystem. The image is attached read-only, so it is never changed. The loop device is always
# detached before the answer is checked.
# Arguments: $1 - image path; $2 - expected filesystem type (e.g. ext4).
assert_img_fs() {

    local img_path="$1"
    local expected_fstype="$2"
    local loop_dev
    local img_fstype

    log "Validating the filesystem of the image: $img_path (expected: $expected_fstype)"

    loop_dev=$(losetup -r -fP --show "$img_path" 2>>"$LOG_FILE")

    if [ -z "$loop_dev" ]; then
        dialog_throw_error "Could not attach the image '$img_path' to a loop device."
    fi

    log_debug "Loop device: $loop_dev"

    partprobe "$loop_dev" >> "$LOG_FILE" 2>&1
    udevadm settle --timeout=30 >> "$LOG_FILE" 2>&1

    img_fstype=$(blkid -o value -s TYPE "${loop_dev}p1" 2>>"$LOG_FILE")

    losetup -d "$loop_dev" 2>>"$LOG_FILE" || log_warn "Could not detach the loop device $loop_dev."

    log_debug "Detected filesystem on the first partition: ${img_fstype:-none}"

    if [ "$img_fstype" != "$expected_fstype" ]; then
        dialog_throw_error "Expected the filesystem '$expected_fstype' on the first partition of the image, but found '${img_fstype:-none}'."
    fi

    log "Filesystem validation passed: $img_fstype"

}

# ==============================================================================
# MAIN FLOW
# From here on the script runs: only the functions above are used.
# ==============================================================================

log_rotate || { echo "CRITICAL ERROR: could not create the log directory $LOG_DIR."; exit 1; }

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
log_debug "Total Memory: $(free -h | awk '/^Mem:/ {print $2}')"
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

log_header "IMAGE DISCOVERY"

# 2. Collect .img files into an array
# We use a glob and a loop to build the (Tag Description) pairs
OPTIONS=()

log "Scanning for .img files in $ORIGINAL_IMAGES_DIR"
log_debug "Executing command: find $ORIGINAL_IMAGES_DIR -maxdepth 1 -name '*.img' -print0"

while IFS= read -r -d $'\0' file; do

    FILENAME=$(basename "$file")
    log_debug "Found image file: $FILENAME"

    # Tag: filename | Description: size or path
    OPTIONS+=("$FILENAME" "Image file")

done < <(find "$ORIGINAL_IMAGES_DIR" -maxdepth 1 -name "*.img" -print0)

log_debug "Variable [IMAGES_FOUND] = '${#OPTIONS[@]}'"
if [ ${#OPTIONS[@]} -gt 0 ]; then
    log_debug "AVAILABLE_IMAGES: ${OPTIONS[*]}"
fi

# 3. Check if any images were found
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
    echo "Selection cancelled."
    exit 0
fi

log_debug "Variable [SELECTED_IMAGE] = '$IMAGE_NAME'"
log "User selected: $IMAGE_NAME"

ORIGINAL_IMAGE="$ORIGINAL_IMAGES_DIR/$IMAGE_NAME"
log_debug "Variable [ORIGINAL_IMAGE_PATH] = '$ORIGINAL_IMAGE'"

log_header "IMAGE VALIDATION"

dialog_show_wait "Validating image file. Please wait..."

assert_img_fs "$ORIGINAL_IMAGE" "ext4"

log_header "BOOT PARTITION SIZE SELECTION"

# BOOT partition size menu. The sizes are MiB (binary), the same unit Armbian uses for BOOTSIZE
log "Displaying boot partition size selection dialog"

dialog_size 15 75 8

BOOT_SIZE=$(dialog --backtitle "$BACKTITLE" \
    --title "Boot Partition Size" \
    --ok-label "Accept" \
    --cancel-label "Cancel" \
    --menu "\nSelect the desired size for the BOOT partition:" \
    "${DIALOG_SIZE[@]}" \
    "512MiB" "512 MiB (Recommended for most users)" \
    "256MiB" "256 MiB (Armbian default, less room for kernels and initrd)" \
    3>&1 1>&2 2>&3)

EXIT_STATUS="$?"
log_debug "Variable [DIALOG_EXIT_STATUS] = '$EXIT_STATUS'"

if [ "$EXIT_STATUS" -ne 0 ]; then
    log_warn "User cancelled boot size selection"
    echo "Selection cancelled."
    exit 0
fi

log_debug "Variable [SELECTED_BOOT_SIZE] = '$BOOT_SIZE'"
log "User selected boot size: $BOOT_SIZE"

log_header "IMAGE CREATION AND PARTITIONING"

dialog_show_wait "Creating new image file. Please wait..."

IMAGE="$REPACKED_IMAGES_DIR/repacked_$IMAGE_NAME"
log_debug "Variable [OUTPUT_IMAGE_PATH] = '$IMAGE'"

log_debug "Executing command: stat -c%s $ORIGINAL_IMAGE"
ORIGINAL_SIZE=$(stat -c%s "$ORIGINAL_IMAGE")
log_debug "Variable [ORIGINAL_SIZE_BYTES] = '$ORIGINAL_SIZE'"

log "Creating new image file with size: $ORIGINAL_SIZE bytes"
# From here on an exit with an error removes the incomplete image (see on_exit)
IMAGE_IN_PROGRESS="$IMAGE"

log_debug "Executing command: truncate -s $ORIGINAL_SIZE $IMAGE"
truncate -s "$ORIGINAL_SIZE" "$IMAGE"
dialog_assert_exit_status "Error creating the image file."
log "Image file created successfully"

dialog_show_wait "Creating partition table. Please wait..."

# Cria o particionamento MBR
log "Creating MBR partition table"
log_debug "Executing command: parted -s $IMAGE mklabel msdos"
parted -s "$IMAGE" mklabel msdos
dialog_assert_exit_status "Error in partitioning system."
log "MBR partition table created"

# Partição 1: Boot FAT32 (256MB)
log "Creating partition 1 (BOOT) with size: $BOOT_SIZE"
log_debug "Executing command: parted -s $IMAGE mkpart primary fat32 1MiB $BOOT_SIZE"
parted -s "$IMAGE" mkpart primary fat32 1MiB "$BOOT_SIZE"
dialog_assert_exit_status "Error: cannot format system."
log "Boot partition created (1MiB - $BOOT_SIZE)"

log "Setting boot flag on partition 1"
log_debug "Executing command: parted -s $IMAGE set 1 boot on"
parted -s "$IMAGE" set 1 boot on
dialog_assert_exit_status "Error: cannot set boot flag."
log "Boot flag set on partition 1"

log "Setting LBA flag on partition 1"
log_debug "Executing command: parted -s $IMAGE set 1 lba on"
parted -s "$IMAGE" set 1 lba on
dialog_assert_exit_status "Error: cannot set LBA flag."
log "LBA flag set on partition 1"

log "Creating partition 2 (ROOTFS) from $BOOT_SIZE to 100%"
log_debug "Executing command: parted -s $IMAGE mkpart primary ext4 $BOOT_SIZE 100%"
parted -s "$IMAGE" mkpart primary ext4 "$BOOT_SIZE" 100%
dialog_assert_exit_status "Error: cannot create ext4 partition"
log "Root partition created ($BOOT_SIZE - 100%)"

log_header "LOOP DEVICE SETUP"

dialog_show_wait "Setting up loop devices. Please wait..."

log "Setting up loop device for repacked image"
log_debug "Executing command: losetup -fP --show $IMAGE"
LOOP_TGT=$(losetup -fP --show "$IMAGE" 2>>"$LOG_FILE")
dialog_assert_exit_status "Error: cannot setup loop device."
log "Loop device attached: $LOOP_TGT"

# The original image is attached read-only: it must never be modified
log "Setting up read-only loop device for original image"
log_debug "Executing command: losetup -r -fP --show $ORIGINAL_IMAGE"
LOOP_SRC=$(losetup -r -fP --show "$ORIGINAL_IMAGE" 2>>"$LOG_FILE")
dialog_assert_exit_status "Error: cannot setup loop device for original image."
log "Loop device attached: $LOOP_SRC"

# Wait for udev to create the partition nodes
udevadm settle --timeout=30 >> "$LOG_FILE" 2>&1

for PART in "${LOOP_TGT}p1" "${LOOP_TGT}p2" "${LOOP_SRC}p1"; do

    if [ ! -b "$PART" ]; then
        dialog_throw_error "Error: partition device $PART was not created."
    fi

done

log_header "FILESYSTEM FORMATTING"

dialog_show_wait "Formatting partitions. Please wait..."

log "Formatting boot partition as FAT32"
log_debug "Executing command: mkfs.vfat -n BOOT ${LOOP_TGT}p1"
mkfs.vfat -n BOOT "${LOOP_TGT}p1" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot format boot partition."
log "Boot partition formatted successfully (FAT32, label: BOOT)"

log "Formatting rootfs partition as EXT4"
log_debug "Executing command: mkfs.ext4 -L ROOTFS ${LOOP_TGT}p2"
mkfs.ext4 -L ROOTFS "${LOOP_TGT}p2" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot format rootfs partition."
log "Rootfs partition formatted successfully (EXT4, label: ROOTFS)"

log_header "MOUNT OPERATIONS"

dialog_show_wait "Mounting partitions. Please wait..."

log "Creating mount point directories"
log_debug "Executing command: mkdir -p $MNT_TGT_BOOT $MNT_TGT_ROOT $MNT_SRC_ROOT"
mkdir -p "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" "$MNT_SRC_ROOT"
dialog_assert_exit_status "Error: cannot create working directories."
log "Mount directories created"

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

log "Mounting original image partition (read-only)"
log_debug "Executing command: mount -o ro ${LOOP_SRC}p1 $MNT_SRC_ROOT"
mount -o ro "${LOOP_SRC}p1" "$MNT_SRC_ROOT" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot mount original image partition."
log "Mounted ${LOOP_SRC}p1 -> $MNT_SRC_ROOT"

log_header "FILE COPY OPERATIONS"

df -h "$MNT_SRC_ROOT" "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" >> "$LOG_FILE" 2>&1

dialog_show_wait "Copying boot files. This may take a few minutes..."

log "Copying boot files to the repacked boot partition"
log_debug "Executing command: rsync ${RSYNC_BOOT_OPTS[*]} --stats $MNT_SRC_ROOT/boot/ $MNT_TGT_BOOT/"
rsync "${RSYNC_BOOT_OPTS[@]}" --stats "$MNT_SRC_ROOT/boot/" "$MNT_TGT_BOOT/" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot copy boot files."
log "Boot files copied successfully"

dialog_show_wait "Copying root filesystem. This may take several minutes..."

log "Copying root filesystem to the repacked rootfs partition"
log_debug "Executing command: rsync ${RSYNC_ROOT_OPTS[*]} --stats $MNT_SRC_ROOT/ $MNT_TGT_ROOT/"
rsync "${RSYNC_ROOT_OPTS[@]}" --stats "$MNT_SRC_ROOT/" "$MNT_TGT_ROOT/" >> "$LOG_FILE" 2>&1
dialog_assert_exit_status "Error: cannot copy rootfs files."
log "Rootfs files copied successfully"

df -h "$MNT_SRC_ROOT" "$MNT_TGT_BOOT" "$MNT_TGT_ROOT" >> "$LOG_FILE" 2>&1

dialog_show_wait "Configuring boot settings. Please wait..."

log "Retrieving UUIDs for new partitions"
log_debug "Executing command: blkid -s UUID -o value ${LOOP_TGT}p1"
NEW_UUID_BOOT=$(blkid -s UUID -o value "${LOOP_TGT}p1")
log_debug "Variable [NEW_UUID_BOOT] = '${NEW_UUID_BOOT:-<empty>}'"

log_debug "Executing command: blkid -s UUID -o value ${LOOP_TGT}p2"
NEW_UUID_ROOT=$(blkid -s UUID -o value "${LOOP_TGT}p2")
log_debug "Variable [NEW_UUID_ROOT] = '${NEW_UUID_ROOT:-<empty>}'"

if [ -z "$NEW_UUID_BOOT" ]; then

    log_warn "BOOT partition UUID is empty or could not be retrieved"
    dialog_show_warning "Could not retrieve BOOT partition UUID.\n\nThe fstab file will not include the BOOT UUID, which may cause boot issues on some devices.\n\nPlease verify the image manually after repacking."

else
    log "BOOT UUID retrieved successfully: $NEW_UUID_BOOT"
fi

if [ -z "$NEW_UUID_ROOT" ]; then

    log_error "ROOT partition UUID is empty or could not be retrieved (CRITICAL)"
    dialog_show_warning "CRITICAL: Could not retrieve ROOT partition UUID!\n\narmbianEnv.txt and fstab cannot be updated.\n\nTHIS WILL CAUSE BOOT FAILURE!\n\nPlease check the UUID manually and fix the configuration files."

else

    log "ROOT UUID retrieved successfully: $NEW_UUID_ROOT"

    ARMBIAN_ENV_FILE="$MNT_TGT_BOOT/armbianEnv.txt"
    log_debug "Variable [ARMBIAN_ENV_FILE] = '$ARMBIAN_ENV_FILE'"

    if [ -f "$ARMBIAN_ENV_FILE" ]; then
        log "armbianEnv.txt found, updating with ROOT UUID"
        log "FS Operation: BACKUP on '$ARMBIAN_ENV_FILE' - Creating backup"

        cp "$ARMBIAN_ENV_FILE" "$MNT_TGT_BOOT/armbianEnv.txt.bak"
        log "Backup created: armbianEnv.txt.bak"

        log_debug "Executing command: sed -i '/^[[:space:]]*#*[[:space:]]*rootdev/d' $ARMBIAN_ENV_FILE"
        sed -i '/^[[:space:]]*#*[[:space:]]*rootdev/d' "$ARMBIAN_ENV_FILE"
        log_debug "Removed old rootdev entries from armbianEnv.txt"

        log_debug "Executing command: echo 'rootdev=UUID=$NEW_UUID_ROOT' >> $ARMBIAN_ENV_FILE"
        echo "rootdev=UUID=$NEW_UUID_ROOT" >>"$ARMBIAN_ENV_FILE"
        log "Updated armbianEnv.txt with new ROOT UUID"

    else
        log_error "armbianEnv.txt not found at expected location"
        dialog_show_warning "armbianEnv.txt not found in boot partition!\n\nThe system will not boot without this file.\n\nPlease create the file manually with:\nrootdev=UUID=$NEW_UUID_ROOT"

    fi

fi

log_header "FSTAB CONFIGURATION"

if [ -n "$NEW_UUID_BOOT" ] && [ -n "$NEW_UUID_ROOT" ]; then

    log "Both UUIDs available, updating fstab"

    FSTAB_FILE="${MNT_TGT_ROOT:?}/etc/fstab"
    log_debug "Variable [FSTAB_FILE] = '$FSTAB_FILE'"

    if [ -f "$FSTAB_FILE" ]; then

        log "fstab file found, creating new configuration"
        log "FS Operation: BACKUP on '$FSTAB_FILE' - Creating backup"

        cp "$FSTAB_FILE" "$FSTAB_FILE".bak
        log "Backup created: fstab.bak"

        log "Writing new fstab with updated UUIDs"
        echo "# <file system> <mount point> <type> <options> <dump> <pass>" >"$FSTAB_FILE"
        {
            echo "tmpfs /tmp tmpfs defaults,nosuid 0 0"
            echo "UUID=$NEW_UUID_ROOT / ext4 defaults,noatime,commit=600,errors=remount-ro 0 1"
            echo "UUID=$NEW_UUID_BOOT /boot vfat defaults,noatime,umask=0077 0 2"
        } >>"$FSTAB_FILE"
        log "fstab updated successfully with:"
        log_debug "  - ROOT UUID: $NEW_UUID_ROOT"
        log_debug "  - BOOT UUID: $NEW_UUID_BOOT"

    else
        log_error "fstab file not found at $FSTAB_FILE"
        dialog_show_warning "fstab file not found in /etc/fstab!\n\nThe system may not mount partitions correctly.\n\nPlease create a proper fstab file manually."

    fi

else

    log_warn "One or both UUIDs missing, skipping fstab update"
    log_debug "BOOT UUID present: $([ -n "$NEW_UUID_BOOT" ] && echo 'YES' || echo 'NO')"
    log_debug "ROOT UUID present: $([ -n "$NEW_UUID_ROOT" ] && echo 'YES' || echo 'NO')"
    
fi

log_header "FINAL CLEANUP AND COMPLETION"

dialog_show_wait "Finalizing and cleaning up. Please wait..."

cleanup_mounts

# The image is complete: from here on an exit does not remove it
IMAGE_IN_PROGRESS=""

log "Image repacking completed successfully!"
log_debug "Variable [OUTPUT_IMAGE] = '$IMAGE'"
log "You can find your repacked image at: $IMAGE"

{
    echo ""
    echo "================================================================================"
    echo "  REPACKING SUMMARY"
    echo "================================================================================"
    echo "Original Image: $ORIGINAL_IMAGE"
    echo "Repacked Image: $IMAGE"
    echo "Boot Partition Size: $BOOT_SIZE"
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

exit 0
