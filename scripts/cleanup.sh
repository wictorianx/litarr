#!/usr/bin/env bash
# KickArr v1 — cleanup.sh (daily)
# Prunes orphaned chunks older than 48h and rotates oversized logs.
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/cleanup.lock"
exec 6>"$LOCK"
flock 6

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# Prune orphaned chunks older than 48h (2880 minutes).
# A chunk actively being uploaded was just written by dd, so its mtime is
# recent; the 48h filter protects in-flight uploads.
pruned=0
while IFS= read -r -d '' chunk; do
  rm -f "$chunk"
  pruned=$((pruned + 1))
done < <(find "$CHUNKS_DIR" -type f -name '*.part_*' -mmin +2880 -print0 2>/dev/null || true)

if [[ $pruned -gt 0 ]]; then
  echo "[$(now_ts)] pruned $pruned orphaned chunk(s) older than 48h" >> "$FAIL_LOG.cleanup"
fi

# Rotate logs: keep last 1000 lines when they grow large.
for log in "$FAIL_LOG" "$DONE_LOG" "$FAIL_LOG.download" "$FAIL_LOG.cleanup"; do
  [[ -f "$log" ]] || continue
  lines=$(wc -l < "$log" 2>/dev/null || echo 0)
  if [[ "$lines" -gt 1000 ]]; then
    tmp="$(mktemp "${log}.XXXXXX")"
    tail -n 1000 "$log" > "$tmp"
    mv "$tmp" "$log"
  fi
done

echo "[$(now_ts)] cleanup done (pruned=$pruned)"
