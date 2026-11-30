#!/usr/bin/env bats
# install-host-hardening.sh into a temp PREFIX with mocked systemctl/nmcli/iw.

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
  INST="$HERE/../install-host-hardening.sh"
  export PATH="$HERE/mocks:$PATH"
  export PREFIX="$BATS_TEST_TMPDIR/root"
  export CALLS="$BATS_TEST_TMPDIR/calls"
  : > "$CALLS"
}

@test "first run installs every file and enables the timer" {
  run "$INST"
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/usr/local/sbin/gateway-watchdog.sh" ]
  [ -f "$PREFIX/etc/systemd/system/gateway-watchdog.service" ]
  [ -f "$PREFIX/etc/systemd/system/gateway-watchdog.timer" ]
  [ -f "$PREFIX/etc/NetworkManager/conf.d/wifi-powersave-off.conf" ]
  [ -f "$PREFIX/etc/systemd/journald.conf.d/persistent.conf" ]
  [ -f "$PREFIX/etc/default/gateway-watchdog" ]
  grep -q "wifi.powersave = 2" "$PREFIX/etc/NetworkManager/conf.d/wifi-powersave-off.conf"
  grep -q "systemctl daemon-reload" "$CALLS"
  grep -q "systemctl enable --now gateway-watchdog.timer" "$CALLS"
  grep -q "nmcli general reload conf" "$CALLS"
  grep -q "nmcli connection modify netplan-wlan0-FastJAS 802-11-wireless.powersave 2" "$CALLS"
  grep -q "iw dev wlan0 set power_save off" "$CALLS"
}

@test "never bounces Wi-Fi or restarts NetworkManager" {
  "$INST"
  none "connection up|connection down|restart NetworkManager|link set|modprobe" "$CALLS"
}

@test "second run is a no-op: nothing replaced, no daemon-reload" {
  "$INST"
  : > "$CALLS"
  MOCK_PROFILE_PS=2 run "$INST"
  [ "$status" -eq 0 ]
  [[ "$output" != *"  + "* ]]
  none "daemon-reload" "$CALLS"
  none "connection modify" "$CALLS"
  none "reload conf" "$CALLS"
}

@test "keeps an existing /etc/default/gateway-watchdog" {
  mkdir -p "$PREFIX/etc/default"
  echo "FAIL_THRESHOLD=5" > "$PREFIX/etc/default/gateway-watchdog"
  "$INST"
  grep -qx "FAIL_THRESHOLD=5" "$PREFIX/etc/default/gateway-watchdog"
}

@test "DRY_RUN=1 is written to the defaults file" {
  DRY_RUN=1 "$INST"
  grep -qx "DRY_RUN=1" "$PREFIX/etc/default/gateway-watchdog"
}

@test "--uninstall removes the watchdog and the NM conf" {
  "$INST"
  : > "$CALLS"
  run "$INST" --uninstall
  [ "$status" -eq 0 ]
  [ ! -e "$PREFIX/usr/local/sbin/gateway-watchdog.sh" ]
  [ ! -e "$PREFIX/etc/systemd/system/gateway-watchdog.timer" ]
  [ ! -e "$PREFIX/etc/NetworkManager/conf.d/wifi-powersave-off.conf" ]
  grep -q "systemctl disable --now gateway-watchdog.timer" "$CALLS"
}
