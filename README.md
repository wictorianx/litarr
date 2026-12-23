# litarr

Thin, modular, distributed add-on engine. Litarr core doesn't do the actual work itself — it handles config, scheduling/triggers, routing, health checks, and auth/secrets, then routes jobs to swappable, self-contained add-ons running locally or across separate nodes (e.g. a Pi cluster over Tailscale).

## Design

| Concept | What it means in Litarr |
|---------|------------------------|
| Thin core (host) | Only config, scheduling, routing, health checks, auth/secrets. Near-zero memory/CPU on low-power hardware. |
| Modular add-ons | Each capability (discovery, upload, notifier) is a standalone unit speaking a tiny contract (stdin/stdout JSON, HTTP, or Unix socket). Drop, swap, or rewrite one add-on without touching the core. |
| Distributed workers | Add-ons don't have to live on the same machine as the core. Any node that can register or accept requests over the network acts as a worker. |

## Core architecture & flow

1. **Trigger / ingress** — cron tick, webhook, CLI call, or node_api HTTP request hits the Litarr core.
2. **Add-on resolution** — core checks its lightweight registry (directory scan or YAML/JSON manifest) to find which add-on handles the task and where it lives.
3. **Dispatch** — core sends a structured payload to the add-on (local spawn, HTTP, or Tailscale).
4. **Stateless execution & streaming** — add-ons stream data source-to-destination (no large temp files on SD card) and report back exit status + small metadata.
5. **Failure containment** — if an add-on crashes or a node goes offline, only that job fails/retries; the core and other add-ons keep running.

## What's in the tree

| Path | Purpose |
|------|---------|
| `scripts/discover.sh` | Kick streamer discovery → queues VOD URLs (priority sorted, live-skip) |
| `scripts/download_one.sh` | Claims one URL from queue, downloads via yt-dlp |
| `scripts/upload_one.sh` | Priority-ordered upload with retry token bucket, parts resume, 30-day expiry |
| `scripts/notify.sh` | Send Telegram text notification via telegram_notify add-on |
| `scripts/cleanup.sh` | Prunes orphan chunks, rotates logs |
| `config.sh` | Runtime config (not committed — see `config.example.sh`) |
| `config.example.sh` | Copy to `config.sh`, fill in secrets |
| `extensions/kick_discover.sh` | Kick VOD discovery add-on (JSONL to stdout) |
| `extensions/telegram_notify.sh` | Telegram text notification add-on (Bot API) |
| `extensions/node_api.py` | Per-node HTTP control endpoint (Tailscale): `/state/*`, `/command/*` |
| `extensions/node_api.sh` | Starts node_api |
| `webui/` | Browser dashboard: multi-node overview, Telegram monitoring, per-item actions |
| `distributed/heartbeat.sh` | Leader writes heartbeat (cron on orchestrator) |
| `distributed/elect_leader.sh` | Workers elect leader by priority + HTTP reachability over Tailscale |
| `distributed/sync_state.sh` | Rsync state files from leader (DB backup/replication) |
| `distributed/claim_task.sh` | Worker claims next task from orchestrator via Tailscale HTTP |
| `orchestrator/` | KickArr orchestration (assign, discover, report) |

## Add-ons

Litarr itself ships no add-on binaries. Add-ons are separate repositories. Example:

- **[wictorianx/tg_upload_stream](https://github.com/wictorianx/tg_upload_stream)** — C MTProto Telegram uploader add-on. Streams stdin to Telegram, prints `message_id`. Consumed by `scripts/upload_one.sh`.

## Manifest schema (JSONL)

Each line in `manifest.jsonl` is one VOD task:

```json
{
  "id": "<vod_id>",
  "url": "<signed_kick_url>",
  "state": "queued|claimed|uploading|uploaded|failed|purged",
  "streamer": "<kick_streamer>",
  "priority": 50,
  "retry_count": 0,
  "retry_tokens": 5,
  "last_attempt": null,
  "tokens_reset_at": "2026-12-23T18:00:00Z",
  "parts": [{"index": 0, "size": 0, "message_id": 97, "uploaded_at": "..."}],
  "created_at": "2026-12-23T18:00:00Z",
  "updated_at": "2026-12-23T18:00:00Z",
  "expires_at": "2027-01-22T18:00:00Z"
}
```

## Quick start

```bash
# Configure
cp config.example.sh config.sh
# Edit config.sh: TG_CHAT_ID, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, STREAMERS, etc.

# Source config
source config.sh

# Discover Kick VODs (priority sorted, live streams skipped)
./scripts/discover.sh

# Upload highest-priority queued VOD (streams direct Kick→Telegram, no disk)
./scripts/upload_one.sh

# Recover orphaned claimed tasks (worker died mid-upload)
curl -s -X POST http://<leader>:8080/command/recover

# Purge expired tasks (>30 days)
curl -s -X POST http://<leader>:8080/command/purge

# Cleanup
./scripts/cleanup.sh
```

## Distributed (Tailscale-first)

- **No central database.** Every node keeps a local copy of plain-text state files. Leader replicates via `distributed/sync_state.sh`.
- **Leader election.** `distributed/elect_leader.sh` — all nodes agree on the responsive node with lowest `NODE_PRIORITY_*`.
- **Task claiming.** Workers POST to `http://<leader>:8080/command/claim_task` — no SSH.
- **Auto-recovery.** Stale `claimed` tasks (older than `CLAIM_STALE_MIN`, default 10 min) reset to `queued` via `/command/recover`.
- **Rate limiting.** 5 retry attempts/hour per task (`RETRY_TOKENS_PER_HOUR`), refills hourly.

## Notes

- `bin/`, `config.sh`, logs, `*.session`, and `storage/` are gitignored (secrets and build artifacts never committed).
- Add-on binaries are downloaded from their own repos' Releases — not bundled with litarr.
- No SQLite, no daemon, no web UI in core. Web UI is a separate observer in `webui/`.
