#!/usr/bin/env bash
# litarr — upload_one.sh (stream mode, no disk)
# Streams a Kick VOD directly from yt-dlp into Telegram Bot API sendDocument.
# Handles both "queued" (stream direct from URL) and "downloaded" (legacy).
# No raw file is staged to disk. No chunks. One Telegram message per VOD.
# State: queued/downloaded -> uploading -> uploaded.
set -euo pipefail

source "$(dirname "$0")/../config.sh"

# Source env file if present (credentials live outside the repo).
if [[ -f /etc/litarr/litarr.env ]]; then
  # shellcheck disable=SC1091
  source /etc/litarr/litarr.env
fi

LOCK="$LOCKS_DIR/upload.lock"
exec 7>"$LOCK"
flock 7

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# Parse manifest with python3 (handles very long lines reliably).
read_target() {
  python3 -c "
import json, sys
with open('$MANIFEST') as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            continue
        if d.get('state') in ('queued', 'downloaded'):
            print(d['id'])
            print(d['url'])
            sys.exit(0)
sys.exit(1)
" 2>/dev/null
}

set_manifest_state() {
  local m_url="$1" new_state="$2" ts="$3"
  python3 -c "
import json, sys
url = sys.argv[1]
new_state = sys.argv[2]
ts = sys.argv[3]
path = '$MANIFEST'
lines = []
found = False
with open(path) as f:
    for line in f:
        line = line.rstrip('\n')
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            lines.append(line)
            continue
        if d.get('url') == url:
            d['state'] = new_state
            d['updated_at'] = ts
            found = True
        lines.append(json.dumps(d))
if not found:
    lines.append(json.dumps({'id': '$vod_id', 'url': url, 'state': new_state, 'created_at': ts, 'updated_at': ts}))
with open(path, 'w') as f:
    for l in lines:
        f.write(l + '\n')
" "$m_url" "$new_state" "$ts"
}

# Find first VOD in state queued or downloaded, but skip if this vod_id
# already has an "uploaded" entry in the manifest (Kick re-issues signed URLs).
target_info="$(read_target || true)"
if [[ -z "$target_info" ]]; then
  echo "[$(now_ts)] nothing to upload"
  exit 0
fi

vod_id="$(printf '%s' "$target_info" | head -1)"
target_url="$(printf '%s' "$target_info" | tail -1)"

# Skip if this vod_id is already fully uploaded.
already_uploaded=$(python3 -c "
import json
with open('$MANIFEST') as f:
    for line in f:
        try:
            d = json.loads(line.strip())
        except Exception:
            continue
        if d.get('id') == '$vod_id' and d.get('state') == 'uploaded':
            print('yes'); break
    else:
        print('no')
")
if [[ "$already_uploaded" == "yes" ]]; then
  echo "[$(now_ts)] skip vod=$vod_id already uploaded"
  # Move this queued entry to failed to avoid reprocessing
  set_manifest_state "$target_url" "failed" "$(now_ts)"
  exit 0
fi

# Validate credentials (Bot API token + chat id).
if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
  echo "[$(now_ts)] missing Telegram Bot credentials (TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID)" >> "$FAIL_LOG"
  set_manifest_state "$target_url" "failed" "$(now_ts)"
  exit 1
fi

set_manifest_state "$target_url" "uploading" "$(now_ts)"

# Stream yt-dlp stdout directly into Telegram Bot API sendDocument.
# Data flows: Kick HLS -> yt-dlp -> curl -> Telegram. No disk.
echo "[$(now_ts)] streaming vod=$vod_id kick->telegram"
if yt-dlp -o - --no-part --buffer-size 16M "$target_url" 2>/dev/null | \
     curl -s -X POST "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendDocument" \
       -F chat_id="$TELEGRAM_CHAT_ID" \
       -F document=@- \
       -F caption="litarr vod=$vod_id" 2>/dev/null | \
     python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get('ok') else 1)"; then
  set_manifest_state "$target_url" "uploaded" "$(now_ts)"
  printf '%s\n' "$target_url" >> "$DONE_LOG"
  echo "[$(now_ts)] uploaded vod=$vod_id done (streamed, no disk)"
else
  echo "[$(now_ts)] upload failed vod=$target_id" >> "$FAIL_LOG"
  set_manifest_state "$target_url" "failed" "$(now_ts)"
  exit 1
fi
