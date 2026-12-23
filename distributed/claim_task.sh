#!/usr/bin/env bash
# litarr — distributed / claim_task.sh
# Worker calls the orchestrator's node_api over HTTP (Tailscale) to atomically
# claim the next pending task. Falls back to local queue if no orchestrator.
#
# Usage: ./distributed/claim_task.sh   # prints task JSON to stdout, or nothing
set -uo pipefail

source "$(dirname "$0")/../config.sh"

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

ORCHESTRATOR_HOST="${ORCHESTRATOR_HOST:-$HOSTNAME}"
NODE_API_PORT="${NODE_API_PORT:-8080}"

# If we are the orchestrator, run assign locally via node_api.
if [[ "$ORCHESTRATOR_HOST" == "$HOSTNAME" || "$ORCHESTRATOR_HOST" == "localhost" ]]; then
  task_json="$(curl -s -X POST "http://127.0.0.1:${NODE_API_PORT}/command/claim_task" \
    -H "Content-Type: application/json" \
    -d "{\"worker\":\"$WORKER_NAME\"}" 2>/dev/null || true)"
else
  # Otherwise, call the orchestrator's node_api over Tailscale HTTP.
  task_json="$(curl -s --max-time 10 -X POST "http://${ORCHESTRATOR_HOST}:${NODE_API_PORT}/command/claim_task" \
    -H "Content-Type: application/json" \
    -d "{\"worker\":\"$WORKER_NAME\"}" 2>/dev/null || true)"
fi

if [[ -z "$task_json" ]]; then
  exit 0
fi

printf '%s\n' "$task_json"
