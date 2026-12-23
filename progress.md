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
- `orchestrator/` — KickArr orchestration (assign, discover, report)

## Current state (2026-12-23)

**Done**
- Engine core routing/scheduling scaffolding
- `scripts/discover.sh`, `download_one.sh`, `upload_one.sh`, `notify.sh`, `cleanup.sh`
- `extensions/kick_discover.sh`, `extensions/telegram_notify.sh`
- `config.sh` (runtime config, gitignored — not committed)
- `README.md` — engine-focused docs, add-on reference
- `progress.md` — this file
- `AGENTS.md` — agent-facing working guide ✅
- Split `tg_upload_stream` into its own repository ✅

**In progress / not yet done**
- `c/keys` needs Telegram MTProto server PEM keys (`dc1.pem` … `dc5.pem`) — not in repo (lives in tg_upload_stream consumer setup)

## Known gaps
- No tests visible in tree
- No example `config.sh` committed (secrets intentionally excluded)

## Next steps
1. Add `AGENTS.md` for litarr ✅ (done)
2. `AGENTS.md` for tg_upload_stream ✅ (done)
3. Add kick + telegram extensions ✅ (done)
4. Consider adding a minimal smoke test or example usage
5. Wire litarr into KickArr upload flow (if not already)

## Related
- `wictorianx/tg_upload_stream` — uploader add-on repo
- `../KickArr` — Python archiver that consumes this uploader
- `../KickArr_REDESIGN.md` — redesign notes
