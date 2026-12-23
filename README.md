# litarr

Thin, modular, distributed add-on engine. Litarr core doesn't do the actual work itself — it handles config, scheduling/triggers, routing, health checks, and auth/secrets, then routes jobs to swappable, self-contained add-ons running locally or across separate nodes (e.g. a Pi cluster over Tailscale).

## Design

| Concept | What it means in Litarr |
|---------|------------------------|
| Thin core (host) | Only config, scheduling, routing, health checks, auth/secrets. Near-zero memory/CPU on low-power hardware. |
| Modular add-ons | Each capability (backup target, proxy rule, scraper, uploader, notifier) is a standalone unit speaking a tiny contract (stdin/stdout JSON, HTTP, or Unix socket). Drop, swap, or rewrite one add-on without touching the core. |
| Distributed workers | Add-ons don't have to live on the same machine as the core. Any node that can register or accept requests over the network acts as a worker. |

## Core architecture & flow

1. **Trigger / ingress** — cron tick, webhook, CLI call, or incoming proxy request hits the Litarr core.
2. **Add-on resolution** — core checks its lightweight registry (YAML/JSON manifest or directory scan) to find which add-on handles the task and where it lives (local binary/script vs. remote endpoint).
3. **Dispatch** — core sends a structured payload to the add-on (local spawn/socket/HTTP, or remote over HTTP/gRPC/SSH/Tailscale).
4. **Stateless execution & streaming** — add-ons stream data source-to-destination (no large temp files on SD card) and report back exit status + small metadata.
5. **Failure containment** — if an add-on crashes or a node goes offline, only that job fails/retries; the core and other add-ons keep running.

## What's in the tree

| Path | Purpose |
|------|---------|
| `scripts/discover.sh` | Kick streamer discovery (queues VOD URLs) |
| `scripts/download_one.sh` | Claims one URL from queue, downloads via yt-dlp |
| `scripts/upload_one.sh` | Chunks and uploads via an add-on binary (e.g. `tg_upload_stream`) |
| `scripts/cleanup.sh` | Prunes orphaned chunks, rotates logs |
| `config.sh` | Runtime config (not committed — see `.gitignore`) |
| `orchestrator/` | KickArr orchestration (assign, discover, report) |

## Add-ons

Litarr itself ships no add-on binaries. Add-ons are separate repositories. Example:

- **[wictorianx/tg_upload_stream](https://github.com/wictorianx/tg_upload_stream)** — C MTProto Telegram uploader add-on. Streams stdin to Telegram, prints `message_id`. Consumed by `scripts/upload_one.sh`.

## Quick start

```bash
# Configure
cp config.sh.example config.sh   # if you create an example
# or set env: TG_CHAT_ID, TELEGRAM_API_ID, TELEGRAM_API_HASH

# Discover Kick VODs
./scripts/discover.sh

# Download one queued VOD
./scripts/download_one.sh

# Upload one downloaded VOD (requires tg_upload_stream binary on PATH)
./scripts/upload_one.sh

# Cleanup
./scripts/cleanup.sh
```

## Notes

- `bin/`, `config.sh`, logs, and `*.session` files are gitignored (secrets and build artifacts never committed).
- Add-on binaries are downloaded from their own repos' Releases — not bundled with litarr.
