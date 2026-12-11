#!/usr/bin/env bash
#
# install-ms912x.sh — Reproducible installer for the MacroSilicon MS912x
# USB-to-VGA/HDMI adapter (VID/PID 534d:6021, 534d:0821) on Linux.
#
# Tested on Arch Linux with GNOME (kernel 7.2.x). The driver is built and
# registered with DKMS, so it survives kernel upgrades and the same script
# can be re-run on any other host.
#
# Usage:
#   sudo ./install-ms912x.sh
#
# Environment overrides (optional):
#   MS912X_REPO=...   git URL of the ms912x driver (default: rhgndf/ms912x)
#   MS912X_DIR=...    install directory (default: /opt/ms912x)
#
# Note: this script installs the open-source ms912x DRM driver, which covers
# the MS912x family. Adapters based on MS913x (VID/PID 345f:9132/9133/9135)
# require the official MacroSilicon driver and are detected but skipped.
set -euo pipefail

REPO_URL="${MS912X_REPO:-https://github.com/rhgndf/ms912x.git}"
INSTALL_DIR="${MS912X_DIR:-/opt/ms912x}"
MODULE="ms912x"
DKMS_NAME="ms912x/0.1"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PATCH_FILE="${SCRIPT_DIR}/patches/ms912x-kernel-7.2-fixes.patch"

KERNEL="$(uname -r)"
KVER="${KERNEL%%-*}"
MAJOR="${KVER%%.*}"
MINOR="${KVER#*.}"
MINOR="${MINOR%%.*}"

log()  { echo -e "\033[1;32m[+] $*\033[0m"; }
warn() { echo -e "\033[1;33m[!] $*\033[0m"; }
die()  { echo -e "\033[1;31m[x] $*\033[0m" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo $0"
[[ -n "$MAJOR" && -n "$MINOR" ]] || die "Could not parse kernel version: $KERNEL"

# ---------------------------------------------------------------------------
# 1. Install build prerequisites (distro-aware)
# ---------------------------------------------------------------------------
install_prereqs() {
    # Never upgrade linux-headers here: on rolling distros the repository
    # version may not match the running kernel, and pacman/dnf/apt would then
    # replace the headers the DKMS build needs (on Arch this also removes the
    # already installed DKMS modules for the running kernel). Only install the
    # headers when the running kernel has no build tree yet.
    local need_headers=0
    [[ -d "/lib/modules/${KERNEL}/build" ]] || need_headers=1

    if command -v pacman >/dev/null 2>&1; then
        local pkgs=(dkms base-devel git)
        if (( need_headers )); then
            pkgs+=(linux-headers)
            # Refresh the databases only when something has to be installed;
            # -Sy would otherwise pull a newer, incompatible linux-headers.
            pacman -Sy --noconfirm
        fi
        pacman -S --needed --noconfirm "${pkgs[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        local pkgs=(dkms gcc make git)
        if (( need_headers )); then
            pkgs+=("kernel-devel-${KERNEL}")
        fi
        dnf install -y "${pkgs[@]}"
    elif command -v apt-get >/dev/null 2>&1; then
        local pkgs=(dkms build-essential git)
        if (( need_headers )); then
            pkgs+=("linux-headers-${KERNEL}")
            apt-get update
        fi
        apt-get install -y "${pkgs[@]}"
    else
        warn "Unknown package manager. Install kernel headers + dkms + git manually."
    fi
    [[ -d "/lib/modules/${KERNEL}/build" ]] || \
        die "Kernel headers for ${KERNEL} not found. Install the matching linux-headers package."
}

# ---------------------------------------------------------------------------
# 2. Pick the driver branch that matches the running kernel
# ---------------------------------------------------------------------------
pick_branch() {
    local target="kernel-${MAJOR}.${MINOR}"
    local heads branch
    heads="$(git ls-remote --heads "$REPO_URL" | sed 's#.*refs/heads/##')"

    if grep -qx "$target" <<<"$heads"; then
        echo "$target"
    elif branch="$(printf '%s\n' "$heads" | grep -E "^kernel-${MAJOR}\." | sort -V | tail -n1)"; [[ -n "$branch" ]]; then
        echo "$branch"
    else
        echo "main"
    fi
}

# ---------------------------------------------------------------------------
# 3. Adapter detection (informational)
# ---------------------------------------------------------------------------
detect_adapter() {
    local ids klog
    ids="$(lsusb 2>/dev/null | grep -iE "534d|345f" || true)"
    if grep -qiE "534d" <<<"$ids"; then
        log "MS912x adapter detected: $(grep -i 534d <<<"$ids")"
    elif grep -qiE "345f" <<<"$ids"; then
        warn "MS913x adapter detected ($(grep -i 345f <<<"$ids"))."
        warn "The MS913x chips need the official MacroSilicon driver, NOT this one."
    else
        warn "No MacroSilicon adapter currently connected — the module will be"
        warn "installed and will bind automatically when the adapter is plugged in."

        # A wedged dongle does not enumerate at all: the kernel logs EPROTO
        # (-71) while reading the device descriptor. This is not a driver
        # problem, and a warm reboot does not help because USB VBUS stays on.
        klog="$(journalctl -k -b --no-pager 2>/dev/null || true)"
        if grep -qE 'usb [0-9]+-[0-9.]+:.*(error -71|device not accepting address)' <<<"$klog"; then
            warn "A USB device is failing enumeration with error -71 (EPROTO)."
            warn "If that is the display adapter, its firmware is wedged. Unplug"
            warn "it for ~10 seconds and plug it back in (or power-cycle that USB"
            warn "port) before relying on the driver."
        fi
    fi
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
log "Kernel: ${KERNEL} (major.minor = ${MAJOR}.${MINOR})"
install_prereqs
detect_adapter

BRANCH="$(pick_branch)"
log "Driver branch: ${BRANCH}"

if [[ ! -d "$INSTALL_DIR/.git" ]]; then
    git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$INSTALL_DIR"
else
    git -C "$INSTALL_DIR" fetch --all --prune
    # The driver repo force-pushes its kernel branches, so a fast-forward pull
    # can fail. Sync the local branch to the remote one instead.
    git -C "$INSTALL_DIR" checkout -f -B "$BRANCH" "origin/$BRANCH"
fi

# Upstream uses $(shell uname -r), which picks the running kernel even when
# DKMS builds for a different one (e.g. dkms autoinstall after an upgrade).
if grep -qF 'KVER ?= $(shell uname -r)' "$INSTALL_DIR/Makefile"; then
    sed -i 's|^KVER ?= .*|KVER ?= $(if $(KERNELRELEASE),$(KERNELRELEASE),$(shell uname -r))|' \
        "$INSTALL_DIR/Makefile"
fi

# Local fixes for USB 2.0 adapters: upstream PR #45 (shadow framebuffer with
# accumulated damage), 16-pixel damage alignment and compositor backpressure.
if [[ "$BRANCH" == "kernel-7.2" && -f "$PATCH_FILE" ]]; then
    log "Applying kernel-7.2 fixes (PR #45, 16px alignment, backpressure)..."
    if git -C "$INSTALL_DIR" apply --check "$PATCH_FILE" 2>/dev/null; then
        git -C "$INSTALL_DIR" apply "$PATCH_FILE"
    else
        warn "Local kernel-7.2 patch does not apply; continuing without it."
    fi
fi

log "Building and installing with DKMS (this may take a while)..."
dkms remove "$DKMS_NAME" --all 2>/dev/null || true
( cd "$INSTALL_DIR" && dkms install . )

log "Reloading ${MODULE} and enabling it at boot..."
if lsmod | grep -q "^${MODULE} "; then
    modprobe -r "$MODULE" 2>/dev/null || \
        warn "Could not unload ${MODULE} (in use?); reboot to activate the new module."
fi
modprobe "$MODULE" 2>/dev/null || warn "Could not load ${MODULE}; check dmesg."
grep -qx "$MODULE" /etc/modules-load.d/ms912x.conf 2>/dev/null || \
    echo "$MODULE" > /etc/modules-load.d/ms912x.conf

# Persist the USB backpressure tuning used to avoid cursor/window trails.
if [[ -e "/sys/module/${MODULE}/parameters/throttle_area" ]]; then
    echo 150000 > "/sys/module/${MODULE}/parameters/throttle_area"
    echo 50 > "/sys/module/${MODULE}/parameters/throttle_ms"
    echo "options ${MODULE} throttle_area=150000 throttle_ms=50" \
        > /etc/modprobe.d/ms912x.conf
    log "USB backpressure enabled (throttle_area=150000, throttle_ms=50)."
fi

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------
echo
log "Verification:"
dkms status | grep "$DKMS_NAME" || warn "DKMS status: ${DKMS_NAME} not found"
lsmod | grep "$MODULE" || warn "module ${MODULE} is not loaded"
if ! lsusb 2>/dev/null | grep -qiE "534d|345f"; then
    warn "The adapter is not enumerated right now; the driver is installed but idle."
    warn "Replug it (or power-cycle the USB port) if it does not come back."
fi
for d in /sys/class/drm/card*/card*-*; do
    [[ -e "$d/status" ]] || continue
    printf '  %-24s %-11s %s\n' "${d##*/}" "$(cat "$d/status")" "$(head -n1 "$d/modes" 2>/dev/null)"
done

echo
cat <<'EOF'
Post-install notes
------------------
1. Configure the new output in Settings -> Displays (mirror or extend).
   On GNOME Wayland, re-login if the output does not appear immediately.

2. The device updates the framebuffer in 16-pixel blocks per row, so the
   width of every transfer must be a multiple of 16. Modes at 85.5 MHz
   (1360x768, 1366x768) are corrupted on these USB 2.0 adapters: use
   1280x720@60 (or 1280x768@60) instead. On 1366x768 the driver now updates
   only the first 1360 columns, leaving a 6-pixel stripe on the right edge
   instead of a garbled picture.

3. If the mouse cursor is invisible on the external display under GNOME
   Wayland (no cursor plane in this driver), either change the cursor size
   (Accessibility -> Cursor) or use the "GNOME on Xorg" session.

4. The module is registered with DKMS (AUTOINSTALL=yes): after a kernel
   upgrade just reboot, or run: sudo dkms autoinstall

5. Cursor/window trails on USB 2.0 are mitigated by compositor backpressure
   (throttle_area=150000, throttle_ms=50, see /etc/modprobe.d/ms912x.conf).
   Lower throttle_area to throttle sooner, raise it to throttle later;
   0 disables the backpressure.
EOF