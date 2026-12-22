#!/usr/bin/env bash
# KickArr v1 — download_one.sh
# Claims one URL from queue.txt under flock, downloads via yt-dlp, updates manifest.
# States: queued -> downloading -> downloaded (done.log NOT written yet).
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/download.lock"
exec 8>"$LOCK"
flock 8

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

free_gb() {
  df --output=avail "$STORAGE_DIR" | tail -n1 | awk '{printf "%.2f", $1/1024/1024}'
}

# Abort if staging drive is below the minimum free space.
if (( $(echo "$(free_gb) < $MIN_FREE_GB" | bc -l) )); then
  echo "[$(now_ts)] abort: free disk $(free_gb) GB below MIN_FREE_GB $MIN_FREE_GB GB" >> "$FAIL_LOG"
  exit 1
fi

# Claim next URL from queue (atomic rewrite without the claimed line).
if [[ ! -s "$QUEUE_FILE" ]]; then
  echo "[$(now_ts)] queue empty"
  exit 0
fi

tmp_queue="$(mktemp "${QUEUE_FILE}.XXXXXX")"
url=""
{
  IFS= read -r url || true
  cat
} < "$QUEUE_FILE" > "$tmp_queue"
mv "$tmp_queue" "$QUEUE_FILE"

if [[ -z "$url" ]]; then
  echo "[$(now_ts)] queue empty"
  exit 0
fi

# Derive vod id from URL (last path segment, strip query/fragment).
vod_id="${url##*/}"
vod_id="${vod_id%%\?*}"
vod_id="${vod_id%%\#*}"

raw_file="$STORAGE_DIR/vod_$vod_id"

# --- helper: rewrite manifest url entry to a new state (atomic temp+mv) -----
set_manifest_state() {
  local m_url="$1" new_state="$2" ts="$3"
  local tmp_manifest found=0
  tmp_manifest="$(mktemp "${MANIFEST}.XXXXXX")"
  if [[ -s "$MANIFEST" ]]; then
    while IFS= read -r line; do
      if printf '%s' "$line" | grep -qF "\"url\":\"$m_url\""; then
        printf '%s' "$line" | \
          sed "s/\"state\":\"[^\"]*\"/\"state\":\"$new_state\"/; s/\"updated_at\":\"[^\"]*\"/\"updated_at\":\"$ts\"/" \
          >> "$tmp_manifest"
        found=1
      else
        printf '%s\n' "$line" >> "$tmp_manifest"
      fi
    done < "$MANIFEST"
  fi
  if [[ $found -eq 0 ]]; then
    printf '{"id":"%s","url":"%s","state":"%s","created_at":"%s","updated_at":"%s"}\n' \
      "$vod_id" "$m_url" "$new_state" "$ts" "$ts" >> "$tmp_manifest"
  fi
  mv "$tmp_manifest" "$MANIFEST"
}

ts="$(now_ts)"
set_manifest_state "$url" "downloading" "$ts"

echo "[$(now_ts)] downloading vod=$vod_id url=$url"

# yt-dlp appends the extension, so the file becomes vod_<id>.<ext>.
if ! yt-dlp -o "$raw_file.%(ext)s" "$url" >> "$FAIL_LOG.download" 2>&1; then
  echo "[$(now_ts)] download failed vod=$vod_id url=$url" >> "$FAIL_LOG"
  set_manifest_state "$url" "failed" "$ts"
  exit 1
fi

# Locate the actual downloaded file (yt-dlp picks the extension).
shopt -s nullglob
candidates=("$STORAGE_DIR"/vod_"$vod_id".*)
raw_file="${candidates[0]:-}"
if [[ -z "$raw_file" || ! -f "$raw_file" ]]; then
  echo "[$(now_ts)] downloaded but file not found for vod=$vod_id" >> "$FAIL_LOG"
  set_manifest_state "$url" "failed" "$ts"
  exit 1
fi

# Success: state -> downloaded (do NOT write to done.log yet).
set_manifest_state "$url" "downloaded" "$ts"

echo "[$(now_ts)] downloaded vod=$vod_id file=$raw_file"
