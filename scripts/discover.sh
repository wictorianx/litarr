#!/usr/bin/env bash
# KickArr v1 — discover.sh
# Discovers new VODs per streamer and appends them to queue.txt.
# Isolates failures per streamer; logs HTTP status / rate-limit hints on 403/429.
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/discover.lock"
exec 9>"$LOCK"
flock 9

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

log_rate_limit() {
  local streamer="$1" http_code="$2" body="$3"
  echo "[$(now_ts)] discover rate-limited streamer=$streamer http=$http_code body=$body" >> "$FAIL_LOG"
}

already_known() {
  local url="$1"
  [[ -f "$DONE_LOG" ]] && grep -qxF "$url" "$DONE_LOG" && return 0
  [[ -f "$MANIFEST" ]] && grep -qF "\"url\":\"$url\"" "$MANIFEST" && return 0
  [[ -f "$QUEUE_FILE" ]] && grep -qxF "$url" "$QUEUE_FILE" && return 0
  return 1
}

append_queue() {
  local url="$1"
  local tmp
  tmp="$(mktemp "${QUEUE_FILE}.XXXXXX")"
  [[ -s "$QUEUE_FILE" ]] && cat "$QUEUE_FILE" > "$tmp"
  printf '%s\n' "$url" >> "$tmp"
  mv "$tmp" "$QUEUE_FILE"
}

seed_manifest() {
  local vod_id="$1" vod_url="$2" now; now="$(now_ts)"
  local tmp_manifest
  tmp_manifest="$(mktemp "${MANIFEST}.XXXXXX")"
  [[ -s "$MANIFEST" ]] && cat "$MANIFEST" > "$tmp_manifest"
  printf '{"id":"%s","url":"%s","state":"queued","created_at":"%s"}\n' \
    "$vod_id" "$vod_url" "$now" >> "$tmp_manifest"
  mv "$tmp_manifest" "$MANIFEST"
}

for streamer in $STREAMERS; do
  echo "[$(now_ts)] discovering streamer=$streamer"

  if ! output="$(yt-dlp --flat-playlist --print id --print url \
        "https://kick.com/$streamer" 2>&1)"; then
    # Extract an HTTP status hint from yt-dlp output (403/429 etc.)
    http_code=""
    http_code="$(printf '%s' "$output" | grep -oE 'HTTP Error [0-9]{3}' | head -n1 | awk '{print $3}' || true)"
    log_rate_limit "$streamer" "${http_code:-unknown}" "$output"
    echo "[$(now_ts)] discover failed streamer=$streamer (see fail.log)"
    continue
  fi

  # Parse pairs of lines: id, url, id, url, ...
  ids=(); urls=()
  while IFS= read -r line; do
    ids+=("$line")
    IFS= read -r next || break
    urls+=("$next")
  done <<< "$output"

  for i in "${!urls[@]}"; do
    vod_id="${ids[$i]}"
    vod_url="${urls[$i]}"
    [[ -z "$vod_url" ]] && continue

    if already_known "$vod_url"; then
      continue
    fi

    seed_manifest "$vod_id" "$vod_url"
    append_queue "$vod_url"
    echo "[$(now_ts)] queued vod=$vod_id url=$vod_url"
  done
done

echo "[$(now_ts)] discover done"
