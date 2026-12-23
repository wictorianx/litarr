# litarr — AGENTS.md

Agent-facing working guide for the litarr engine core. If you're here to modify litarr, read this first.

## What litarr is

Thin, modular, distributed add-on engine. The core does **not** do the actual work — it handles config, scheduling/triggers, routing, health checks, and auth/secrets, then routes jobs to swappable add-ons.

Add-ons are separate repositories. The example add-on is `wictorianx/tg_upload_stream` (C MTProto Telegram uploader). Litarr does not bundle add-on binaries.

## Repo layout

```
litarr/
├── scripts/
│   ├── discover.sh       # Kick streamer discovery → queues VOD URLs (calls kick_discover add-on)
│   ├── download_one.sh   # Claim + download one queued VOD via yt-dlp
│   ├── upload_one.sh     # Chunk + upload via an add-on binary (tg_upload_stream)
│   ├── notify.sh         # Send Telegram text notification via telegram_notify add-on
│   └── cleanup.sh        # Prune orphan chunks, rotate logs
├── extensions/
│   ├── kick_discover.sh   # Kick VOD discovery add-on (JSONL to stdout)
│   ├── telegram_notify.sh # Telegram text notification add-on (Bot API)
│   ├── node_api.sh        # Starts per-node HTTP control endpoint (Tailscale reachable)
│   └── node_api.py        # Python HTTP server: /state/*, /command/* endpoints
├── webui/                 # Browser dashboard: multi-node overview, Telegram monitoring, per-item download buttons
│   ├── index.html
│   ├── app.js
│   └── style.css
├── distributed/
│   ├── heartbeat.sh      # Leader writes heartbeat (cron on orchestrator)
│   ├── elect_leader.sh   # Workers elect leader by priority + HTTP reachability over Tailscale
│   ├── sync_state.sh     # Rsync state files from leader (DB backup/replication)
│   └── claim_task.sh     # Worker claims next task from orchestrator via HTTP over Tailscale
├── config.sh             # Runtime config (gitignored — never committed)
├── orchestrator/         # assign.sh, discover.sh, report.sh (distributed task mgmt)
├── README.md             # Human-facing engine docs
├── progress.md           # Project state / next steps
├── DESIGN.md             # Locked-in architectural decisions
└── AGENTS.md             # this file
```

## Conventions

- **No resident processes.** Cron calls scripts; each runs once and exits. Use `flock` on every script to prevent overlapping runs.
- **Atomic state changes.** Write to a temp file, then `mv` into place. Never append directly to shared state files without a lock.
- **Plain-text state only.** `queue.txt`, `done.log`, `fail.log`, `manifest.jsonl` — no SQLite, no web UI.
- **Secrets never committed.** `config.sh` is gitignored. Populate it locally with `TG_CHAT_ID`, `TELEGRAM_API_ID`, `TELEGRAM_API_HASH`.
- **Fail containment.** If a script or add-on fails, only that job fails. Log to `fail.log`, leave the item in queue for retry.

## Distributed conventions

- **No central database.** Every node keeps a local copy of the plain-text state files (`manifest.jsonl`, `done.log`, `fail.log`, `queue.txt`). The leader replicates them to followers via `distributed/sync_state.sh` (rsync over Tailscale). This is the "DB backup" — if the orchestrator dies, any worker has the full state.
- **Leader election.** `distributed/elect_leader.sh` picks the responsive node with the lowest `NODE_PRIORITY_*` from `config.sh`. All nodes compute the same leader because they share the same config. No daemon, no consensus algorithm — just priority + HTTP reachability over Tailscale.
- **Heartbeat.** The leader touches `.locks/leader.heartbeat` via `distributed/heartbeat.sh` (cron). Workers treat a stale heartbeat (> `HEARTBEAT_STALE_MIN`) as "leader dead" and re-elect.
- **Task claiming.** Workers call `distributed/claim_task.sh`, which POSTs to the orchestrator's `node_api` `/command/claim_task` endpoint over Tailscale HTTP (no SSH).
- **Any DB.** The "database" is just files. Point `MANIFEST`, `DONE_LOG`, `FAIL_LOG`, `QUEUE_FILE` at any paths in `config.sh` and the same scripts work. Swap the storage backend by changing config, not code.

## How add-ons integrate

Litarr resolves add-ons via its lightweight registry (directory scan or YAML/JSON manifest). An add-on is invoked with a structured payload and reports back exit status + small metadata.

Example: `tg_upload_stream` is called by `scripts/upload_one.sh`:
```bash
cat "$part_file" | "$TG_UPLOAD" -c "$TG_CHAT_ID" --caption "..."
```
It streams from stdin, prints `message_id` to stdout, exits non-zero on failure.

Add-on binaries live at `bin/<name>` (gitignored). Download from the add-on's own repo releases — not bundled with litarr.

### In-tree extensions

Litarr also includes two lightweight add-ons directly in `extensions/` (these are scripts, not compiled binaries — they can be moved to their own repos later):

- **`extensions/kick_discover.sh`** — Kick VOD discovery. Args: streamer names (or uses `$STREAMERS`). Output: JSONL `{id, url, state, source, streamer, discovered_at}` per line. Called by `scripts/discover.sh`.
- **`extensions/telegram_notify.sh`** — Telegram text notification. Args: message text (or stdin). Output: JSON `{"ok":true,...}` from Bot API `sendMessage`. Needs `TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID`. Called by `scripts/notify.sh`.

Both follow the same contract: structured JSON on stdout, non-zero exit on failure, errors logged to stderr.

## Common commands

```bash
# Source config
source config.sh

# Discover new VODs (cron-ready)
./scripts/discover.sh

# Download one queued VOD
./scripts/download_one.sh

# Upload one downloaded VOD (requires tg_upload_stream at bin/tg_upload_stream)
./scripts/upload_one.sh

# Send a Telegram notification (requires TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID)
./scripts/notify.sh "Upload complete: vod=abc123"

# Daily cleanup
./scripts/cleanup.sh

# --- Distributed ------------------------------------------------------------
# Leader: write heartbeat (cron every few minutes)
./distributed/heartbeat.sh

# Any node: elect the current leader
./distributed/elect_leader.sh

# Any node: sync state files from the leader (DB replication)
./distributed/sync_state.sh

# Worker: claim next task from the orchestrator (over Tailscale HTTP)
./distributed/claim_task.sh

# Start per-node HTTP API (runs on each client, webui talks to this)
./extensions/node_api.sh

# Open webui (serve webui/ with any static server, e.g. python3 -m http.server 3000)
# Then open http://<tailscale-ip>:3000 and add node IPs
```

## Building/testing add-ons

Add-ons are separate repos. To work on `tg_upload_stream`:

```bash
git clone git@github.com:wictorianx/tg_upload_stream.git
cd tg_upload_stream
gcc -O2 -Wall -o bin/tg_upload_stream c/tg_upload_stream.c -lcrypto
```

Then copy the binary to litarr's `bin/` (or point `TG_UPLOAD` in `config.sh` at it).

## What NOT to do in this repo

- Don't add SQLite, Flask, or any daemon.
- Don't commit `config.sh`, logs, `*.session`, or `bin/`.
- Don't bundle add-on binaries or source. Keep them in their own repos.
- Don't add automatic chunk reassembly (out of scope v1).

## Related

- `wictorianx/tg_upload_stream` — example add-on repo
- `KickArr/` — v1 Python service (different stack, reference only)
- `kickarr/` — v1 bash spec (reference only)
