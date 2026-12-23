# litarr — project progress

## What it is
Minimal MTProto (Telegram) client in C (`c/tg_upload_stream.c`). Streams a file from stdin to Telegram via `saveBigFilePart`, sends a document message, prints the resulting `message_id`. Upload backend for KickArr.

## Current state (2026-12-23)

**Done**
- `c/tg_upload_stream.c` — ~940 lines, OpenSSL + sockets only
- `.github/workflows/build.yml` — CI cross-compiles `arm64` and `x64`, auto-releases on push/tags
- `scripts/download.sh`, `discover.sh`, `upload_one.sh`, `download_one.sh`, `cleanup.sh`
- `config.sh` (runtime config, gitignored — not committed)
- `orchestrator/` — KickArr orchestration (assign, discover, report)
- `README.md` — build, run, release instructions
- `bin/`, `config.sh`, logs, `*.session` gitignored

**In progress / not yet done**
- No `AGENTS.md` yet (agent-facing working conventions missing)
- 32-bit ARM (armv7l/armv6) not supported by download script
- `c/keys` needs Telegram MTProto server PEM keys (`dc1.pem` … `dc5.pem`) — not in repo

## Known gaps
- No tests visible in tree
- No example `config.sh` committed (secrets intentionally excluded)
- ARMv7 build matrix was dropped (native x64 only for local builds; CI still cross-compiles)

## Next steps
1. Add `AGENTS.md` (build/test/run commands, conventions, where to add keys)
2. Consider adding a minimal smoke test or example usage
3. Wire litarr into KickArr upload flow (if not already)

## Related
- `../KickArr` — Python archiver that consumes this uploader
- `../KickArr_REDESIGN.md` — redesign notes
