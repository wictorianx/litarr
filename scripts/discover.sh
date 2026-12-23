#!/usr/bin/env bash
# KickArr v1 — discover.sh
# Discovers new VODs per streamer via the kick_discover add-on and queues them.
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

# Run the kick_discover add-on; it emits one JSONL line per discovered VOD.
addon="$(dirname "$0")/../extensions/kick_discover.sh"
if [[ ! -x "$addon" ]]; then
  echo "[$(now_ts)] kick_discover add-on not found or not executable: $addon" >> "$FAIL_LOG"
  exit 1
fi

if ! discover_output="$("$addon" $STREAMERS 2>&1)"; then
  echo "[$(now_ts)] kick_discover add-on failed (see fail.log)" >> "$FAIL_LOG"
  exit 1
fi

# Parse JSONL output from the add-on.
while IFS= read -r line; do
  [[ -z "$line" ]] && continue

  vod_id="$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
  vod_url="$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')"
  vod_state="$(printf '%s' "$line" | sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"

  [[ -z "$vod_url" ]] && continue

  # Surface per-streamer errors from the add-on.
  if [[ "$vod_state" == "error" ]]; then
    http_code="$(printf '%s' "$line" | sed -n 's/.*"http":"\([^"]*\)".*/\1/p')"
    log_rate_limit "$vod_id" "${http_code:-unknown}" "$line"
    echo "[$(now_ts)] discover error streamer=$vod_id http=$http_code"
    continue
  fi

  if already_known "$vod_url"; then
    continue
  fi

  seed_manifest "$vod_id" "$vod_url"
  append_queue "$vod_url"
  echo "[$(now_ts)] queued vod=$vod_id url=$vod_url"
done <<< "$discover_output"

echo "[$(now_ts)] discover done"
