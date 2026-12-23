#!/usr/bin/env bash
# litarr extension: kick_discover
# Kick add-on — discovers VODs for given streamers and emits JSONL to stdout.
# Add-on contract: one JSON object per line on stdout; exit non-zero on hard failure.
# Usage: ./extensions/kick_discover.sh [streamer1 streamer2 ...]
#   (falls back to STREAMERS env var if no args)
set -uo pipefail

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

streamers=("${@:-}")
if [[ ${#streamers[@]} -eq 0 ]]; then
  # shellcheck disable=SC2086
  streamers=($STREAMERS)
fi

for streamer in "${streamers[@]}"; do
  [[ -z "$streamer" ]] && continue
  echo "[$(now_ts)] kick_discover streamer=$streamer" >&2

  err_file="$(mktemp)"
  if ! stdout_data="$(yt-dlp --flat-playlist --print id --print url \
        "https://kick.com/$streamer" 2>"$err_file")"; then
    http_code="$(grep -oE 'HTTP Error [0-9]{3}' "$err_file" | head -n1 | awk '{print $3}' || true)"
    echo "[$(now_ts)] kick_discover failed streamer=$streamer http=${http_code:-unknown}" >&2
    printf '{"streamer":"%s","state":"error","http":"%s","discovered_at":"%s"}\n' \
      "$streamer" "${http_code:-unknown}" "$(now_ts)"
    rm -f "$err_file"
    continue
  fi

  ids=(); urls=()
  while IFS= read -r line; do
    ids+=("$line")
    IFS= read -r next || break
    urls+=("$next")
  done <<< "$stdout_data"
  rm -f "$err_file"

  for i in "${!urls[@]}"; do
    vod_id="${ids[$i]}"
    vod_url="${urls[$i]}"
    [[ -z "$vod_url" ]] && continue

    # Probe for live status so discover.sh can skip mid-stream uploads.
    is_live="$(yt-dlp --no-playlist --print is_live --quiet "$vod_url" 2>/dev/null || true)"
    case "$is_live" in
      True|true) is_live="true" ;;
      *) is_live="false" ;;
    esac

    printf '{"id":"%s","url":"%s","state":"queued","source":"kick","streamer":"%s","is_live":"%s","discovered_at":"%s"}\n' \
      "$vod_id" "$vod_url" "$streamer" "$is_live" "$(now_ts)"
  done
done

echo "[$(now_ts)] kick_discover done" >&2
