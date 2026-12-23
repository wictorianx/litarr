# litarr

Minimal [MTProto](https://core.telegram.org/mtproto) (Telegram) client written in C. It streams a file from stdin to Telegram via `saveBigFilePart`, then sends a document message, printing the resulting `message_id` to stdout.

Designed as the upload backend for **KickArr** — a cron-driven, single-Pi VOD archiver that chunks Kick streams and ships them to Telegram.

## What's in the tree

| Path | Purpose |
|------|---------|
| `c/tg_upload_stream.c` | The C uploader (~940 lines, OpenSSL + sockets only) |
| `.github/workflows/build.yml` | CI: cross-compiles `arm64` and `x64` binaries, auto-releases on push/tags |
| `scripts/download.sh` | Pulls the latest `tg_upload_stream` binary for your arch from GitHub Releases |
| `scripts/discover.sh` | Kick streamer discovery |
| `scripts/upload_one.sh` / `scripts/download_one.sh` | Single-file upload/download helpers |
| `scripts/cleanup.sh` | Temp/chunk cleanup |
| `config.sh` | Runtime config (not committed — see `.gitignore`) |
| `orchestrator/` | KickArr orchestration (assign, discover, report) |

## Quick start

### Download a prebuilt binary (recommended)

```bash
./scripts/download.sh        # auto-detects arm64 vs x64
./scripts/download.sh x64    # or force an arch
```

### Build from source

```bash
gcc -O2 -Wall -o bin/tg_upload_stream c/tg_upload_stream.c -lcrypto
```

Cross-compile for arm64:

```bash
aarch64-linux-gnu-gcc -O2 -Wall \
  -I/usr/include/aarch64-linux-gnu \
  -L/usr/lib/aarch64-linux-gnu \
  -o bin/tg_upload_stream-arm64 c/tg_upload_stream.c -lcrypto
```

### Run

```bash
export TELEGRAM_API_ID=...
export TELEGRAM_API_HASH=...
export TG_CHAT_ID=...

cat bigfile.mp4 | ./tg_upload_stream -c "$TG_CHAT_ID" --caption "archive"
```

The keys dir (`c/keys`) should hold Telegram MTProto server PEM keys `dc1.pem` … `dc5.pem`.

## CI / releases

Pushing to `main` (or tagging `v*`) triggers GitHub Actions which builds `arm64` and `x64` binaries and creates a GitHub Release. Install via:

```bash
curl -L -o tg_upload_stream https://github.com/wictorianx/litarr/releases/download/latest/tg_upload_stream-x64
chmod +x tg_upload_stream
```

## Notes

- `bin/`, `config.sh`, logs, and `*.session` files are gitignored (secrets and build artifacts never committed).
- 32-bit ARM (armv7l/armv6) is not supported by the download script.

## Related

- **[KickArr](../KickArr)** — the Python archiver that consumes this uploader.
