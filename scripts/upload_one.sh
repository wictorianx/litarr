#!/usr/bin/env bash
# litarr — upload_one.sh
# Priority-ordered upload with retry token bucket, parts resume, and 30-day expiry.
# Streams a Kick VOD directly from yt-dlp into Telegram Bot API sendDocument.
# No raw file staged to disk. One Telegram message per VOD.
# State: queued/failed -> uploading -> uploaded|failed|purged.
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
hour_bucket() { date -u +"%Y-%m-%dT%H:00:00Z"; }

# ---- Python helpers ----------------------------------------------------------
# Pick the next task to upload:
#   1. Failed tasks with retry_tokens > 0 and age < MAX_AGE_DAYS (priority desc)
#   2. Queued tasks (priority desc)
# Returns JSON line or nothing.
pick_target() {
  python3 - "$MANIFEST" "$RETRY_TOKENS_PER_HOUR" "$MAX_AGE_DAYS" "$(hour_bucket)" "$(now_ts)" <<'PY'
import json, sys
from datetime import datetime, timezone

manifest_path = sys.argv[1]
retry_tokens_per_hour = int(sys.argv[2])
max_age_days = int(sys.argv[3])
hour_bucket = sys.argv[4]
now_str = sys.argv[5]
now = datetime.fromisoformat(now_str.replace("Z", "+00:00"))
bucket_hour = datetime.fromisoformat(hour_bucket.replace("Z", "+00:00")).hour

best = None
best_key = None

with open(manifest_path) as f:
    all_lines = [l.strip() for l in f if l.strip()]

# Precompute which vod_ids are already fully uploaded.
uploaded_ids = set()
for line in all_lines:
    try:
        d = json.loads(line)
        if d.get("state") == "uploaded":
            uploaded_ids.add(d.get("id"))
    except Exception:
        pass

for line in all_lines:
    try:
        d = json.loads(line)
    except Exception:
        continue

    state = d.get("state")
    if state not in ("queued", "failed"):
        continue

    # Skip if this vod_id is already fully uploaded elsewhere in manifest.
    if d.get("id") in uploaded_ids:
        continue

        # Expired? Kick deletes after ~30 days -> purge.
        exp = d.get("expires_at")
        if exp:
            try:
                exp_dt = datetime.fromisoformat(exp.replace("Z", "+00:00"))
                if now > exp_dt:
                    d["state"] = "purged"
                    d["updated_at"] = now_str
            except Exception:
                pass
            # Re-read the (possibly mutated) d for the rest of logic
            state = d.get("state")
            if state == "purged":
                continue

        # Refill tokens on hour boundary.
        reset_at = d.get("tokens_reset_at")
        try:
            reset_dt = datetime.fromisoformat(reset_at.replace("Z", "+00:00")) if reset_at else None
        except Exception:
            reset_dt = None
        if reset_dt is None or reset_dt.hour != bucket_hour:
            d["retry_tokens"] = retry_tokens_per_hour
            d["tokens_reset_at"] = hour_bucket

        if state == "failed":
            if d.get("retry_tokens", 0) <= 0:
                continue  # out of tokens this hour
            key = (1, d.get("priority", 50), d.get("retry_count", 0))
        else:
            key = (0, d.get("priority", 50), 0)

        if best_key is None or key > best_key:
            best_key = key
            best = d

if best:
    print(json.dumps(best))
PY
}

# Update manifest entry by url (atomic rewrite).
set_manifest_field() {
  local m_url="$1" field="$2" value="$3" ts="$4"
  python3 - "$MANIFEST" "$m_url" "$field" "$value" "$ts" <<'PY'
import json, sys
path, url, field, value, ts = sys.argv[1:6]
lines = []
with open(path) as f:
    for line in f:
        line = line.rstrip('\n')
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            lines.append(line); continue
        if d.get('url') == url:
            d[field] = value
            d['updated_at'] = ts
        lines.append(json.dumps(d))
with open(path, 'w') as f:
    for l in lines:
        f.write(l + '\n')
PY
}

# Append a part record to manifest entry by url.
add_part_record() {
  local m_url="$1" part_index="$2" part_size="$3" message_id="$4" ts="$5"
  python3 - "$MANIFEST" "$m_url" "$part_index" "$part_size" "$message_id" "$ts" <<'PY'
import json, sys
path, url, part_index, part_size, message_id, ts = sys.argv[1:7]
lines = []
with open(path) as f:
    for line in f:
        line = line.rstrip('\n')
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            lines.append(line); continue
        if d.get('url') == url:
            parts = d.get('parts', [])
            parts.append({
                "index": int(part_index),
                "size": int(part_size),
                "message_id": int(message_id),
                "uploaded_at": ts
            })
            d['parts'] = parts
            d['updated_at'] = ts
        lines.append(json.dumps(d))
with open(path, 'w') as f:
    for l in lines:
        f.write(l + '\n')
PY
}

# Check if vod_id already has an uploaded entry (skip reprocessing).
vod_already_uploaded() {
  local vid="$1"
  python3 - "$MANIFEST" "$vid" <<'PY'
import json, sys
path, vid = sys.argv[1], sys.argv[2]
with open(path) as f:
    for line in f:
        try:
            d = json.loads(line.strip())
        except Exception:
            continue
        if d.get('id') == vid and d.get('state') == 'uploaded':
            print('yes'); sys.exit(0)
print('no')
PY
}

# Get uploaded part indices for a vod_id (for resume).
uploaded_parts() {
  local vid="$1"
  python3 - "$MANIFEST" "$vid" <<'PY'
import json, sys
path, vid = sys.argv[1], sys.argv[2]
with open(path) as f:
    for line in f:
        try:
            d = json.loads(line.strip())
        except Exception:
            continue
        if d.get('id') == vid:
            parts = d.get('parts', [])
            print(','.join(str(p.get('index')) for p in parts))
            sys.exit(0)
print('')
PY
}

# ---- Main --------------------------------------------------------------------
target_json="$(pick_target || true)"
if [[ -z "$target_json" ]]; then
  echo "[$(now_ts)] nothing to upload"
  exit 0
fi

vod_id="$(printf '%s' "$target_json" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])")"
target_url="$(printf '%s' "$target_json" | python3 -c "import json,sys; print(json.load(sys.stdin)['url'])")"
vod_state="$(printf '%s' "$target_json" | python3 -c "import json,sys; print(json.load(sys.stdin)['state'])")"
vod_streamer="$(printf '%s' "$target_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('streamer','?'))")"
vod_priority="$(printf '%s' "$target_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('priority','50'))")"

# Skip if this vod_id is already fully uploaded.
if [[ "$(vod_already_uploaded "$vod_id")" == "yes" ]]; then
  echo "[$(now_ts)] skip vod=$vod_id already uploaded"
  exit 0
fi

# Validate credentials.
if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
  echo "[$(now_ts)] missing Telegram Bot credentials" >> "$FAIL_LOG"
  set_manifest_field "$target_url" "state" "failed" "$(now_ts)"
  exit 1
fi

ts="$(now_ts)"
set_manifest_field "$target_url" "state" "uploading" "$ts"
set_manifest_field "$target_url" "last_attempt" "$ts" "$ts"

# Decrement retry token and increment retry_count.
python3 - "$MANIFEST" "$target_url" <<'PY'
import json, sys
from datetime import datetime, timezone
path, url = sys.argv[1], sys.argv[2]
lines = []
with open(path) as f:
    for line in f:
        line = line.rstrip('\n')
        if not line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            lines.append(line); continue
        if d.get('url') == url:
            d['retry_tokens'] = max(0, d.get('retry_tokens', 0) - 1)
            d['retry_count'] = d.get('retry_count', 0) + 1
            d['updated_at'] = datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ')
        lines.append(json.dumps(d))
with open(path, 'w') as f:
    for l in lines:
        f.write(l + '\n')
PY

already="$(uploaded_parts "$vod_id")"
if [[ -n "$already" ]]; then
  echo "[$(now_ts)] vod=$vod_id has parts already: $already"
fi

echo "[$(now_ts)] streaming vod=$vod_id streamer=$vod_streamer priority=$vod_priority kick->telegram"

# Stream yt-dlp stdout directly into Telegram Bot API sendDocument.
# Capture response in a temp file so we can extract message_id once.
resp_tmp="$(mktemp "${LOCKS_DIR}/upload.XXXXXX")"
if yt-dlp -o - --no-part --buffer-size 16M "$target_url" 2>/dev/null | \
     curl -s -X POST "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendDocument" \
       -F chat_id="$TELEGRAM_CHAT_ID" \
       -F document=@- \
       -F caption="litarr vod=$vod_id streamer=$vod_streamer" > "$resp_tmp" 2>/dev/null; then

  msg_id="$(python3 -c "import json,sys; d=json.load(open('$resp_tmp')); print(d.get('result',{}).get('message_id',''))" 2>/dev/null || true)"
  add_part_record "$target_url" 0 0 "${msg_id:-0}" "$ts" || true
  set_manifest_field "$target_url" "state" "uploaded" "$(now_ts)"
  printf '%s\n' "$target_url" >> "$DONE_LOG"
  echo "[$(now_ts)] uploaded vod=$vod_id msg_id=$msg_id (streamed, no disk)"
  rm -f "$resp_tmp"
else
  set_manifest_field "$target_url" "state" "failed" "$(now_ts)"
  printf '%s\n' "$target_url" >> "$FAIL_LOG"
  echo "[$(now_ts)] upload failed vod=$vod_id"
  rm -f "$resp_tmp"
  exit 1
fi