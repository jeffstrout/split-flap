#!/bin/bash
# gateway-watchdog: Wi-Fi self-recovery for the split-flap wall Pi (issue #101).
#
# The wall Pi (splitflap.strout.us / 192.168.0.17, Pi 4B, brcmfmac43455) is
# Wi-Fi only. Hardwiring it is not possible where it hangs. Its known failure
# is a brcmfmac "soft wedge": the radio stays associated, NetworkManager sees
# no disconnect, the kiosk keeps running, but the LAN can't reach the host.
# Sometimes small frames still pass while large ones are dropped (2026-11-30:
# 56-byte pings answered, 400+ byte pings lost 100%, SSH stalled at key
# exchange). A 56-byte ping alone does not see that state, so this checks
# both a small and a large probe.
#
# Run by gateway-watchdog.timer once a minute. One run = one check:
#   healthy   -> reset the failure count
#   unhealthy -> count it; at the thresholds below, take the next recovery step:
#     tier 1  nmcli re-activates the Wi-Fi connection (forces a reassociation)
#     tier 2  drop the BSSID pin for this boot (any AP with the same SSID),
#             bounce wlan0, re-activate
#     tier 3  reload the brcmfmac driver and firmware, re-activate
#     tier 4  reboot, capped (REBOOT_MAX_6H / REBOOT_MAX_24H). Past the cap it
#             logs and starts the non-reboot ladder again.
#
# Usage:
#   gateway-watchdog.sh            one check (what the timer runs)
#   gateway-watchdog.sh --status   print the last state as JSON (no probing,
#                                  no actions). Exit 0 healthy, 1 unhealthy,
#                                  2 never run.
#   DRY_RUN=1 gateway-watchdog.sh  probe and log, but only say what it would do
#
# Every setting below can be overridden from the environment, or from
# /etc/default/gateway-watchdog (read by the systemd unit).
set -uo pipefail

IFACE="${IFACE:-wlan0}"
GW_FALLBACK="${GW_FALLBACK:-192.168.0.1}"
SMALL_SIZE="${SMALL_SIZE:-56}"
LARGE_SIZE="${LARGE_SIZE:-1400}"
PROBES="${PROBES:-3}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-2}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"   # unhealthy runs (minutes) before tier 1
TIER_GAP="${TIER_GAP:-2}"               # unhealthy runs between tiers 1 -> 2 -> 3
REBOOT_AFTER="${REBOOT_AFTER:-10}"      # unhealthy runs before tier 4 (reboot)
REBOOT_MAX_6H="${REBOOT_MAX_6H:-1}"
REBOOT_MAX_24H="${REBOOT_MAX_24H:-3}"
WIFI_CONN="${WIFI_CONN:-}"              # NM connection name; auto-detected if empty
WIFI_MODULES="${WIFI_MODULES:-brcmfmac_wcc brcmfmac}"  # unload order for tier 3
NM_WAIT="${NM_WAIT:-30}"
SETTLE_S="${SETTLE_S:-3}"
DRY_RUN="${DRY_RUN:-0}"
STATE_DIR="${STATE_DIR:-/var/lib/gateway-watchdog}"
LOG_FILE="${LOG_FILE:-/var/log/gateway-watchdog.log}"
LOCK_FILE="${LOCK_FILE:-/run/gateway-watchdog.lock}"

now() { echo "${GW_NOW:-$(date +%s)}"; }

# --- state ----------------------------------------------------------------
st_get() { # key default
  local v
  v=$(cat "$STATE_DIR/$1" 2>/dev/null) || v=""
  echo "${v:-$2}"
}
st_set() { printf '%s\n' "$2" > "$STATE_DIR/$1"; }
as_int() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

# --- logging --------------------------------------------------------------
# stdout goes to the journal (SyslogIdentifier=gateway-watchdog). Anything
# other than a routine OK also goes to LOG_FILE, so failures are easy to grep.
log() {
  local level="$1"; shift
  local line
  line="$(date -Is 2>/dev/null || date) $level: $*"
  echo "$level: $*"
  if [ "$level" != "OK" ]; then
    echo "$line" >> "$LOG_FILE" 2>/dev/null || true
  fi
}

# --- link facts (for logs and --status) ------------------------------------
link_summary() {
  local out signal rx tx bssid
  out=$(iw dev "$IFACE" link 2>/dev/null) || out=""
  if [ -z "$out" ] || printf '%s' "$out" | grep -q '^Not connected'; then
    echo "link=not-connected"
    return
  fi
  bssid=$(printf '%s\n' "$out" | awk '/^Connected to/ {print $3; exit}')
  signal=$(printf '%s\n' "$out" | awk -F': ' '/signal:/ {print $2; exit}')
  rx=$(printf '%s\n' "$out" | awk -F': ' '/rx bitrate:/ {print $2; exit}' | awk '{print $1" "$2}')
  tx=$(printf '%s\n' "$out" | awk -F': ' '/tx bitrate:/ {print $2; exit}' | awk '{print $1" "$2}')
  echo "bssid=${bssid:-?} signal=\"${signal:-?}\" rx=\"${rx:-?}\" tx=\"${tx:-?}\""
}

powersave_state() {
  iw dev "$IFACE" get power_save 2>/dev/null | awk -F': ' '{print $2; exit}'
}

# Belt and braces: the NM conf keeps powersave off across reboots, but if a
# driver reload or an NM quirk turns it back on, switch it off again.
enforce_powersave_off() {
  local ps
  ps=$(powersave_state)
  if [ "$ps" = "on" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      log WARN "power_save is on for $IFACE; DRY_RUN, would turn it off"
    else
      if iw dev "$IFACE" set power_save off 2>/dev/null; then
        log WARN "power_save was on for $IFACE; turned it off"
      else
        log WARN "power_save is on for $IFACE and could not be turned off"
      fi
    fi
  fi
}

# --- probing --------------------------------------------------------------
gateway() {
  local gw
  gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
  echo "${gw:-$GW_FALLBACK}"
}

# Echo how many of PROBES pings of the given payload size were answered.
probe() { # gw size
  local out
  out=$(ping -n -q -c "$PROBES" -i 0.3 -W "$PROBE_TIMEOUT" -s "$2" "$1" 2>/dev/null) || true
  printf '%s\n' "$out" | awk '/packets transmitted/ {for (i=1;i<=NF;i++) if ($(i+1) ~ /^received/) {print $i; exit}}' | grep -E '^[0-9]+$' || echo 0
}

# --- Wi-Fi connection helpers --------------------------------------------
wifi_conn() {
  if [ -n "$WIFI_CONN" ]; then echo "$WIFI_CONN"; return; fi
  local c
  # The active connection on IFACE, else the first saved Wi-Fi connection.
  c=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
        | awk -F: -v d="$IFACE" '$2==d {print $1; exit}')
  if [ -z "$c" ]; then
    c=$(nmcli -t -f NAME,TYPE connection show 2>/dev/null \
          | awk -F: '$2=="802-11-wireless" {print $1; exit}')
  fi
  echo "$c"
}

run() { # description, command...
  local desc="$1"; shift
  if [ "$DRY_RUN" = "1" ]; then
    log ACTION "DRY_RUN, would: $desc ($*)"
    return 0
  fi
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    log ACTION "$desc: ok"
    return 0
  fi
  log ACTION "$desc: failed (exit $rc)"
  return 1
}

reactivate() {
  local conn
  conn=$(wifi_conn)
  if [ -z "$conn" ]; then
    log WARN "no Wi-Fi connection found for $IFACE; trying nmcli device connect"
    run "nmcli device connect $IFACE" nmcli --wait "$NM_WAIT" device connect "$IFACE"
    return
  fi
  run "nmcli connection up '$conn'" nmcli --wait "$NM_WAIT" connection up "$conn" ifname "$IFACE"
}

tier1() {
  log ACTION "tier 1: re-activate the Wi-Fi connection"
  reactivate
}

tier2() {
  local conn
  conn=$(wifi_conn)
  log ACTION "tier 2: drop the BSSID pin for this boot, bounce $IFACE"
  if [ -n "$conn" ]; then
    # --temporary: in memory only. The saved profile (and its pin) comes back
    # at the next NM restart or reboot, so this can't silently rewrite config.
    run "unpin BSSID on '$conn' (temporary)" \
      nmcli connection modify --temporary "$conn" 802-11-wireless.bssid ""
    [ "$DRY_RUN" = "1" ] || st_set bssid_unpinned 1
  fi
  run "ip link set $IFACE down" ip link set "$IFACE" down
  [ "$DRY_RUN" = "1" ] || sleep "$SETTLE_S"
  run "ip link set $IFACE up" ip link set "$IFACE" up
  reactivate
}

tier3() {
  local m
  log ACTION "tier 3: reload the Wi-Fi driver ($WIFI_MODULES)"
  for m in $WIFI_MODULES; do
    if [ -d "/sys/module/$m" ] || [ "${GW_ASSUME_MODULES_LOADED:-0}" = "1" ]; then
      run "modprobe -r $m" modprobe -r "$m"
    fi
  done
  [ "$DRY_RUN" = "1" ] || sleep "$SETTLE_S"
  run "modprobe brcmfmac" modprobe brcmfmac
  [ "$DRY_RUN" = "1" ] || sleep "$SETTLE_S"
  reactivate
}

# Echo "n6 n24" for reboots in the last 6 h / 24 h, pruning older entries.
reboot_counts() {
  local t n6=0 n24=0 kept="" ts
  t=$(now)
  for ts in $(st_get reboots ""); do
    ts=$(as_int "$ts")
    if [ $((t - ts)) -lt 86400 ]; then
      n24=$((n24 + 1)); kept="${kept:+$kept }$ts"
      [ $((t - ts)) -lt 21600 ] && n6=$((n6 + 1))
    fi
  done
  st_set reboots "$kept"
  echo "$n6 $n24"
}

tier4() {
  local counts n6 n24 prev
  counts=$(reboot_counts); n6=${counts% *}; n24=${counts#* }
  if [ "$n6" -ge "$REBOOT_MAX_6H" ] || [ "$n24" -ge "$REBOOT_MAX_24H" ]; then
    log CAPPED "tier 4: reboot skipped, cap reached ($n6 in 6 h of max $REBOOT_MAX_6H, $n24 in 24 h of max $REBOOT_MAX_24H); restarting the non-reboot ladder"
    st_set fail_count $((FAIL_THRESHOLD - 1))
    return
  fi
  log ACTION "tier 4: reboot ($n6 in 6 h, $n24 in 24 h before this one)"
  if [ "$DRY_RUN" = "1" ]; then
    log ACTION "DRY_RUN, would: systemctl reboot"
    return
  fi
  prev=$(st_get reboots "")
  st_set reboots "${prev:+$prev }$(now)"
  # Reset first, so the next boot starts counting from zero instead of
  # rebooting again on its first check.
  st_set fail_count 0
  sync
  systemctl reboot
}

# --- --status -------------------------------------------------------------
status() {
  local result counts
  result=$(st_get last_result never)
  counts=$(reboot_counts 2>/dev/null || echo "0 0")
  printf '{"result":"%s","last_check":%s,"fail_count":%s,"last_action":"%s","last_action_at":%s,"bssid_unpinned":%s,"reboots_6h":%s,"reboots_24h":%s,"gateway":"%s","small_ok":"%s","large_ok":"%s","link":"%s","powersave":"%s"}\n' \
    "$result" "$(as_int "$(st_get last_check 0)")" "$(as_int "$(st_get fail_count 0)")" \
    "$(st_get last_action none)" "$(as_int "$(st_get last_action_at 0)")" \
    "$(as_int "$(st_get bssid_unpinned 0)")" "${counts% *}" "${counts#* }" \
    "$(st_get last_gateway "")" "$(st_get last_small "")" "$(st_get last_large "")" \
    "$(st_get last_link "" | sed 's/"/\\"/g')" "$(powersave_state || true)"
  case "$result" in
    healthy) return 0 ;;
    never) return 2 ;;
    *) return 1 ;;
  esac
}

# --- one check --------------------------------------------------------------
check() {
  local gw small large count link action=""
  gw=$(gateway)
  enforce_powersave_off
  small=$(probe "$gw" "$SMALL_SIZE")
  large=$(probe "$gw" "$LARGE_SIZE")
  link=$(link_summary)
  count=$(as_int "$(st_get fail_count 0)")
  st_set last_check "$(now)"
  st_set last_gateway "$gw"
  st_set last_small "$small/$PROBES"
  st_set last_large "$large/$PROBES"
  st_set last_link "$link"

  # Healthy only if at least one small AND one large probe came back.
  if [ "$small" -gt 0 ] && [ "$large" -gt 0 ]; then
    if [ "$count" -gt 0 ]; then
      log RECOVERED "$gw reachable again after $count failed checks (small $small/$PROBES, large $large/$PROBES) $link"
    else
      log OK "$gw small $small/$PROBES large $large/$PROBES $link"
    fi
    st_set fail_count 0
    st_set last_result healthy
    return 0
  fi

  count=$((count + 1))
  st_set fail_count "$count"
  st_set last_result unhealthy
  log FAIL "$gw small $small/$PROBES large $large/$PROBES (fail_count=$count) $link neigh=\"$(ip neigh show "$gw" 2>/dev/null | awk '{print $NF; exit}')\""

  if [ "$count" -ge "$REBOOT_AFTER" ]; then
    action=tier4
  elif [ "$count" -eq $((FAIL_THRESHOLD + 2 * TIER_GAP)) ]; then
    action=tier3
  elif [ "$count" -eq $((FAIL_THRESHOLD + TIER_GAP)) ]; then
    action=tier2
  elif [ "$count" -eq "$FAIL_THRESHOLD" ]; then
    action=tier1
  fi
  if [ -n "$action" ]; then
    st_set last_action "$action"
    st_set last_action_at "$(now)"
    "$action"
  fi
  return 1
}

main() {
  mkdir -p "$STATE_DIR"
  if [ "${1:-}" = "--status" ]; then
    status
    exit $?
  fi
  if [ -n "${1:-}" ]; then
    echo "usage: $0 [--status]" >&2
    exit 64
  fi
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    exit 0
  fi
  check
  # An unhealthy check is not a unit failure: always exit 0 so
  # `systemctl --failed` stays clean. Read the result from the log or --status.
  exit 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
