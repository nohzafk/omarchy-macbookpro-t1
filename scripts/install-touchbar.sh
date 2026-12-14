#!/usr/bin/env bash
# install-touchbar.sh — install and enable the Apple T1 Touch Bar (iBridge) driver
# on Omarchy / Arch, including on kernel 7.3.x where the driver must be a
# platform_driver (the patched source in drivers/appleibridge/ already is).
#
# Idempotent: safe to re-run. It re-applies the same known-good state.
#   sudo ./install-touchbar.sh            # install + enable + bring up now
#   sudo ./install-touchbar.sh --check    # read-only: report what's present/missing, change nothing
#
# What it does (in order):
#   0. sanity: T1 present as 05ac:8600 (not 1281 recovery), root, kernel headers
#   1. install linux-headers + dkms
#   2. stage the patched driver source into /usr/src/appleibridge-0.1 and DKMS build+install
#   3. write /etc/modprobe.d/apple-ibridge.conf  (tb_mode_param=keyboard + usbhid quirk +
#      blacklist so udev can't autoload these early; the service insmods them deliberately)
#   4. install touchbar-enable.sh + touchbar.service, enable + start it
#   5. report the result; run scripts/omarchy-verify-hardware.sh for the full check
#
# Never commit machine-specific data (MAC addresses, etc.). This script writes none.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
DRV_SRC="$REPO_ROOT/drivers/appleibridge"
SYSTEMD_DIR="$REPO_ROOT/systemd"
VERIFY="$REPO_ROOT/scripts/omarchy-verify-hardware.sh"

MODNAME=appleibridge
MODVER=0.1
SRCDEST=/usr/src/appleibridge-0.1
MODPROBE=/etc/modprobe.d/apple-ibridge.conf
ENABLE_SCRIPT=/usr/local/sbin/touchbar-enable.sh
SERVICE_NAME=touchbar.service

CHECK_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

need_root() {
  [[ $EUID -eq 0 ]] || die "must run as root (sudo $0 ${CHECK_ONLY:+--check})"
}

# ── 0. sanity ────────────────────────────────────────────────────────────────────────────
check_t1() {
  local found=""
  for d in /sys/bus/usb/devices/*/; do
    [[ $(cat "$d/idVendor" 2>/dev/null) == 05ac ]] || continue
    local p; p=$(cat "$d/idProduct" 2>/dev/null)
    [[ "$p" == 8600 ]] && found=ok
    [[ "$p" == 1281 ]] && { warn "T1 is in RECOVERY MODE (05ac:1281) - ESP firmware missing."; warn "Touch Bar cannot work until the ESP is restored. Aborting."; exit 1; }
  done
  [[ -n "$found" ]] || warn "no iBridge (05ac:8600) present - is this a T1 MacBook Pro?"
}

check_prereqs() {
  command -v dkms >/dev/null || warn "dkms not installed (installer will add it)"
  [[ -d /usr/lib/modules/$(uname -r)/build ]] || warn "no kernel build dir for $(uname -r) (install linux-headers)"
  [[ -f "$DRV_SRC/apple-ibridge.c" ]] || die "driver source not found at $DRV_SRC"
  grep -q 'platform_driver' "$DRV_SRC/apple-ibridge.c" \
    || warn "apple-ibridge.c has no platform_driver - it may not be the 7.3 patched build"
}

# ── 1. packages ──────────────────────────────────────────────────────────────────────────
install_packages() {
  if command -v pacman >/dev/null; then
    pacman -S --needed --noconfirm linux-headers dkms
  else
    warn "pacman not found - install dkms + linux-headers yourself for your distro"
  fi
}

# ── 2. stage source + DKMS ──────────────────────────────────────────────────────────────
stage_and_build() {
  log "staging driver source to $SRCDEST"
  mkdir -p "$SRCDEST"
  # shellcheck disable=SC2086
  cp "$DRV_SRC/apple-ib-als.c" "$DRV_SRC/apple-ib-tb.c" "$DRV_SRC/apple-ibridge.c" \
     "$DRV_SRC/apple-ibridge.h" "$DRV_SRC/Makefile" "$DRV_SRC/dkms.conf" "$SRCDEST/"

  log "DKMS add/build/install ($MODNAME $MODVER for $(uname -r))"
  dkms add -m "$MODNAME" -v "$MODVER" 2>/dev/null || true
  # --force so the patched source is guaranteed to be what gets built
  dkms build -m "$MODNAME" -v "$MODVER" --force
  dkms install -m "$MODNAME" -v "$MODVER"

  local m
  for m in apple-ibridge apple-ib-tb apple-ib-als; do
    [[ -f "/lib/modules/$(uname -r)/updates/dkms/$m.ko.zst" || -f "/lib/modules/$(uname -r)/updates/dkms/$m.ko" ]] \
      || die "DKMS did not produce $m.ko - see: dkms status / var/lib/dkms/$MODNAME/$MODVER/build/make.log"
  done
  log "DKMS modules present in updates/dkms"
}

# ── 3. modprobe config (options + blacklist) ─────────────────────────────────────────────
write_modprobe() {
  log "writing $MODPROBE (options + blacklist)"
  # Model-agnostic. The blacklist stops udev/modprobe from autoloading these early (which
  # can load them before the service and with the wrong mode); the service insmods them
  # deliberately and insmod ignores the blacklist. tb_mode_param=keyboard selects the USB
  # config the device already boots in so the (patched) mode switch takes its early return
  # and never re-enters the mutex. The usbhid quirk 0x0004 = HID_QUIRK_NO_INIT_REPORTS.
  cat > "$MODPROBE" <<'EOF'
# Apple T1 iBridge (Touch Bar) - managed by install-touchbar.sh
# Load the coordinator in keyboard mode so the USB mode switch takes its early return
# and never re-binds interfaces synchronously (which self-deadlocks on the mutex).
options apple_ibridge tb_mode_param=keyboard
# usbhid must not init-report the iBridge HID interfaces before apple_ibridge claims them.
# 0x0004 = HID_QUIRK_NO_INIT_REPORTS.
options usbhid quirks=0x05ac:0x8600:0x0004
# Do not autoload these via modalias/udev before touchbar.service runs; the service
# insmods them directly (insmod ignores this blacklist).
blacklist apple_ibridge
blacklist apple_ib_tb
blacklist apple_ib_als
EOF
}

# ── 4. service ───────────────────────────────────────────────────────────────────────────
install_service() {
  log "installing service + enable script"
  install -d /etc/systemd/system
  install -m 755 "$SYSTEMD_DIR/touchbar-enable.sh" "$ENABLE_SCRIPT"
  install -m 644 "$SYSTEMD_DIR/touchbar.service" /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now "$SERVICE_NAME"
}

# ── 5. verify ───────────────────────────────────────────────────────────────────────────
verify() {
  log "bring-up status:"
  systemctl is-active "$SERVICE_NAME" >/dev/null 2>&1 \
    && echo "  touchbar.service: active" || echo "  touchbar.service: NOT active (see journalctl -u $SERVICE_NAME)"
  local m
  for m in apple_ibridge apple_ib_tb apple_ib_als; do
    grep -q "^$m " /proc/modules && echo "  module $m: loaded" || echo "  module $m: NOT loaded"
  done
  if [[ -x "$VERIFY" ]]; then
    echo
    log "full hardware check:"
    bash "$VERIFY" || true
  fi
}

main() {
  log "Apple T1 Touch Bar installer ($(uname -r))"
  check_t1
  check_prereqs
  if [[ $CHECK_ONLY -eq 1 ]]; then
    log "check mode: prerequisites ok, not changing anything"
    exit 0
  fi
  need_root
  install_packages
  stage_and_build
  write_modprobe
  install_service
  echo
  verify
  log "done. If the strip is still dark: journalctl -u $SERVICE_NAME -n 50 and re-run with --check."
}

main "$@"