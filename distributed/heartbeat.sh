#!/usr/bin/env bash
# litarr — distributed / heartbeat.sh
# Run on the orchestrator (cron, every N minutes).
# Touches the leader heartbeat file so workers know this node is still alive.
# If the heartbeat goes stale, workers elect a new leader.
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/heartbeat.lock"
exec 8>"$LOCK"
flock 8

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# Verify we are the current leader before writing heartbeat.
current_leader="$(distributed/elect_leader.sh 2>/dev/null || true)"
if [[ "$current_leader" != "$HOSTNAME" ]]; then
  echo "[$(now_ts)] heartbeat: not leader (leader=$current_leader), skipping" >&2
  exit 0
fi

# Touch heartbeat (mtime is the "last seen" signal).
touch "$LOCKS_DIR/leader.heartbeat"
echo "[$(now_ts)] heartbeat updated by $HOSTNAME" >&2
