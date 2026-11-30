# Split-Flap Display

A retro split-flap display web application with real-time updates via WebSocket.

## Architecture

- **Client**: React + Vite (port 3000)
- **Server**: Node.js + Express + WebSocket (port 3001)
- **Deployment**: single Docker container (Raspberry Pi / self-hosted) or
  DigitalOcean App Platform
- **Font**: Google Fonts — Roboto Condensed 700 (loaded in `client/index.html`)

## Display Modes & Setup

The display runs in one of two user-facing modes, settable from the setup
screen or the API:

| Mode | `mode` |
|------|--------|
| Word Clock | `qlock` |
| Info Split Flap | `flip` |

There were three until the Arabic word clock and the `qlockLanguage` setting
were removed (#80); a mode is now just `mode`.

- In **Info Split Flap** mode the bottom row shows the day/month/date
  (left-justified) and the 24-hour `HH:MM:SS` time (right-justified),
  refreshing every 10 seconds with seconds shown on 10-second increments
  (`00, 10, 20, …`). It runs automatically while in flip mode; a
  custom `POST /api/message` shows until the next tick, and starting the legacy
  minute clock (`/api/clock/start`) takes over.
- The **top 7 rows** rotate through up to **6 pushable "screens"** (issue #48).
  External processes push content to a slot (`POST /api/screens/<1-6>`); the
  board cycles through only the slots that hold non-expired data, **15 seconds
  each**, ascending, looping. Pushed data **expires 15 minutes** after its last
  push (each push resets the timer) and drops out of the rotation. The bottom
  date/time line stays pinned. Pushes/expiries take effect at the next rotation
  tick. Screen content is transient and **not persisted** across restarts.
- **Display**: `/` — the live wall display (kiosk). On this LAN:
  **`http://splitflap.strout.us`** (`192.168.0.17`), on Wi-Fi only (one
  SSID; hardwiring isn't possible where it hangs).
- **Setup**: `/setup` (LAN: `http://splitflap.strout.us/setup`; local
  dev: `http://localhost:3000/setup`) — pick the mode,
  theme, and flip sound, and see a live, **view-only preview of all 6 screen
  slots** (with per-slot expiry countdown and Clear). Changes apply to all
  displays instantly via WebSocket and are persisted across restarts (see
  Persistence below).

## Running the Application

```bash
# Quick start (both services)
./start.sh

# Stop
./stop.sh

# Check status
./status.sh
```

### Manual Start

```bash
# Terminal 1 - Start server
cd server && npm install && npm start

# Terminal 2 - Start client
cd client && npm install && npm run dev
```

## Git Workflow

Branch protection is enforced — edits are blocked on the `main` branch.

```bash
# Always work on a feature branch
git checkout -b feature/my-change

# After changes, commit and push
git add <files>
git commit -m "Description of change"
git push -u origin feature/my-change

# Create PR via GitHub
gh pr create --title "My change" --body "Description"
```

## Deployment

There are two deployment paths: a **single Docker container** (Raspberry Pi /
self-hosted, recommended for a wall display) and **DigitalOcean App Platform**
(cloud, two components).

### Docker (single container — Raspberry Pi / self-hosted)

One container runs everything. The multi-stage `Dockerfile` builds the React
client (stage 1), then produces a slim runtime image where **Express serves the
static client, the REST API, and the WebSocket all on one port** (3001 inside
the container, mapped to host `80` by default). Recommended for an
HDMI-attached Pi display. Full guide: `README.md`.

The Pi **pulls a prebuilt multi-arch image from GHCR** and never builds from
source — CI builds it. The compose file also runs Watchtower for hands-off
auto-updates (issue #50).

```bash
cp .env.example .env                  # optional — defaults work as-is
docker compose pull && docker compose up -d   # pull image + run + Watchtower
# open http://splitflap.strout.us  (192.168.0.17) and /setup to configure
```

- **Single port**: the WebSocket shares the HTTP server (`new WebSocketServer({ server })`)
  and is path-agnostic, so the client's production URL `ws(s)://<host>/api`
  works unchanged on one port — no separate routing needed, no client change.
- **Static serving**: active only when `CLIENT_DIST` is set (the Dockerfile sets
  it to `/app/client/dist`); unset in local dev, where Vite serves the client on
  :3000. A SPA fallback serves `index.html` for non-`/api` GETs so `/setup`
  survives a refresh. (`server/src/index.js`)
- **Persistence**: state is written to `/data/.state.json` on the
  `split-flap-data` volume, surviving updates and reboots.
- **Build host**: build on a capable machine (Mac/CI), not on a Pi 3B+ (the Vite
  build is memory-hungry). The image is multi-arch (`arm64` + `amd64`).

Host hardening (persistent journal, Wi-Fi powersave off, tiered Wi-Fi
self-recovery watchdog) lives in `deploy/host/` and is the live path for
keeping the Wi-Fi-only wall Pi reachable (#98, #101). See
`deploy/host/README.md` and `docs/ops.md`. Watchtower doesn't install host
units: run `sudo ./deploy/host/install-host-hardening.sh` on the Pi after a
change there.

#### Auto-update (CI → GHCR → Pi)

- **CI publishes on every push to `main`** (`.github/workflows/docker-publish.yml`):
  Buildx builds `linux/arm64,linux/amd64` and pushes `ghcr.io/jeffstrout/split-flap`
  tags `:latest` and `:sha-<short>` using the built-in `GITHUB_TOKEN`. It passes
  `GIT_SHA`/`BUILD_TIME` build args so the image is self-describing.
- **The Pi auto-updates** via the `watchtower` service in `docker-compose.yml`:
  it polls GHCR every `WATCHTOWER_POLL_INTERVAL` seconds (~20 min default), and
  when `:latest` changes it pulls and recreates the container (label-scoped via
  `com.centurylinklabs.watchtower.enable`, with cleanup of old images). User
  state on the `split-flap-data` volume survives the swap.
- **Confirm / pin / rollback**: `GET /api/version` (and the line at the bottom of
  `/setup`) reports the running commit + build time. Pin a build with
  `IMAGE_TAG=sha-<short>` in `.env`, then `docker compose pull && up -d`.
- **Local builds** (devs, custom `FLIP_SPEED`): layer `docker-compose.build.yml`
  to build from source instead of pulling —
  `docker compose -f docker-compose.yml -f docker-compose.build.yml up -d --build split-flap`.
  CI bakes `FLIP_SPEED=5` and `FLIP_ANIMATE=false` into the published image, so
  changing the speed or turning the flip animation back on requires a local build.

### DigitalOcean App Platform

Configuration is in `.do/app.yaml`. Manual deploys only (`deploy_on_push: false`).

| Component | Type | Route | Source |
|-----------|------|-------|--------|
| `api` | Node.js service | `/api` | `server/` |
| `split-flap-frontend` | Static site | `/` | `client/dist/` |

```bash
# Deploy (requires doctl CLI)
doctl apps create-deployment <app-id>

# View logs
doctl apps logs <app-id> api --type run
```

### Environment Variables

| Variable | Where | Purpose |
|----------|-------|---------|
| `PORT` | Server | HTTP port (default: 3001) |
| `TZ` | Server/container | IANA timezone for the info-screen clock (e.g. `America/Chicago`). Defaults to UTC; `tzdata` is in the image |
| `ALLOWED_ORIGINS` | Server | CORS origins (default: localhost:3000,3001) |
| `DEFAULT_MODE` | Server | Boot mode `flip`\|`qlock` (default: `qlock`) |
| `PERSIST_FILE` | Server | State file path. On by default (`server/.state.json`); set to `off` to disable |
| `CLIENT_DIST` | Server | Path to the built client to serve on the same port. Unset = static serving off (dev). Set to `/app/client/dist` in the Docker image |
| `HOST_PORT` | Compose | Host port mapped to the container's 3001 (default: `80`, so the URL needs no port; used by `docker-compose.yml`) |
| `IMAGE_TAG` | Compose | GHCR image tag to run (default: `latest`). Pin to `sha-<short>` to freeze/rollback |
| `WATCHTOWER_POLL_INTERVAL` | Compose | Seconds between Watchtower update checks (default: `1200` ≈ 20 min) |
| `MQTT_HOST` | Server | Broker host. **Unset = MQTT entirely off** (no client, no error) |
| `MQTT_PORT` / `MQTT_USER` / `MQTT_PASS` | Server | Broker port (default `1883`) and optional credentials |
| `MQTT_BASE_TOPIC` | Server | Topic root and HA device identifier (default `split_flap`). Changing it orphans existing HA entities |
| `MQTT_DISCOVERY_PREFIX` | Server | HA discovery prefix (default `homeassistant`) |
| `APP_COMMIT` / `APP_BUILD_TIME` | Server (set by image) | Build provenance baked in by CI; surfaced via `GET /api/version` and `/api/health`. `APP_VERSION` optionally carries a release tag |
| `FLIP_SPEED` | Compose (build arg, local build only) | Flip-animation speed baked into the client: `1` = original, `5` = default/5x. Passed as `VITE_FLIP_SPEED` to the Vite build via `docker-compose.build.yml`; the published GHCR image bakes `5` |
| `FLIP_ANIMATE` | Compose (build arg, local build only) | Whether letters animate. `false` → instant updates (no flip/stagger/sound). Passed as `VITE_FLIP_ANIMATE`; the published GHCR image bakes `false` |

### WebSocket in Production

The client auto-detects the WebSocket URL:
- **Dev**: `ws://localhost:3001` (direct connection)
- **Production**: `wss://<host>/api` — routed through DO App Platform, or, in the
  single Docker container, handled directly by the path-agnostic WebSocket
  server on the same port. The same client URL works for both.

No configuration needed — derived from `window.location` at runtime.

## API Endpoints

### Messages

| Method | Endpoint | Description |
|--------|----------|-------------|
| `POST` | `/api/message` | Send message to board |
| `DELETE` | `/api/message` | Clear the board |
| `GET` | `/api/message` | Get current message |
| `GET` | `/api/status` | Check connection status |

### Rotating Screens (issue #48)

Up to 6 slots (`1`–`6`) rotate in the top 7 rows during flip mode; each slot's
data expires 15 minutes after its last push.

| Method | Endpoint | Description |
|--------|----------|-------------|
| `POST` | `/api/screens/:slot` | Push `{ lines, align }` to slot 1–6; resets its 15-min TTL |
| `GET` | `/api/screens` | All slots: content, `align`, `expiresAt`, `secondsRemaining` |
| `GET` | `/api/screens/:slot` | One slot's content + remaining TTL |
| `DELETE` | `/api/screens/:slot` | Clear one slot |
| `DELETE` | `/api/screens` | Clear all slots |

`lines` is an array of ≤ 7 strings (the bottom row is reserved for the
date/time line); each is uppercased and padded/truncated to 24 chars with the
same rules as `/api/message`. Example push from another machine (this LAN: `splitflap.strout.us` /
`192.168.0.17`):

```bash
curl -X POST http://splitflap.strout.us/api/screens/3 \
 -H 'Content-Type: application/json' \
 -d '{"lines":["SERVER A","CPU 42%","MEM 71%"],"align":"center"}'
```

### Clock

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/test` | Display current date/time (one-time) |
| `POST` | `/api/clock/start` | Start clock (updates every minute on the minute) |
| `POST` | `/api/clock/stop` | Stop the clock |

### Sound

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/sound` | Get current sound status |
| `POST` | `/api/sound/on` | Enable flip sound |
| `POST` | `/api/sound/off` | Disable flip sound |

Sound is **enabled by default**. The mechanical tick sound plays automatically when characters flip.

### Theme

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/theme` | Get current theme |
| `POST` | `/api/theme/dark` | Set dark theme (black background, white text) |
| `POST` | `/api/theme/light` | Set light theme (white background, black text) |

Theme is **dark by default**.

### Mode

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/mode` | Get current display mode |
| `POST` | `/api/mode/flip` | Switch all displays to the split-flap board |
| `POST` | `/api/mode/qlock` | Switch all displays to the QLOCKTWO word clock |

### Settings & health

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/settings` | Consolidated `{ mode, theme, soundEnabled }` (used by `/setup`) |
| `GET` | `/api/version` | Running build `{ version, commit, builtAt }` (baked in by CI; shown on `/setup`) |
| `GET` | `/api/health` | Liveness/readiness probe `{ status, uptime, connectedClients, mode, commit }` |

### Message Format

```json
{
  "lines": [
    "LINE 1",
    "LINE 2",
    "LINE 3"
  ]
}
```

Lines are uppercased and truncated/padded to 24 chars (max 8 rows). Pass `"align": "center"` to center each line; default is left-aligned.

## WebSocket Protocol

The server pushes state to all connected clients via WebSocket. Two message types:

### `message` — Board content

```json
{
  "type": "message",
  "data": {
    "lines": [
      "        HELLO WORLD     ",
      "                        ",
      "                        ",
      "                        ",
      "                        ",
      "                        ",
      "                        ",
      "                        "
    ]
  }
}
```

Each line is exactly 24 characters, padded with spaces. Always 8 lines.

### `settings` — Sound, theme, mode

```json
{
  "type": "settings",
  "data": {
    "soundEnabled": true,
    "theme": "dark",
    "mode": "qlock"
  }
}
```

Sent on connect and whenever sound, theme, or mode changes.

### `screens` — Rotating-screen slots (issue #48)

```json
{
  "type": "screens",
  "data": {
    "slots": [
      { "slot": 1, "lines": ["...24 chars...", "..."], "align": "left", "expiresAt": 1750000000000, "secondsRemaining": 842 },
      { "slot": 2, "lines": null, "align": "left", "expiresAt": null, "secondsRemaining": null }
    ]
  }
}
```

Always 6 slots. `lines: null` (and `expiresAt: null`) marks an empty slot;
populated slots carry their formatted 7-row content. Sent on connect and on every
slot push, clear, or expiry. The display board (`/`) ignores this type and keeps
rendering `message`; `/setup` uses it to render the live slot previews.

## Configuration

Board dimensions have a single source of truth: `server/src/config.js`
(`ROWS`, `COLS` = 8 x 24). The client imports it at build time via the Vite
`@board` alias (inlined into the bundle); CSS reads `--board-rows`/`--board-cols`
set from it in `main.jsx`. The QLOCKTWO letter matrix lives in
`client/src/qlock/lang/en.js`.

### Persistence

State (last message + mode/theme/sound) is persisted **on by default**
to `server/.state.json` and restored on boot, so the display returns in the mode
it was last set to. Override the path with `PERSIST_FILE=<path>`, or disable with
`PERSIST_FILE=off`. (`server/src/persistence.js`)

### Supported Characters

The flip animation cycles through this character set in order:

```
 ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.,!?-:'"/()@#$%&*+
```

(Space, then A-Z, 0-9, and punctuation.) Unsupported characters are displayed as spaces.

## Kiosk Mode

```bash
# macOS
open -a "Google Chrome" --args --kiosk http://localhost:3000

# Windows
chrome.exe --kiosk http://localhost:3000
```

## Key Files

### Client

- `client/index.html` - HTML shell, Google Fonts (Roboto Condensed 700)
- `client/vite.config.js` - Vite config with dev proxy (`/api` → localhost:3001)
- `client/src/main.jsx` - React entry point
- `client/src/App.jsx` - Path router (`/` display, `/setup` config)
- `client/src/Display.jsx` - Live display: WebSocket state + active-mode render
- `client/src/Setup.jsx` - Setup/config screen (mode, theme, sound) + live view-only previews of the 6 rotating-screen slots
- `client/src/components/QlockTwo.jsx` - QLOCKTWO word clock
- `client/src/components/Controls.jsx` - On-screen sound/theme controls
- `client/src/qlock/` - Word-clock matrix (`lang/en.js`) + `timeToWords.js`
- `client/src/components/FlipBoard.jsx` - Board container + audio synthesis
- `client/src/components/FlipRow.jsx` - Row of characters, maps text to FlipChar
- `client/src/components/FlipChar.jsx` - Individual character flip animation
- `client/src/components/flipTiming.js` - Flip animation timing (single source; speed via `VITE_FLIP_SPEED`, default 5x; `VITE_FLIP_ANIMATE=false` disables the animation for instant updates). Tiles flip the shortest direction through the character wheel (`FlipChar.jsx`)
- `client/src/hooks/useWebSocket.js` - Auto-reconnecting WebSocket hook. Takes
  `(url, onMessage)` and hands **every** frame to `onMessage` as it arrives.
  It deliberately does not expose a `lastMessage` state slot: the connect-time
  `message`/`settings`/`screens` frames are dispatched in one task, so React
  batching collapsed them and the display booted into the wrong mode (#88)
- `client/src/styles/flip.css` - Styling, dimensions, animations, theme support

### Server

- `server/src/index.js` - Express server, WebSocket setup, CORS, state, persistence wiring
- `server/src/routes/messages.js` - API endpoints (message, screens, clock, sound, theme, mode, language, settings, health) + flip-mode info screen & screen rotation
- `server/src/config.js` - Single source of truth for board dimensions
- `server/src/persistence.js` - State persistence (on by default)
- `server/src/mqtt.js` - MQTT state + HA discovery + Last Will (off unless `MQTT_HOST` is set)

### Config & DevOps

- `README.md` - Project overview + Docker / Raspberry Pi quick start
- `PI-SETUP.md` - Fresh-OS Raspberry Pi runbook (3B+/4B/5; Docker, kiosk autostart, per-model GPU flags)
- `Dockerfile` - Multi-stage single-container build (client build → slim runtime)
- `docker-compose.yml` - One service, `restart: unless-stopped`, `/data` volume
- `.dockerignore` - Keeps host `node_modules`/`dist`/state out of the image
- `.env.example` - Optional Docker config overrides (copy to `.env`)
- `.do/app.yaml` - DigitalOcean App Platform deployment spec
- `.gitignore` - Git ignore rules (node_modules, dist, logs, .env, IDE files)
- `.mcp.json` - GitHub MCP server config for Claude Code
- `start.sh` / `stop.sh` / `status.sh` - Local development scripts
- `KIOSK.md` - Wall-mounted kiosk / HDMI display setup (incl. Pi Chromium flags)

## Claude Code

### Slash Commands

| Command | Description |
|---------|-------------|
| `/deploy` | Deploy main branch to DigitalOcean with pre-flight checks |
| `/onboard` | Deep exploration of a task before implementation |
| `/ticket` | End-to-end GitHub Issue workflow (read → branch → implement → PR) |
| `/pr-review` | Review a PR against project standards |

### Agents

| Agent | Model | Description |
|-------|-------|-------------|
| `code-reviewer` | opus | Review checklist for Node/Express, React, CSS, WebSocket |
| `github-workflow` | sonnet | Branch naming, commit format, PR conventions |

### Skills

| Skill | Description |
|-------|-------------|
| `express-websocket-server` | Server route patterns, WebSocket broadcasting, state management |
| `react-flipboard-client` | Component hierarchy, flip animation, audio synthesis, theming |

### GitHub Integration

- **PR review workflow**: `.github/workflows/pr-claude-code-review.yml` — auto-reviews PRs using Claude (requires a working `ANTHROPIC_API_KEY` repo secret). **Advisory, not a gate**: the step is `continue-on-error: true`, so a broken reviewer cannot fail a PR whose tests pass. `Tests` is the gate. Currently broken — see #74
- **Issue template**: `.github/ISSUE_TEMPLATE/ai-task.yml` — structured template for AI tasks
- **Labels**: `ai-ready`, `ai-in-progress`, `ai-review`, `ai-failed`, `needs-clarification`
- **Briefing doc**: `.claude/docs/autonomous-workflow-briefing.md`

### Branch Protection

Edits on `main` are blocked by a PreToolUse hook. Always work on a feature branch.

## TODO

### Infrastructure (before first deploy)
- [ ] Create DigitalOcean app: `doctl apps create --spec .do/app.yaml`
- [ ] Record the app ID in `.do/app.yaml` and `/deploy` command
- [ ] Record the production URL in `/deploy` command health check
- [ ] Verify WebSocket works through DO App Platform routing (`wss://<host>/api`)
- [ ] Test full deploy cycle: push to main → `/deploy` → verify in browser

### Code Quality
- [x] Add input validation for message lines (check array element types, length limits)
- [ ] Add exponential backoff to WebSocket reconnect (currently retries every 3s forever)
- [x] Extract shared ROWS/COLS constants (now `server/src/config.js` + `@board` alias)
- [x] Add `React.memo` to FlipChar to prevent unnecessary re-renders

### Features
- [x] Add UI controls for sound/theme toggle (`Controls.jsx`, plus `/setup`)
- [x] Add a health/status endpoint (`GET /api/health`) for deployment monitoring
- [x] Message + settings persistence (`server/src/persistence.js`, on by default)

### DevOps
- [x] Set up GitHub Actions for automated PR review (`pr-claude-code-review.yml`)
- [x] Add GitHub Issue templates (`ai-task.yml`)
- [x] Add GitHub labels (`ai-ready`, `ai-in-progress`, `ai-review`, `ai-failed`, `needs-clarification`)
- [ ] **Replace** the `ANTHROPIC_API_KEY` repo secret — it exists (added 2026-02-13) but the
      review call is rejected before it runs: one turn, `$0` spent, `is_error: true`, 0.35s
      after init. Expired, revoked, out of credit, or no access to the model the action
      defaults to. Adding the secret is *not* the fix; it is already there (#74)
- [ ] Test `start.sh` / `stop.sh` / `status.sh` on a clean machine
