#!/usr/bin/env bash
# litarr — distributed / sync_state.sh
# Replicate plain-text state files between nodes so every client has the
# same view of which VODs are queued, uploaded, or failed.
#
# This is the "DB backup" mechanism: no central database, every node keeps
# a local copy of manifest.jsonl, done.log, fail.log, queue.txt.
# Runs on cron on every node; pulls from the current leader.
#
# Env overrides: STATE_FILES, RSYNC_OPTS, SYNC_INTERVAL_MIN
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/sync.lock"
exec 7>"$LOCK"
flock 7

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

STATE_DIR="${STATE_DIR:-$KICKARR_ROOT}"
STATE_FILES="${STATE_FILES:-manifest.jsonl done.log fail.log queue.txt}"
RSYNC_OPTS="${RSYNC_OPTS:--avz --delete --ignore-errors}"
SYNC_FROM="${SYNC_FROM:-}"

# Determine source: use SYNC_FROM if set, otherwise elect leader.
if [[ -z "$SYNC_FROM" ]]; then
  SYNC_FROM="$(distributed/elect_leader.sh 2>/dev/null || true)"
fi

if [[ -z "$SYNC_FROM" ]]; then
  echo "[$(now_ts)] sync_state: no leader to sync from" >&2
  exit 1
fi

# If we are the leader, there is nothing to pull.
if [[ "$SYNC_FROM" == "$HOSTNAME" ]]; then
  echo "[$(now_ts)] sync_state: we are the leader, skipping pull" >&2
  exit 0
fi

# Make sure state dir exists locally.
mkdir -p "$STATE_DIR"

# Pull each state file from the leader.
for file in $STATE_FILES; do
  remote="$SYNC_FROM:$STATE_DIR/$file"
  if timeout 10 rsync $RSYNC_OPTS "$remote" "$STATE_DIR/$file" 2>/dev/null; then
    echo "[$(now_ts)] synced $file from $SYNC_FROM" >&2
  else
    echo "[$(now_ts)] sync_state: failed to sync $file from $SYNC_FROM" >&2
  fi
done

echo "[$(now_ts)] sync_state: done"
