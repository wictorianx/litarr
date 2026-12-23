# Litarr — Design Decisions

This file locks in architectural choices so the engine stays thin and every
piece stays swappable. It is the source of truth for `litarr` core and its
extensions.

## Core principles

| Principle | Rule |
|-----------|------|
| Thin core | Litarr core does **no** actual work — only config, scheduling, routing, health checks, auth/secrets. |
| Add-on contract | Every extension speaks the same contract: args + stdin + env in; structured JSONL on stdout; non-zero exit on failure; errors to stderr. |
| Plain-text state | State is files: `queue.txt`, `done.log`, `fail.log`, `manifest.jsonl`. No SQLite, no web UI in core. |
| Tailscale-first | Clients talk over Tailscale IPs. SSH is **not** in core — if someone wants SSH management, that is a separate extension. |
| No resident processes | Cron calls scripts; each runs once and exits. Use `flock` to prevent overlap. |
| Version-pinned extensions | `extensions.yaml` pins add-on versions per deployment; core never bundles binaries. |
| Secrets never committed | `config.sh` is gitignored. Secrets via env or `/run/secrets/`. |

## Network layer

- Default transport between nodes: **Tailscale** (`<tailscale-ip>`).
- `NODE_HOSTS` in `config.sh` lists Tailscale IPs/names.
- Leader election uses HTTP health checks over Tailscale (`curl http://<ts-ip>:PORT/health`), not SSH.
- `sync_state.sh` rsyncs over Tailscale IPs.

## Extension registry (`extensions.yaml`)

```yaml
tg_upload_stream:
  source: github:wictorianx/tg_upload_stream
  binary: bin/tg_upload_stream
  version: latest
  env_required: [TELEGRAM_API_ID, TELEGRAM_API_HASH, TG_CHAT_ID]

kick_discover:
  source: local:extensions/kick_discover.sh
  env_required: [STREAMERS]

telegram_notify:
  source: local:extensions/telegram_notify.sh
  env_required: [TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID]

node_api:
  source: local:extensions/node_api.sh
  port: 8080
  env_required: []

webui:
  source: local:webui/
  port: 3000
```

## Layer responsibilities

| Layer | Owns | Example repos |
|-------|------|---------------|
| Core | routing, election, replication, config | `wictorianx/litarr` |
| Add-ons | actual work (upload, discover, notify) | `tg_upload_stream`, `kick_discover`, `telegram_notify` |
| Node API | per-node HTTP control/metrics endpoint | `extensions/node_api.*` (in litarr) |
| Web UI | dashboard, client management, Telegram monitoring, downloads | `extensions/webui/` (in litarr, later separate) |
| Telemetry | Firebase / metrics export | separate extension, reads state files |

## Web UI (observer + remote control)

- Not core. Lives in `webui/` (extension).
- Manages clients over Tailscale HTTP (via `node_api` extension on each node).
- Multiple nodes handled as separate cards/tabs; browser URL `?node=<tailscale-ip>` isolates one node.
- Sections: Overview (queue/manifest/stats), Telegram (monitoring + send test), Downloads (per-item download/claim buttons), Nodes (health/heartbeat).
- Reads state files via node API; triggers commands via POST to node API.

## Firebase / telemetry

- Separate extension (`extensions/telemetry.sh` or similar).
- Reads local state files and POSTs snapshots to a Firebase REST endpoint.
- Core and web UI never touch Firebase directly.

## Directory layout (litarr core)

```
litarr/
├── config.sh             # gitignored runtime config
├── extensions.yaml       # add-on registry
├── scripts/              # discover, download_one, upload_one, notify, cleanup
├── extensions/           # kick_discover, telegram_notify, node_api, webui
├── distributed/          # heartbeat, elect_leader, sync_state, claim_task
├── orchestrator/         # assign, discover, report
├── webui/                # index.html, app.js, style.css
├── state/                # manifest.jsonl, queue.txt, done.log, fail.log (gitignored)
├── bin/                  # downloaded add-on binaries (gitignored)
├── .locks/               # flock + leader.heartbeat (gitignored)
├── README.md
├── progress.md
├── AGENTS.md
└── DESIGN.md             # this file
```
