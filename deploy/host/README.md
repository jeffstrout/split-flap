# Host hardening (Raspberry Pi)

The live wall display (`splitflap.strout.us`, `192.168.0.17`, Pi 4B with
`brcmfmac43455`) is **Wi-Fi only**. Hardwiring it is not possible where it
hangs, so these units are the live path for keeping it reachable, not a
leftover. (Docs from #99/#100 called it Ethernet; that was wrong. See #101.)

Its known failure is a `brcmfmac` soft wedge: the radio stays associated,
NetworkManager sees no disconnect, Docker and the HDMI kiosk keep running, but
the LAN can't reach the host. It can be total (no ping, ARP incomplete; Nov 29,
2026, about 12 h) or partial: on Nov 30, 2026, 56-byte pings were answered while
pings of 400+ bytes were lost 100% and SSH stalled at key exchange.

| Piece | What it does |
| --- | --- |
| Persistent `journald` | Keeps logs across reboots (`SystemMaxUse=200M`) |
| Wi-Fi powersave off | `/etc/NetworkManager/conf.d/wifi-powersave-off.conf` (`wifi.powersave = 2`), the same setting on every saved Wi-Fi profile, and `iw ... set power_save off` now. The watchdog re-applies it if it ever comes back on |
| Gateway watchdog | Every minute: 3 small (56 B) and 3 large (1400 B) pings to the default gateway. Healthy only if at least one of **each** comes back. Recovers in tiers (below) |

## Recovery tiers

Counted in consecutive unhealthy checks (one per minute). All thresholds are
settable in `/etc/default/gateway-watchdog`.

| Check # | Tier | Action |
| --- | --- | --- |
| 3 (`FAIL_THRESHOLD`) | 1 | `nmcli connection up <wifi profile>`: forces a reassociation |
| 5 (`+TIER_GAP`) | 2 | Drop the BSSID pin **for this boot** (`nmcli connection modify --temporary ... 802-11-wireless.bssid ""`), so it can join any FastJAS AP; bounce `wlan0`; re-activate. The saved profile keeps its pin and gets it back at the next NM restart or reboot |
| 7 (`+2×TIER_GAP`) | 3 | Reload the driver and firmware (`modprobe -r brcmfmac_wcc brcmfmac; modprobe brcmfmac`), re-activate |
| 10 (`REBOOT_AFTER`) | 4 | Reboot, capped at **1 per 6 h and 3 per 24 h**. Past the cap it logs `CAPPED` and starts again at tier 1 (no reboot) |

The count resets on the first healthy check (logged as `RECOVERED`), and is
reset to 0 just before a reboot so a fresh boot doesn't reboot again at once.
The Lutron switch module is the last-resort power cycle for a hang this can't
fix (kernel or SoC lockup).

## Install or update (on the Pi)

Watchtower updates the app container only; it **won't install host units**.
After a change here, run this by hand on the Pi from a checkout of this repo
(or a copy of `deploy/host/`), during a healthy SSH window:

```bash
sudo ./deploy/host/install-host-hardening.sh
```

It's idempotent: unchanged files are left alone and nothing is restarted
without a reason. It never bounces Wi-Fi or restarts NetworkManager, so it's
safe over SSH. To try the watchdog without letting it act:

```bash
sudo DRY_RUN=1 ./deploy/host/install-host-hardening.sh   # writes DRY_RUN=1 to /etc/default/gateway-watchdog
# later, to arm it: remove the DRY_RUN line from /etc/default/gateway-watchdog
```

## Verify

```bash
systemctl list-timers gateway-watchdog.timer
sudo /usr/local/sbin/gateway-watchdog.sh --status     # JSON; exit 0 healthy, 1 unhealthy, 2 never run
journalctl -t gateway-watchdog --since today          # one line per check, plus actions
sudo tail /var/log/gateway-watchdog.log               # only non-OK lines (FAIL / ACTION / RECOVERED / CAPPED)
iw dev wlan0 get power_save                           # Power save: off
cat /etc/NetworkManager/conf.d/wifi-powersave-off.conf
journalctl --list-boots                               # previous boots appear after a reboot
```

`--status` fields: `result`, `fail_count`, `last_action` (`tier1`..`tier4`),
`last_action_at`, `bssid_unpinned`, `reboots_6h`, `reboots_24h`, `small_ok` and
`large_ok` (answered/sent), `link` (BSSID, signal, rx/tx bitrate) and
`powersave`.

## Tests

`deploy/host/tests/` holds bats tests that run both scripts against mocked
`ping`, `nmcli`, `iw`, `ip`, `modprobe` and `systemctl`. CI runs them with
shellcheck (`.github/workflows/host-scripts.yml`). Locally:

```bash
shellcheck deploy/host/*.sh deploy/host/tests/mocks/*
bats deploy/host/tests
```

## Rollback

```bash
sudo ./deploy/host/install-host-hardening.sh --uninstall   # removes the watchdog units/script and the NM conf
sudo systemctl reload NetworkManager                       # optional
```

It keeps the persistent journal, `/etc/default/gateway-watchdog`, the state in
`/var/lib/gateway-watchdog` and the log. The Wi-Fi profiles keep
`802-11-wireless.powersave 2` (off), which is harmless. To go back to the
original #98 reboot-only watchdog, check out `8f51cc9` and run its installer.
