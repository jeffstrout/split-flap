# Operations: split-flap wall Pi

Day-to-day checks and the outage runbook for the live display at
`splitflap.strout.us` (`192.168.0.17`): Raspberry Pi 4B, `brcmfmac43455`,
**Wi-Fi only** (one SSID, 2.4 GHz, pinned to one BSSID in its NetworkManager
profile).

## What runs where

| Layer | Updated by | Notes |
| --- | --- | --- |
| App container (`ghcr.io/jeffstrout/split-flap`) | Watchtower, on every push to `main` | `/api/health`, `/api/version` |
| Host units in `deploy/host/` (journald, NM powersave conf, gateway watchdog) | **By hand**: `sudo ./deploy/host/install-host-hardening.sh` | Watchtower never touches the host |

## Health checks

```bash
curl -s http://splitflap.strout.us/api/health          # app up; uptime = container uptime
ping -c 5 -s 56   192.168.0.17                         # small frames
ping -c 5 -s 1400 192.168.0.17                         # large frames: must also pass
ssh pi@192.168.0.17 'sudo /usr/local/sbin/gateway-watchdog.sh --status'
```

A small ping alone isn't enough. On 2026-11-30 small pings were answered
while 400+ byte pings were lost 100% and SSH hung at key exchange. Fleet
checks (Stalker) should test a large ping too, or read `--status`.

## Wi-Fi self-recovery (issue #101)

`gateway-watchdog.timer` runs every minute. Each run sends 3 × 56 B and
3 × 1400 B pings to the default gateway; it's healthy if at least one of each
comes back. Consecutive unhealthy minutes:

| Minute | Action |
| --- | --- |
| 3 | `nmcli connection up <profile>` (reassociate) |
| 5 | unpin the BSSID for this boot (`--temporary`), bounce `wlan0`, reassociate |
| 7 | reload `brcmfmac` (and `brcmfmac_wcc`) |
| 10 | reboot, at most 1 per 6 h and 3 per 24 h; past the cap, start over at minute 3 without rebooting |

Powersave is kept off by `/etc/NetworkManager/conf.d/wifi-powersave-off.conf`
plus the profile setting, and the watchdog switches it off again if it's ever
on.

Logs:

```bash
journalctl -t gateway-watchdog --since "-2h"          # every check (OK/FAIL) and every action
sudo cat /var/log/gateway-watchdog.log                # non-OK lines only
journalctl -b -1 -t gateway-watchdog                  # the boot before a watchdog reboot
```

Tune it in `/etc/default/gateway-watchdog` (`FAIL_THRESHOLD`, `TIER_GAP`,
`REBOOT_AFTER`, `REBOOT_MAX_6H`, `REBOOT_MAX_24H`, `LARGE_SIZE`, `DRY_RUN=1`),
then nothing to restart: the next run reads it.

## Outage runbook

1. **Board shows content but the host is unreachable.** Wait ~10 min: the
   watchdog should have stepped through tiers 1–3 and maybe rebooted.
2. **Still down after ~15 min.** Check whether only large frames fail
   (`ping -s 56` vs `ping -s 1400`). Either way, power-cycle with the Lutron
   switch (the backstop for hangs the watchdog can't fix).
3. **Once it's back,** pull the evidence before anything else:
   ```bash
   sudo /usr/local/sbin/gateway-watchdog.sh --status
   # whole journal, filtered (-k would limit it to the current boot)
   journalctl --since "<outage start>" --until "<back>" --no-pager \
     | grep -Ei 'brcmf|wlan0|cfg80211|deauth|disassoc|beacon|reason|dhcp|gateway-watchdog|state change'
   iw dev wlan0 link; iw dev wlan0 station dump | grep -E 'signal|bitrate|retries|failed'
   ```
4. If the logs show the pinned AP (BSSID) disappearing or moving channel,
   consider removing the pin from the saved profile (tier 2 only drops it
   until the next reboot).

## Installing or changing host units

Do it in a healthy SSH window (the installer never bounces Wi-Fi):

```bash
cd ~/split-flap && git pull
sudo ./deploy/host/install-host-hardening.sh            # idempotent
sudo /usr/local/sbin/gateway-watchdog.sh --status
```

Rollback: `sudo ./deploy/host/install-host-hardening.sh --uninstall`. Details
are in [deploy/host/README.md](../deploy/host/README.md).
