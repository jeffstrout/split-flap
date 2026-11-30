#!/usr/bin/env bats
# Decision-logic tests for gateway-watchdog.sh (issue #101).
# Every system command (ping, nmcli, iw, ip, modprobe, systemctl) is mocked
# from tests/mocks; each mock appends its argv to $CALLS.

# `! cmd` never fails a bats test (bash skips errexit for negated commands),
# so negative assertions go through this.
none() { # pattern file
  if grep -qE -- "$1" "$2"; then
    echo "unexpected match for /$1/ in $2:"; grep -E -- "$1" "$2"
    return 1
  fi
}

setup() {
  HERE="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  WD="$HERE/../gateway-watchdog.sh"
  export PATH="$HERE/mocks:$PATH"
  export STATE_DIR="$BATS_TEST_TMPDIR/state"
  export LOG_FILE="$BATS_TEST_TMPDIR/watchdog.log"
  export LOCK_FILE="$BATS_TEST_TMPDIR/lock"
  export CALLS="$BATS_TEST_TMPDIR/calls"
  export SETTLE_S=0
  export GW_ASSUME_MODULES_LOADED=1
  export GW_NOW=1800000000
  : > "$CALLS"
}

state() { cat "$STATE_DIR/$1"; }
calls() { cat "$CALLS"; }
# run N checks, all with the current mock settings
checks() { local i; for ((i = 0; i < $1; i++)); do "$WD"; done; }

@test "healthy check keeps fail_count 0 and takes no action" {
  run "$WD"
  [ "$status" -eq 0 ]
  [ "$(state fail_count)" = 0 ]
  [ "$(state last_result)" = healthy ]
  none "connection up|modprobe|reboot|link set" "$CALLS"
}

@test "sends both a small and a large probe to the default gateway" {
  "$WD"
  grep -q -- "-s 56 192.168.0.1" "$CALLS"
  grep -q -- "-s 1400 192.168.0.1" "$CALLS"
}

@test "large-frame loss alone is unhealthy (the 2026-11-30 failure mode)" {
  MOCK_SMALL=3 MOCK_LARGE=0 "$WD"
  [ "$(state fail_count)" = 1 ]
  [ "$(state last_result)" = unhealthy ]
  grep -q "FAIL: 192.168.0.1 small 3/3 large 0/3" "$LOG_FILE"
}

@test "small-frame loss alone is unhealthy" {
  MOCK_SMALL=0 MOCK_LARGE=3 "$WD"
  [ "$(state fail_count)" = 1 ]
}

@test "partial loss (one probe of each size answered) counts as healthy" {
  MOCK_SMALL=1 MOCK_LARGE=1 "$WD"
  [ "$(state fail_count)" = 0 ]
}

@test "logs signal and bitrate with a failure" {
  MOCK_LARGE=0 "$WD"
  grep -q 'signal="-67 dBm" rx="1.0 MBit/s" tx="6.5 MBit/s"' "$LOG_FILE"
}

@test "no action before FAIL_THRESHOLD" {
  export MOCK_LARGE=0
  checks 2
  none "connection up|modprobe|reboot|link set" "$CALLS"
}

@test "tier 1 at the 3rd failure: re-activate the Wi-Fi connection" {
  export MOCK_LARGE=0
  checks 3
  grep -q "nmcli --wait 30 connection up netplan-wlan0-FastJAS ifname wlan0" "$CALLS"
  none "modprobe|reboot|link set|bssid" "$CALLS"
  [ "$(state last_action)" = tier1 ]
}

@test "tier 2 at the 5th failure: temporary BSSID unpin + wlan0 bounce" {
  export MOCK_LARGE=0
  checks 4
  : > "$CALLS"
  "$WD"
  grep -q "nmcli connection modify --temporary netplan-wlan0-FastJAS 802-11-wireless.bssid" "$CALLS"
  grep -q "ip link set wlan0 down" "$CALLS"
  grep -q "ip link set wlan0 up" "$CALLS"
  grep -q "connection up netplan-wlan0-FastJAS" "$CALLS"
  [ "$(state bssid_unpinned)" = 1 ]
}

@test "tier 3 at the 7th failure: reload brcmfmac" {
  export MOCK_LARGE=0
  checks 6
  : > "$CALLS"
  "$WD"
  grep -q "modprobe -r brcmfmac_wcc" "$CALLS"
  grep -q "modprobe -r brcmfmac$" "$CALLS"
  grep -q "^modprobe brcmfmac$" "$CALLS"
  grep -q "connection up netplan-wlan0-FastJAS" "$CALLS"
  none "reboot" "$CALLS"
}

@test "no repeated actions between tiers" {
  export MOCK_LARGE=0
  checks 9
  [ "$(grep -c 'connection up' "$CALLS")" -eq 3 ]
  [ "$(grep -c '^modprobe brcmfmac$' "$CALLS")" -eq 1 ]
  none reboot "$CALLS"
}

@test "tier 4 at the 10th failure: reboot, and reset the count first" {
  export MOCK_LARGE=0
  checks 10
  grep -q "systemctl reboot" "$CALLS"
  [ "$(state fail_count)" = 0 ]
  [ "$(state reboots)" = "$GW_NOW" ]
}

@test "reboot cap: at most 1 per 6 h, then restart the non-reboot ladder" {
  export MOCK_LARGE=0
  mkdir -p "$STATE_DIR"
  echo $((GW_NOW - 3600)) > "$STATE_DIR/reboots"
  echo 9 > "$STATE_DIR/fail_count"
  "$WD"
  none "systemctl reboot" "$CALLS"
  grep -q "CAPPED" "$LOG_FILE"
  [ "$(state fail_count)" = 2 ]
  : > "$CALLS"
  "$WD"   # next failure is tier 1 again
  grep -q "connection up" "$CALLS"
}

@test "reboot cap: at most 3 per 24 h" {
  export MOCK_LARGE=0
  mkdir -p "$STATE_DIR"
  echo "$((GW_NOW - 80000)) $((GW_NOW - 60000)) $((GW_NOW - 30000))" > "$STATE_DIR/reboots"
  echo 9 > "$STATE_DIR/fail_count"
  "$WD"
  none "systemctl reboot" "$CALLS"
  grep -q "CAPPED.*3 in 24 h" "$LOG_FILE"
}

@test "reboots older than 24 h are pruned and don't count" {
  export MOCK_LARGE=0
  mkdir -p "$STATE_DIR"
  echo "$((GW_NOW - 90000)) $((GW_NOW - 86401))" > "$STATE_DIR/reboots"
  echo 9 > "$STATE_DIR/fail_count"
  "$WD"
  grep -q "systemctl reboot" "$CALLS"
  [ "$(state reboots)" = "$GW_NOW" ]
}

@test "recovery logs RECOVERED and resets the count" {
  MOCK_LARGE=0 checks 4
  "$WD"
  [ "$(state fail_count)" = 0 ]
  grep -q "RECOVERED: 192.168.0.1 reachable again after 4 failed checks" "$LOG_FILE"
}

@test "DRY_RUN walks the whole ladder without touching anything" {
  export MOCK_LARGE=0 DRY_RUN=1
  checks 10
  none "connection up|connection modify|modprobe|systemctl|link set" "$CALLS"
  [ "$(grep -c 'DRY_RUN, would' "$LOG_FILE")" -ge 5 ]
  grep -q "would: systemctl reboot" "$LOG_FILE"
}

@test "turns power_save off if it is on" {
  MOCK_PS=on "$WD"
  grep -q "iw dev wlan0 set power_save off" "$CALLS"
  grep -q "power_save was on" "$LOG_FILE"
}

@test "leaves power_save alone when already off" {
  "$WD"
  none "set power_save" "$CALLS"
}

@test "falls back to GW_FALLBACK when there is no default route" {
  MOCK_NO_ROUTE=1 GW_FALLBACK=192.168.0.254 "$WD"
  grep -q -- "-s 56 192.168.0.254" "$CALLS"
}

@test "finds the saved Wi-Fi profile when nothing is active" {
  export MOCK_LARGE=0 MOCK_ACTIVE=""
  checks 3
  grep -q "connection up netplan-wlan0-FastJAS ifname wlan0" "$CALLS"
}

@test "--status: exit 2 before any check" {
  run "$WD" --status
  [ "$status" -eq 2 ]
  [[ "$output" == *'"result":"never"'* ]]
}

@test "--status: JSON for a healthy and an unhealthy state" {
  "$WD"
  run "$WD" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'"result":"healthy"'* ]]
  [[ "$output" == *'"large_ok":"3/3"'* ]]
  MOCK_LARGE=0 "$WD"
  run "$WD" --status
  [ "$status" -eq 1 ]
  [[ "$output" == *'"fail_count":1'* ]]
  if command -v python3 >/dev/null; then
    echo "$output" | python3 -m json.tool >/dev/null
  fi
}

@test "--status never probes or acts" {
  "$WD" --status || true
  none "^ping|connection up|modprobe|systemctl" "$CALLS"
}

@test "rejects unknown arguments" {
  run "$WD" --bogus
  [ "$status" -eq 64 ]
}
