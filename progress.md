# litarr — project progress

## What it is
Litarr is a **thin, modular, distributed add-on engine**, not a monolith. The core only handles config, scheduling/triggers, routing, health checks, and auth/secrets. Actual work is done by swappable, self-contained add-ons (local or remote over Tailscale/HTTP/Unix socket) speaking a simple contract (stdin/stdout JSON, HTTP, or Unix socket).

## Add-ons
- `tg_upload_stream` (C, `c/tg_upload_stream.c`) — Telegram MTProto uploader add-on. Streams stdin to Telegram via `saveBigFilePart`, prints `message_id`. **Candidate for its own repo** (user proposal) so engine and uploader evolve independently.
- `orchestrator/` — KickArr orchestration (assign, discover, report)

## Current state (2026-12-23)

**Done**
- Core routing/scheduling scaffolding in `orchestrator/`
- `c/tg_upload_stream.c` — ~940 lines, OpenSSL + sockets only
- `.github/workflows/build.yml` — CI cross-compiles `arm64` and `x64`, auto-releases on push/tags (fixed x64 artifact naming)
- `scripts/download.sh`, `discover.sh`, `upload_one.sh`, `download_one.sh`, `cleanup.sh`
- `config.sh` (runtime config, gitignored — not committed)
- `README.md` — build, run, release instructions
- `progress.md` — this file

**In progress / not yet done**
- Split `tg_upload_stream` into its own repository (proposed)
- Add `AGENTS.md` for litarr (agent-facing conventions missing)
- 32-bit ARM (armv7l/armv6) not supported by download script
- `c/keys` needs Telegram MTProto server PEM keys (`dc1.pem` … `dc5.pem`) — not in repo

## Known gaps
- No tests visible in tree
- No example `config.sh` committed (secrets intentionally excluded)
- ARMv7 build matrix was dropped (native x64 only for local builds; CI still cross-compiles)

## Next steps
1. Create separate repo for `tg_upload_stream` uploader add-on
2. Add `AGENTS.md` for litarr
3. Consider adding a minimal smoke test or example usage
4. Wire litarr into KickArr upload flow (if not already)

## Related
- `../KickArr` — Python archiver that consumes this uploader
- `../KickArr_REDESIGN.md` — redesign notes
