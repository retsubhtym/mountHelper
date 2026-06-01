#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="img-mount-helper"
IMAGE="${1:-}"
MOUNT_BASE="${MOUNT_BASE:-/mnt/disk-image}"
DEFAULT_READONLY="${READONLY:-ask}"
AUTO_SHELL="${AUTO_SHELL:-1}"
KEEP_MOUNTED="${KEEP_MOUNTED:-0}"
FORCE_CLEANUP="${FORCE_CLEANUP:-0}"

LOOP_DEV=""
MOUNT_ROOT=""
MOUNT_POINT=""
MOUNTED_DEV=""
READONLY=""
CLEANED_UP=0

BOLD=$'\033[1m'
DIM=$'\033[2m'
RED=$'\033[31m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
BLUE=$'\033[34m'
MAGENTA=$'\033[35m'
CYAN=$'\033[36m'
RESET=$'\033[0m'

if [[ ! -t 1 ]]; then
    BOLD="" DIM="" RED="" GREEN="" YELLOW="" BLUE="" MAGENTA="" CYAN="" RESET=""
fi

log() { printf '%s\n' "${BLUE}◆${RESET} $*"; }
ok() { printf '%s\n' "${GREEN}✓${RESET} $*"; }
warn() { printf '%s\n' "${YELLOW}⚠${RESET} $*" >&2; }
err() { printf '%s\n' "${RED}✗${RESET} $*" >&2; }
die() { err "$*"; exit 1; }

usage() {
    cat <<EOF
${BOLD}${APP_NAME}${RESET} — interactive raw image mounter

Usage:
  sudo ./img-mount-helper.sh [image.raw]

Environment:
  MOUNT_BASE=/mnt/disk-image   base directory for mounts
  READONLY=ask|1|0             default mount mode; ask by default
  AUTO_SHELL=1|0               open shell after mount; default 1
  KEEP_MOUNTED=1               do not auto-cleanup on exit
  FORCE_CLEANUP=1              kill busy processes if unmount fails

Keys/features are prompt based: select image, partition, ro/rw mode,
open shells, list files, and cleanup safely.
EOF
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "Run as root: sudo $0 ${IMAGE:+"$IMAGE"}"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

require_commands() {
    local cmd
    for cmd in bash losetup kpartx dmsetup mount umount lsblk findmnt readlink fuser awk sort grep sync; do
        require_cmd "${cmd}"
    done
}

run() {
    log "${*}"
    "$@"
}

retry() {
    local attempts="$1" delay="$2"
    shift 2
    local i
    for ((i = 1; i <= attempts; i++)); do
        if "$@"; then
            return 0
        fi
        sleep "${delay}"
    done
    return 1
}

pause() {
    local _
    read -r -p "Press Enter to continue... " _ || true
}

ask_yes_no() {
    local prompt="$1" default="${2:-N}" answer suffix
    case "${default}" in
        y|Y) suffix="[Y/n]" ;;
        *) suffix="[y/N]" ;;
    esac

    while true; do
        read -r -p "${prompt} ${suffix}: " answer || answer=""
        answer="${answer:-${default}}"
        case "${answer}" in
            y|Y|yes|YES) return 0 ;;
            n|N|no|NO) return 1 ;;
            *) echo "Please answer yes or no." ;;
        esac
    done
}

choose_from_menu() {
    local title="$1"
    shift
    local options=("$@")
    local choice i

    echo >&2
    echo "${BOLD}${title}${RESET}" >&2
    for i in "${!options[@]}"; do
        printf "  ${CYAN}%2d${RESET}) %s\n" "$((i + 1))" "${options[$i]}" >&2
    done
    echo >&2

    while true; do
        read -r -p "Choose [1-${#options[@]}]: " choice
        if [[ "${choice}" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            echo "$((choice - 1))"
            return 0
        fi
        warn "Invalid choice."
    done
}

ensure_loop_nodes() {
    mknod /dev/loop-control c 10 237 2>/dev/null || true
    local i
    for i in $(seq 0 127); do
        mknod "/dev/loop${i}" b 7 "${i}" 2>/dev/null || true
    done
}

ensure_devmapper_node() {
    mkdir -p /dev/mapper
    mknod /dev/mapper/control c 10 236 2>/dev/null || true
}

check_kernel_features() {
    ensure_loop_nodes
    ensure_devmapper_node

    losetup -f >/dev/null 2>&1 || die "No usable loop devices. If in Docker, run with --privileged."
    if ! dmsetup version >/dev/null 2>&1; then
        dmsetup version || true
        die "No usable device-mapper. If in Docker, run with --privileged."
    fi
}

pick_image_interactively() {
    if command -v fzf >/dev/null 2>&1; then
        IMAGE="$(find . -type f \( -name '*.img' -o -name '*.raw' -o -name '*.dd' -o -name '*.qcow2' -o -name '*.bin' \) 2>/dev/null | sort | fzf --prompt='image> ' || true)"
    fi

    while [[ -z "${IMAGE}" ]]; do
        read -r -e -p "Path to raw disk image: " IMAGE
    done
}

choose_image() {
    if [[ -z "${IMAGE}" ]]; then
        pick_image_interactively
    fi
    [[ -f "${IMAGE}" ]] || die "Image file not found: ${IMAGE}"
    IMAGE="$(readlink -f "${IMAGE}")"
    ok "Image: ${IMAGE}"
}

attach_image() {
    check_kernel_features

    log "Attaching image with losetup..."
    LOOP_DEV="$(losetup --find --show "${IMAGE}")"
    [[ -b "${LOOP_DEV}" ]] || die "losetup did not return a block device"
    ok "Loop device: ${LOOP_DEV}"

    log "Creating partition mappings with kpartx..."
    kpartx -av "${LOOP_DEV}"
    udevadm settle 2>/dev/null || sleep 1
}

collect_partitions() {
    local part_name maj_min major minor dev_path mapper_path plain_path info
    PART_DEVS=()
    PART_LABELS=()

    while read -r part_name maj_min; do
        [[ -n "${part_name}" && -n "${maj_min}" ]] || continue

        # kpartx creates device-mapper nodes. The reliable user-facing path is
        # /dev/mapper/<name>. Some environments also expose /dev/<name>, but
        # those nodes can be stale or unusable, so prefer /dev/mapper first.
        mapper_path="/dev/mapper/${part_name}"
        plain_path="/dev/${part_name}"
        dev_path=""

        if [[ -b "${mapper_path}" ]]; then
            dev_path="${mapper_path}"
        elif [[ -b "${plain_path}" ]]; then
            dev_path="${plain_path}"
        else
            major="${maj_min%%:*}"
            minor="${maj_min##*:}"
            warn "Creating missing mapper block node ${mapper_path} (${major}:${minor})"
            mkdir -p /dev/mapper
            mknod "${mapper_path}" b "${major}" "${minor}" 2>/dev/null || true
            [[ -b "${mapper_path}" ]] && dev_path="${mapper_path}"
        fi

        if [[ -n "${dev_path}" && -b "${dev_path}" ]]; then
            info="$(lsblk -no SIZE,FSTYPE,LABEL,UUID "${dev_path}" 2>/dev/null | awk '{$1=$1; print}' || true)"
            PART_DEVS+=("${dev_path}")
            PART_LABELS+=("${dev_path}  ${info}")
        fi
    done < <(lsblk -nr -o NAME,MAJ:MIN "${LOOP_DEV}" | awk 'NR > 1 { print $1, $2 }')

    if [[ "${#PART_DEVS[@]}" -eq 0 ]]; then
        echo
        warn "No partition block devices found. Debug output:"
        lsblk "${LOOP_DEV}" || true
        dmsetup ls || true
        fdisk -l "${LOOP_DEV}" || true
        die "kpartx created no usable partition block devices."
    fi
}

choose_partition() {
    local idx
    idx="$(choose_from_menu "Detected partitions" "${PART_LABELS[@]}")"
    MOUNTED_DEV="${PART_DEVS[$idx]}"
    ok "Selected partition: ${MOUNTED_DEV}"
}

choose_mount_mode() {
    case "${DEFAULT_READONLY}" in
        1|true|yes|ro) READONLY=1 ;;
        0|false|no|rw) READONLY=0 ;;
        *)
            if ask_yes_no "Mount read-only?" "Y"; then
                READONLY=1
            else
                READONLY=0
            fi
            ;;
    esac
}

safe_mount_name() {
    local s="$1"
    s="${s//\//_}"
    s="${s// /_}"
    printf '%s' "${s}"
}

mount_partition() {
    local mode_opts=()
    [[ "${READONLY}" == 1 ]] && mode_opts=(-o ro)

    MOUNT_ROOT="${MOUNT_BASE}/$(safe_mount_name "$(basename "${IMAGE}")")"
    MOUNT_POINT="${MOUNT_ROOT}/$(basename "${MOUNTED_DEV}")"
    mkdir -p "${MOUNT_POINT}"

    [[ -b "${MOUNTED_DEV}" ]] || die "Selected partition is not a block device: ${MOUNTED_DEV}"

    log "Mounting ${MOUNTED_DEV} at ${MOUNT_POINT} $([[ "${READONLY}" == 1 ]] && echo '(read-only)' || echo '(read-write)')"
    if ! mount "${mode_opts[@]}" "${MOUNTED_DEV}" "${MOUNT_POINT}"; then
        warn "Mount failed. Device details:"
        ls -l "${MOUNTED_DEV}" 2>/dev/null || true
        lsblk "${LOOP_DEV}" 2>/dev/null || true
        die "Failed to mount ${MOUNTED_DEV}"
    fi
    ok "Mounted at ${MOUNT_POINT}"
    if [[ "${READONLY}" == 0 ]]; then
        warn "Mounted read-write. Changes can modify the image."
    fi
}

show_busy_processes() {
    local target="$1"
    echo
    warn "Processes using ${target}:"
    fuser -vm "${target}" 2>/dev/null || true
    echo
}

try_unmount_one() {
    local target="$1"

    mountpoint -q "${target}" || return 0
    log "Unmounting ${target}"

    if retry 3 0.4 umount "${target}"; then
        ok "Unmounted ${target}"
        return 0
    fi

    show_busy_processes "${target}"

    if [[ "${FORCE_CLEANUP}" == 1 ]]; then
        warn "FORCE_CLEANUP=1: asking fuser to terminate users of ${target}"
        fuser -km "${target}" 2>/dev/null || true
        sleep 1
        if retry 3 0.4 umount "${target}"; then
            ok "Unmounted ${target} after killing busy processes"
            return 0
        fi
    elif ask_yes_no "Unmount failed because it is busy. Kill processes using ${target}?" "N"; then
        fuser -km "${target}" 2>/dev/null || true
        sleep 1
        if retry 3 0.4 umount "${target}"; then
            ok "Unmounted ${target} after killing busy processes"
            return 0
        fi
    fi

    if ask_yes_no "Still busy. Use lazy unmount for ${target}?" "Y"; then
        umount -l "${target}"
        ok "Lazy-unmounted ${target}"
        return 0
    fi

    return 1
}

mount_targets_under() {
    local base="$1"
    [[ -n "${base}" ]] || return 0

    # findmnt -R only works reliably when the argument itself is a mount target.
    # Here MOUNT_ROOT is usually just a directory containing partition mounts, so
    # scan all mount targets and prefix-match instead.
    findmnt -nr -o TARGET 2>/dev/null | awk -v base="${base%/}" '
        $0 == base || index($0, base "/") == 1 { print }
    '
}

mount_targets_for_device() {
    local dev="$1"
    [[ -n "${dev}" ]] || return 0
    findmnt -nr -S "${dev}" -o TARGET 2>/dev/null || true
}

cleanup_mount_targets() {
    local target failed=0
    local targets=()

    # Mounts below our mount root, including nested bind/proc/sys mounts.
    if [[ -n "${MOUNT_ROOT}" ]]; then
        while read -r target; do
            [[ -n "${target}" ]] && targets+=("${target}")
        done < <(mount_targets_under "${MOUNT_ROOT}")
    fi

    # Mounts whose source is one of the mapped partition devices. This catches
    # cases where the mount root prefix scan missed something.
    local dev
    for dev in "${PART_DEVS[@]:-}" "${MOUNTED_DEV:-}"; do
        [[ -n "${dev}" ]] || continue
        while read -r target; do
            [[ -n "${target}" ]] && targets+=("${target}")
        done < <(mount_targets_for_device "${dev}")
    done

    # Unique + deepest first, so nested mounts are removed before parents.
    while read -r target; do
        [[ -n "${target}" ]] || continue
        try_unmount_one "${target}" || failed=1
    done < <(printf '%s\n' "${targets[@]}" | awk 'NF && !seen[$0]++' | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-)

    return "${failed}"
}

remove_mappings_and_loop() {
    if [[ -n "${LOOP_DEV}" ]]; then
        log "Removing kpartx mappings for ${LOOP_DEV}"
        if ! retry 8 0.5 kpartx -dv "${LOOP_DEV}"; then
            warn "kpartx mappings could not be fully removed; checking for still-mounted partitions..."
            cleanup_mount_targets || true
            if ! retry 4 0.5 kpartx -dv "${LOOP_DEV}"; then
                warn "kpartx mappings could not be fully removed. Current state:"
                lsblk "${LOOP_DEV}" 2>/dev/null || true
                dmsetup ls 2>/dev/null || true
                return 1
            fi
        fi

        udevadm settle 2>/dev/null || sleep 1

        log "Detaching loop device ${LOOP_DEV}"
        if ! retry 10 0.5 losetup -d "${LOOP_DEV}"; then
            warn "Failed to detach ${LOOP_DEV}. Users:"
            fuser -vm "${LOOP_DEV}" 2>/dev/null || true
            losetup -a | grep -F "${IMAGE}" || true
            return 1
        fi
        ok "Detached ${LOOP_DEV}"
    fi
}

cleanup() {
    local exit_code=$?
    [[ "${CLEANED_UP}" == 1 ]] && exit "${exit_code}"
    CLEANED_UP=1

    if [[ "${KEEP_MOUNTED}" == 1 ]]; then
        warn "KEEP_MOUNTED=1: leaving mount active."
        echo "Mount point: ${MOUNT_POINT:-unknown}"
        exit "${exit_code}"
    fi

    echo
    log "Cleaning up..."
    set +e
    sync

    if ! cleanup_mount_targets; then
        err "One or more mount points are still busy. Not removing mappings or loop device."
        print_manual_cleanup
        exit 1
    fi

    if [[ -n "${MOUNT_ROOT}" ]]; then
        find "${MOUNT_ROOT}" -depth -type d -empty -delete 2>/dev/null || true
    fi

    if ! remove_mappings_and_loop; then
        print_manual_cleanup
        exit 1
    fi

    ok "Cleanup finished."
    exit "${exit_code}"
}

print_manual_cleanup() {
    cat >&2 <<EOF

Manual cleanup commands:
  findmnt -nr -o SOURCE,TARGET | grep -F '${MOUNT_ROOT:-${MOUNT_POINT:-/mnt/disk-image}}'
  findmnt -nr -S '${MOUNTED_DEV:-<partition-dev>}' -o TARGET
  umount '${MOUNT_POINT:-<mount-point>}'
  umount -l '${MOUNT_POINT:-<mount-point>}'        # if busy and you accept lazy unmount
  kpartx -dv '${LOOP_DEV:-<loop-dev>}'
  losetup -d '${LOOP_DEV:-<loop-dev>}'

To inspect busy users:
  fuser -vm '${MOUNT_POINT:-<mount-point>}'
  fuser -vm '${MOUNTED_DEV:-<partition-dev>}'
EOF
}

open_shell_here() {
    echo
    ok "Mounted successfully"
    printf "  Device:      %s\n" "${MOUNTED_DEV}"
    printf "  Mount point: %s\n" "${MOUNT_POINT}"
    printf "  Mode:        %s\n" "$([[ "${READONLY}" == 1 ]] && echo read-only || echo read-write)"
    echo

    if [[ "${AUTO_SHELL}" == 1 ]]; then
        log "Opening shell in mounted directory. Exit shell to cleanup."
        ( cd "${MOUNT_POINT}" && "${SHELL:-/bin/bash}" )
        cd / >/dev/null 2>&1 || true
    fi
}

post_mount_menu() {
    local idx
    while true; do
        idx="$(choose_from_menu "Mounted actions" \
            "Open shell here" \
            "Show mount details" \
            "Unmount and quit")"
        case "${idx}" in
            0) ( cd "${MOUNT_POINT}" && "${SHELL:-/bin/bash}" ); cd / >/dev/null 2>&1 || true ;;
            1) findmnt -R "${MOUNT_POINT}"; lsblk "${LOOP_DEV}"; pause ;;
            2) break ;;
        esac
    done
}

main() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    require_root
    require_commands
    choose_image

    trap cleanup EXIT INT TERM HUP

    attach_image
    collect_partitions
    choose_partition
    choose_mount_mode
    mount_partition
    open_shell_here
    post_mount_menu
}

main "$@"
