#!/usr/bin/env bash
# pxn-wine.sh — run PXN's official apps on Linux under Wine to update firmware
# and change wheelbase settings, with no Windows install.
#
# Why this exists: the VD6 base settings (rotation/Sense+/torque/soft-lock/pedal
# calibration) and the firmware flash sequence are PXN-proprietary and live only
# inside the official Windows apps. They are NOT documented like the rim LEDs are.
# The clean, safe way to drive them from Linux is to run those official apps under
# Wine — Wine forwards HID I/O to your real /dev/hidraw wheel. Wine is not Windows.
#
# Subcommands:
#   setup            create an isolated Wine prefix + install runtime deps
#   install-udev     install the udev rule granting access to the VD6 nodes
#   doctor           check Wine, HID access, and that the wheel is visible
#   settings         launch PXN SimRacing (rotation, Sense+, torque, pedals, ...)
#   install-sim      download + install PXN SimRacing into the prefix
#   joy              open Wine's Game Controllers panel (control joy.cpl)
#
# Requires: wine, winetricks, curl. Run the wheel-touching commands with the
# wheel POWERED ON. Firmware updates are done from inside the PXN SimRacing app
# (the Update tab) — that works once 'install-udev' has been run (the base drops
# to USB id 36e6:400e in programming mode and needs node access there too).

set -euo pipefail
export WINEPREFIX="${PXN_WINEPREFIX:-$HOME/.local/share/pxn-wine}"
export WINEDEBUG="${WINEDEBUG:--all}"
PXN_VID=36e6 PXN_PID=400f
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/pxn-wine"
SIM_URL="https://pxnapp.e-pxn.com.cn/app/PXN_SimRacing_PC_Setup_V1.6.6.exe"
UDEV_RULE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../udev" 2>/dev/null && pwd || true)/70-pxn-vd6.rules"

log(){ printf '\033[1;36m[pxn-wine]\033[0m %s\n' "$*"; }
err(){ printf '\033[1;31m[pxn-wine]\033[0m %s\n' "$*" >&2; }
need(){ command -v "$1" >/dev/null || { err "missing '$1' — install it first"; exit 1; }; }

# Self-heal the patched Wine HID drivers. The VD6 needs four winebus.sys/
# hidclass.sys fixes (serial/container/USB-compat-id) so PXN SimRacing sees the
# wheel; those live over the pacman-owned wine package and revert on any wine
# update. Re-deploy them when the system files are stock — but ONLY if the wine
# version still matches what they were built against (an ABI mismatch crashes
# wineserver). Built drivers + version live in ../wine-patches/drivers/.
# Patched driver binaries: prefer the ones bundled next to this script, fall
# back to the repo's wine-patches/drivers/ (kept in sync; the patch source for
# upstreaming lives in wine-patches/pxn-vd6-wine-hid.patch).
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
DRV_DIR=""
for _d in "$SELF_DIR" "$SELF_DIR/../wine-patches/drivers"; do
  if [ -f "$_d/winebus.sys.x86_64" ]; then DRV_DIR="$(cd "$_d" && pwd)"; break; fi
done
ensure_patched_drivers(){
  [ -n "$DRV_DIR" ] && [ -d "$DRV_DIR" ] || { err "patched drivers not found (../wine-patches/drivers) — skipping self-heal"; return 0; }
  local pairs=(
    "$DRV_DIR/winebus.sys.x86_64:/usr/lib/wine/x86_64-windows/winebus.sys"
    "$DRV_DIR/winebus.sys.i386:/usr/lib/wine/i386-windows/winebus.sys"
    "$DRV_DIR/hidclass.sys.x86_64:/usr/lib/wine/x86_64-windows/hidclass.sys"
    "$DRV_DIR/hidclass.sys.i386:/usr/lib/wine/i386-windows/hidclass.sys"
  )
  local need=0 p src dst
  for p in "${pairs[@]}"; do
    src=${p%%:*}; dst=${p#*:}
    [ -f "$src" ] && [ -f "$dst" ] || continue
    cmp -s "$src" "$dst" || need=1
  done
  [ "$need" = 1 ] || return 0   # already patched
  # version guard: don't deploy 11.11-built drivers onto a different wine
  local built cur
  built=$(cat "$DRV_DIR/BUILT_FOR_WINE" 2>/dev/null || echo unknown)
  cur=$(wine --version 2>/dev/null || echo unknown)
  if [ "$built" != "$cur" ]; then
    err "system Wine HID drivers are stock, but the patched ones were built for"
    err "  '$built' and you are running '$cur' — NOT deploying (ABI mismatch can crash wineserver)."
    err "  Rebuild from wine-patches/pxn-vd6-wine-hid.patch against $cur, then retry. The wheel may show Disconnected until then."
    return 0
  fi
  log "system Wine HID drivers are stock — redeploying patched winebus/hidclass (sudo)"
  for p in "${pairs[@]}"; do
    src=${p%%:*}; dst=${p#*:}
    [ -f "$src" ] || continue
    sudo cp "$src" "$dst" || { err "failed to deploy $dst"; return 1; }
  done
  wineserver -k 2>/dev/null || true; sleep 1
  log "patched drivers deployed."
}

# Force Wine's winebus to expose the VD6 via the *hidraw* backend instead of
# mapping it to an SDL gamepad. Without this, Wine swallows the wheel into a
# virtual Xbox-style controller (VID_845E) and HIDES the proprietary vendor
# interface (Usage Page 0xFF00, Report ID 0x01) that PXN SimRacing opens to
# talk to the base — so the app launches but "can't find the wheel".
# Wine 11.x: HKLM\System\CurrentControlSet\Services\WineBus !EnableHidraw
# (REG_MULTI_SZ of "VVVV:PPPP" uppercase hex). Native FFB is kernel-side and
# unaffected by this.
cmd_enable_hidraw(){
  wine reg add "HKLM\\System\\CurrentControlSet\\Services\\WineBus" \
    /v EnableHidraw /t REG_MULTI_SZ /d "${PXN_VID^^}:${PXN_PID^^}" /f >/dev/null 2>&1 \
    && log "winebus: forced hidraw backend for ${PXN_VID^^}:${PXN_PID^^} (exposes vendor HID)" \
    || err "could not set winebus EnableHidraw (is the prefix created? run: $0 setup)"
}

cmd_setup(){
  need wine; need winetricks
  log "Creating isolated Wine prefix at $WINEPREFIX"
  mkdir -p "$WINEPREFIX"
  wineboot -i >/dev/null 2>&1 || true
  log "Installing runtime deps (vcrun2019, corefonts) — PXN apps are Qt/MSVC"
  winetricks -q vcrun2019 corefonts || err "winetricks step had warnings (often OK)"
  cmd_enable_hidraw
  log "Done. Next: '$0 install-udev', then '$0 doctor' (wheel ON), then 'settings'."
}

cmd_install_udev(){
  [ -f "$UDEV_RULE" ] || { err "udev rule not found at: $UDEV_RULE"; exit 1; }
  log "Installing udev rule so your user can open the VD6's HID nodes."
  log "  -> covers normal mode (36e6:400f) AND programming mode (36e6:400e),"
  log "     the latter being required for in-app firmware updates to work."
  log "  (needs sudo to write /etc/udev/rules.d and reload udev)"
  sudo cp "$UDEV_RULE" /etc/udev/rules.d/70-pxn-vd6.rules || { err "copy failed"; exit 1; }
  sudo udevadm control --reload-rules
  sudo udevadm trigger --subsystem-match=hidraw --subsystem-match=usb
  log "Installed. If the wheel is on, its nodes are now group/uaccess-accessible."
  log "  Verify:  ls -l /dev/hidraw*   (the PXN nodes should be 'crw-rw---- … input')"
}

cmd_doctor(){
  need wine
  log "Wine: $(wine --version 2>/dev/null || echo MISSING)"
  log "Prefix: $WINEPREFIX  $( [ -d "$WINEPREFIX" ] && echo '(exists)' || echo '(run: setup)')"
  # device present?
  if lsusb 2>/dev/null | grep -qi "$PXN_VID:$PXN_PID"; then
    log "VD6 USB $PXN_VID:$PXN_PID — DETECTED"
  else
    err "VD6 ($PXN_VID:$PXN_PID) not in lsusb — power it on / plug it in."
  fi
  # hidraw access (Wine needs read/write on the wheel's hidraw nodes)
  local ok=0
  for h in /sys/class/hidraw/hidraw*; do
    grep -qi "$PXN_VID" "$h/device/uevent" 2>/dev/null || continue
    local node="/dev/$(basename "$h")"
    if [ -r "$node" ] && [ -w "$node" ]; then log "HID access OK: $node"; ok=1
    else err "No r/w on $node — add a udev rule (the universal-pidff rules grant this) or: sudo chmod a+rw $node"; fi
  done
  [ "$ok" = 1 ] || err "Wine can only reach the wheel if you have r/w on its hidraw node."
  # winebus: must prefer hidraw for the VD6, else the vendor interface is hidden
  if wine reg query "HKLM\\System\\CurrentControlSet\\Services\\WineBus" /v EnableHidraw 2>/dev/null \
       | grep -qi "${PXN_VID}:${PXN_PID}"; then
    log "winebus EnableHidraw: ${PXN_VID^^}:${PXN_PID^^} — SET (vendor HID exposed)"
  else
    err "winebus is NOT forcing hidraw for the VD6 — apps will not see the wheel."
    err "Fixing now..."; cmd_enable_hidraw
    err "Then fully restart Wine:  WINEPREFIX=$WINEPREFIX wineserver -k"
  fi
  log "Tip: inside Wine, the wheel should appear under HID; if an app can't find it,"
  log "     try 'wine control joy.cpl' to confirm Wine enumerates the device."
}

dl(){ # url dest
  mkdir -p "$CACHE"
  [ -f "$2" ] && { log "cached: $2"; return; }
  log "downloading $(basename "$2") ..."
  curl -fSL -A "Mozilla/5.0" -o "$2" "$1"
}

cmd_install_sim(){
  need wine; need curl
  dl "$SIM_URL" "$CACHE/PXN_SimRacing_Setup.exe"
  log "Launching PXN SimRacing installer under Wine (follow the GUI)..."
  log "NOTE: you are choosing to run vendor software; it installs into the isolated prefix only."
  wine "$CACHE/PXN_SimRacing_Setup.exe"
}

cmd_settings(){
  need wine
  ensure_patched_drivers
  local exe
  exe=$(find "$WINEPREFIX/drive_c" -iname "*SimRacing*.exe" 2>/dev/null | grep -vi uninstall | head -1 || true)
  [ -n "$exe" ] || { err "SimRacing not installed in prefix — run: $0 install-sim"; exit 1; }
  log "Launching PXN SimRacing for wheelbase settings (wheel must be ON)"
  log "  -> set rotation, Sense+, torque, soft-lock, pedal calibration here."
  wine "$exe"
}

cmd_joy(){
  need wine
  log "Opening Wine's Game Controllers panel (control joy.cpl)"
  log "  -> confirms whether Wine enumerates the VD6; test axes/buttons here."
  wine control joy.cpl
}

case "${1:-}" in
  setup)        cmd_setup ;;
  install-udev) cmd_install_udev ;;
  doctor)       cmd_doctor ;;
  install-sim)  cmd_install_sim ;;
  settings)     cmd_settings ;;
  joy)          cmd_joy ;;
  *) sed -n '2,30p' "$0"; echo; echo "usage: $0 {setup|install-udev|doctor|install-sim|settings|joy}";;
esac
