# litarr — project progress

## What it is
Litarr is a **thin, modular, distributed add-on engine**, not a monolith. The core only handles config, scheduling/triggers, routing, health checks, and auth/secrets. Actual work is done by swappable, self-contained add-ons (local or remote over Tailscale/HTTP/Unix socket) speaking a simple contract (stdin/stdout JSON, HTTP, or Unix socket).

## Split (2026-12-23)
`tg_upload_stream` has been moved to its own repository so engine and uploader evolve independently:
- **litarr** (this repo) — engine core + KickArr orchestration scripts
- **wictorianx/tg_upload_stream** — C MTProto Telegram uploader add-on, separate CI/releases

## Add-ons
- `tg_upload_stream` (separate repo: `wictorianx/tg_upload_stream`) — Telegram MTProto uploader. Streams stdin to Telegram via `saveBigFilePart`, prints `message_id`. Consumed by `scripts/upload_one.sh`.
- `extensions/kick_discover.sh` — Kick VOD discovery add-on. JSONL output, wired into `scripts/discover.sh`.
- `extensions/telegram_notify.sh` — Telegram text notification add-on via Bot API. Wired into `scripts/notify.sh`.
- `extensions/node_api.py` + `extensions/node_api.sh` — per-node HTTP control endpoint (Tailscale).
- `orchestrator/` — KickArr orchestration (assign, discover, report)

## Distributed layer (2026-12-23)
- `distributed/heartbeat.sh` — leader writes `.locks/leader.heartbeat` (cron)
- `distributed/elect_leader.sh` — priority-based leader election, all nodes agree
- `distributed/sync_state.sh` — rsync state files from leader (DB backup/replication)
- `distributed/claim_task.sh` — worker claims task from orchestrator via Tailscale HTTP (no SSH)
- `config.sh` — added `KICKARR_ROLE`, `WORKER_NAME`, `ORCHESTRATOR_HOST`, `NODE_HOSTS`, `NODE_PRIORITY_*`, `HEARTBEAT_STALE_MIN`, `STATE_DIR`, `STATE_FILES`, `STREAMER_PRIORITY_*`, `RETRY_TOKENS_PER_HOUR`, `MAX_AGE_DAYS`

## Current state (2026-12-23)

**Done**
- Engine core routing/scheduling scaffolding
- `scripts/discover.sh` — streamer priority sorting, live-skip filtering, enriched manifest (streamer, priority, retry_tokens, expires_at, parts)
- `scripts/download_one.sh`
- `scripts/upload_one.sh` — priority-ordered upload, retry token bucket (5/hr), parts resume, 30-day expiry purge, no-disk streaming to Telegram Bot API
- `scripts/notify.sh`, `cleanup.sh`
- `extensions/kick_discover.sh`, `extensions/telegram_notify.sh`
- `extensions/node_api.py` + `extensions/node_api.sh` — per-node HTTP control endpoint (Tailscale): `/state/*`, `/command/*` including `/command/claim_task` (priority picking), `/command/upload`, `/command/purge`
- `webui/index.html`, `webui/app.js`, `webui/style.css` — multi-node dashboard: overview, Telegram monitoring, per-item download/claim buttons
- `distributed/heartbeat.sh`, `elect_leader.sh`, `sync_state.sh`, `claim_task.sh`
- `config.sh` (runtime config, gitignored — not committed) — Tailscale-first, removed SSH defaults
- `README.md` — engine-focused docs, add-on reference
- `progress.md` — this file
- `AGENTS.md` — agent-facing working guide ✅
- `DESIGN.md` — locked-in architectural decisions ✅
- Split `tg_upload_stream` into its own repository ✅

**In progress / not yet done**
- `c/keys` needs Telegram MTProto server PEM keys (`dc1.pem` … `dc5.pem`) — not in repo (lives in tg_upload_stream consumer setup)
- `/command/notify` not yet wired into `extensions/node_api.py` (remote Telegram send from webui)
- Claimed-task orphan recovery (worker dies mid-task) — not auto-reclaimed in v1

## Known gaps
- No tests visible in tree
- No example `config.sh` committed (secrets intentionally excluded)
- Live-stream filtering depends on `kick_discover.sh` returning `is_live` field

## Next steps
1. Wire `/command/notify` into node_api so webui can send Telegram messages remotely
2. Consider adding a minimal smoke test or example usage
3. Wire litarr into KickArr upload flow (if not already)
4. Evaluate separating `webui/` into its own repo (`wictorianx/litarr-webui`) when ready
5. Orphan recovery for claimed tasks when a worker dies mid-upload

## Related
- `wictorianx/tg_upload_stream` — uploader add-on repo
- `../KickArr` — Python archiver that consumes this uploader
- `../KickArr_REDESIGN.md` — redesign notes