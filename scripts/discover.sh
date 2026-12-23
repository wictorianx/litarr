#!/usr/bin/env bash
# litarr — discover.sh
# Discovers new VODs per streamer via the kick_discover add-on and queues them.
# Streamers are processed in priority order (highest first).
# Live VODs are skipped (is_live=true or no duration).
# Manifest entries carry streamer, priority, retry_tokens, expires_at.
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

streamer_priority() {
  local s="$1"
  local var_name="STREAMER_PRIORITY_$(printf '%s' "$s" | tr '[:lower:]' '[:upper:]' | tr '-' '_')"
  printf '%s\n' "${!var_name:-$STREAMER_PRIORITY_DEFAULT}"
}

already_known() {
  local vod_id="$1"
  # Deduplicate by vod_id across all state files — Kick re-issues signed URLs
  # for the same live VOD, so URL-based dedup fails.
  [[ -f "$MANIFEST" ]] && grep -qF "\"id\":\"$vod_id\"" "$MANIFEST" && return 0
  [[ -f "$DONE_LOG" ]] && grep -qF "\"id\":\"$vod_id\"" "$DONE_LOG" && return 0
  [[ -f "$FAIL_LOG" ]] && grep -qF "\"id\":\"$vod_id\"" "$FAIL_LOG" && return 0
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
  local vod_id="$1" vod_url="$2" streamer="$3" priority="$4" now; now="$(now_ts)"
  local expires; expires="$(date -u -d "+${MAX_AGE_DAYS} days" +"%Y-%m-%dT%H:%M:%SZ")"
  local tmp_manifest
  tmp_manifest="$(mktemp "${MANIFEST}.XXXXXX")"
  [[ -s "$MANIFEST" ]] && cat "$MANIFEST" > "$tmp_manifest"
  printf '{"id":"%s","url":"%s","state":"queued","streamer":"%s","priority":%s,"retry_count":0,"retry_tokens":%s,"last_attempt":null,"tokens_reset_at":"%s","parts":[],"created_at":"%s","updated_at":"%s","expires_at":"%s"}\n' \
    "$vod_id" "$vod_url" "$streamer" "$priority" "$RETRY_TOKENS_PER_HOUR" "$now" "$now" "$now" "$expires" >> "$tmp_manifest"
  mv "$tmp_manifest" "$MANIFEST"
}

# Run the kick_discover add-on per streamer, in priority order.
# Build a sorted list: "priority streamer" lines.
sorted_streamers=""
for s in $STREAMERS; do
  p="$(streamer_priority "$s")"
  sorted_streamers+="$p $s"$'\n'
done
sorted_streamers="$(printf '%s' "$sorted_streamers" | sort -rn | awk '{print $2}')"

if [[ -z "$sorted_streamers" ]]; then
  echo "[$(now_ts)] no streamers configured"
  exit 0
fi

while IFS= read -r streamer; do
  [[ -z "$streamer" ]] && continue
  priority="$(streamer_priority "$streamer")"
  echo "[$(now_ts)] discovering streamer=$streamer priority=$priority"

  addon="$(dirname "$0")/../extensions/kick_discover.sh"
  if [[ ! -x "$addon" ]]; then
    echo "[$(now_ts)] kick_discover add-on not found or not executable: $addon" >> "$FAIL_LOG"
    continue
  fi

  if ! discover_output="$("$addon" "$streamer" 2>&1)"; then
    echo "[$(now_ts)] kick_discover add-on failed for $streamer (see fail.log)" >> "$FAIL_LOG"
    continue
  fi

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue

    vod_id="$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
    vod_url="$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')"
    vod_state="$(printf '%s' "$line" | sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"
    is_live_addon="$(printf '%s' "$line" | sed -n 's/.*"is_live":"\([^"]*\)".*/\1/p')"

    [[ -z "$vod_url" ]] && continue

    # Skip live VODs mid-stream.
    # 1. Trust kick_discover's is_live flag if present.
    # 2. Always probe with yt-dlp --print is_live (Kick live playlists may not set the flag).
    # 3. Also treat live-video.net CDN URLs as live (Kick's live streaming domain).
    is_live="$is_live_addon"
    probe="$(yt-dlp --no-playlist --print is_live --quiet "$vod_url" 2>/dev/null || true)"
    case "$probe" in
      True|true) is_live="true" ;;
    esac
    case "$vod_url" in
      *live-video.net*|*playlist.live-video.net*) is_live="true" ;;
    esac

    if [[ "$is_live" == "true" ]]; then
      echo "[$(now_ts)] skip live vod=$vod_id streamer=$streamer"
      continue
    fi

    # Surface per-streamer errors from the add-on.
    if [[ "$vod_state" == "error" ]]; then
      http_code="$(printf '%s' "$line" | sed -n 's/.*"http":"\([^"]*\)".*/\1/p')"
      log_rate_limit "$streamer" "${http_code:-unknown}" "$line"
      echo "[$(now_ts)] discover error streamer=$streamer http=$http_code"
      continue
    fi

    if already_known "$vod_id"; then
      continue
    fi

    seed_manifest "$vod_id" "$vod_url" "$streamer" "$priority"
    append_queue "$vod_url"
    echo "[$(now_ts)] queued vod=$vod_id streamer=$streamer priority=$priority url=$vod_url"
  done <<< "$discover_output"
done <<< "$sorted_streamers"

echo "[$(now_ts)] discover done"