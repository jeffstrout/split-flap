#!/bin/bash
# Install (or remove) host hardening on a split-flap Pi (issues #98, #101):
#   - persistent journald
#   - Wi-Fi powersave off, persisted (NetworkManager conf + the Wi-Fi profiles)
#   - gateway-watchdog: probes the gateway every minute and recovers Wi-Fi in
#     tiers (re-activate, unpin BSSID + bounce, driver reload, capped reboot)
#
# Safe to re-run: files are only replaced when they changed, and services are
# only restarted when something they read changed. It never bounces Wi-Fi, so
# it is safe to run over SSH.
#
# Run on the Pi from a checkout of this repo (or a copy of deploy/host/):
#   sudo ./deploy/host/install-host-hardening.sh               # install / update
#   sudo DRY_RUN=1 ./deploy/host/install-host-hardening.sh     # watchdog logs only
#   sudo ./deploy/host/install-host-hardening.sh --uninstall   # rollback
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PREFIX="${PREFIX:-}"   # tests install into a temp root
IFACE="${IFACE:-wlan0}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
NMCLI="${NMCLI:-nmcli}"
IW="${IW:-iw}"

if [ -z "$PREFIX" ] && [ "$(id -u)" -ne 0 ]; then
  echo "run with sudo" >&2
  exit 1
fi

changed_journald=0
changed_units=0
changed_nm=0

# put SRC DEST MODE -> sets CHANGED=1 when DEST was created or replaced
put() {
  local src="$1" dest="$PREFIX$2" mode="$3"
  CHANGED=0
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
    echo "  = $2 (unchanged)"
    return
  fi
  install -D -m "$mode" "$src" "$dest"
  CHANGED=1
  echo "  + $2"
}

uninstall() {
  echo "→ Removing gateway watchdog and powersave conf (journald left as is)"
  "$SYSTEMCTL" disable --now gateway-watchdog.timer 2>/dev/null || true
  rm -f "$PREFIX/etc/systemd/system/gateway-watchdog.service" \
        "$PREFIX/etc/systemd/system/gateway-watchdog.timer" \
        "$PREFIX/usr/local/sbin/gateway-watchdog.sh" \
        "$PREFIX/etc/NetworkManager/conf.d/wifi-powersave-off.conf"
  "$SYSTEMCTL" daemon-reload || true
  "$NMCLI" general reload conf 2>/dev/null || true
  echo "Kept: /etc/default/gateway-watchdog, /var/lib/gateway-watchdog,"
  echo "      /var/log/gateway-watchdog.log, persistent journal."
  echo "Wi-Fi profiles keep 802-11-wireless.powersave=2 (off); that is harmless."
}

if [ "${1:-}" = "--uninstall" ]; then
  uninstall
  exit 0
elif [ -n "${1:-}" ]; then
  echo "usage: $0 [--uninstall]" >&2
  exit 64
fi

echo "→ Persistent journal"
mkdir -p "$PREFIX/var/log/journal"
put "$ROOT/journald-persistent.conf" /etc/systemd/journald.conf.d/persistent.conf 644
changed_journald=$CHANGED
if [ "$changed_journald" = 1 ] && [ -z "$PREFIX" ]; then
  systemd-tmpfiles --create --prefix /var/log/journal
  "$SYSTEMCTL" restart systemd-journald
fi

echo "→ Wi-Fi powersave off (persisted)"
put "$ROOT/NetworkManager/wifi-powersave-off.conf" /etc/NetworkManager/conf.d/wifi-powersave-off.conf 644
changed_nm=$CHANGED
if [ "$changed_nm" = 1 ]; then
  # Reload conf only: no NetworkManager restart, so Wi-Fi stays up.
  "$NMCLI" general reload conf 2>/dev/null || true
fi
# Also pin it on each saved Wi-Fi profile (takes effect at the next
# activation; no reconnect now).
while IFS=: read -r name type; do
  [ "$type" = "802-11-wireless" ] || continue
  cur=$("$NMCLI" -g 802-11-wireless.powersave connection show "$name" 2>/dev/null || echo "")
  case "$cur" in
    2|disable) echo "  = profile '$name' powersave already off" ;;
    *) "$NMCLI" connection modify "$name" 802-11-wireless.powersave 2 \
         && echo "  + profile '$name' powersave -> off" ;;
  esac
done < <("$NMCLI" -t -f NAME,TYPE connection show 2>/dev/null || true)
# And switch it off on the live interface right now.
"$IW" dev "$IFACE" set power_save off 2>/dev/null || true

echo "→ Gateway watchdog"
put "$ROOT/gateway-watchdog.sh" /usr/local/sbin/gateway-watchdog.sh 755
[ "$CHANGED" = 1 ] && changed_units=1
put "$ROOT/gateway-watchdog.service" /etc/systemd/system/gateway-watchdog.service 644
[ "$CHANGED" = 1 ] && changed_units=1
put "$ROOT/gateway-watchdog.timer" /etc/systemd/system/gateway-watchdog.timer 644
[ "$CHANGED" = 1 ] && changed_units=1
if [ ! -f "$PREFIX/etc/default/gateway-watchdog" ]; then
  put "$ROOT/gateway-watchdog.default" /etc/default/gateway-watchdog 644
fi
if [ -n "${DRY_RUN:-}" ]; then
  echo "  DRY_RUN=$DRY_RUN requested: set it in /etc/default/gateway-watchdog"
  if grep -q '^DRY_RUN=' "$PREFIX/etc/default/gateway-watchdog"; then
    sed -i "s/^DRY_RUN=.*/DRY_RUN=$DRY_RUN/" "$PREFIX/etc/default/gateway-watchdog"
  else
    echo "DRY_RUN=$DRY_RUN" >> "$PREFIX/etc/default/gateway-watchdog"
  fi
fi
mkdir -p "$PREFIX/var/lib/gateway-watchdog"
if [ "$changed_units" = 1 ]; then
  "$SYSTEMCTL" daemon-reload
fi
"$SYSTEMCTL" enable --now gateway-watchdog.timer

if [ -n "$PREFIX" ]; then
  echo "Done (PREFIX=$PREFIX, verification skipped)."
  exit 0
fi

echo "→ Verify"
echo "  timer enabled: $("$SYSTEMCTL" is-enabled gateway-watchdog.timer)"
echo "  power_save:    $("$IW" dev "$IFACE" get power_save 2>/dev/null || echo unknown)"
echo "  journal boots: $(journalctl --list-boots 2>/dev/null | wc -l)"
echo "  next run:      $("$SYSTEMCTL" list-timers gateway-watchdog.timer --no-legend 2>/dev/null | awk '{print $1, $2, $3}')"
echo "  status:        $(/usr/local/sbin/gateway-watchdog.sh --status || true)"
echo "Done. Watch it with: journalctl -t gateway-watchdog -f"
