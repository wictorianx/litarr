#!/usr/bin/env bash
# litarr — distributed / claim_task.sh
# Worker calls the orchestrator's assign.sh via SSH to atomically claim
# the next pending task. Falls back to local queue if no orchestrator.
#
# Usage: ./distributed/claim_task.sh   # prints task JSON to stdout, or nothing
set -uo pipefail

source "$(dirname "$0")/../config.sh"

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

ORCHESTRATOR="${ORCHESTRATOR_HOST:-$HOSTNAME}"
ORCHESTRATOR_USER="${ORCHESTRATOR_USER:-pi}"
ORCHESTRATOR_PORT="${ORCHESTRATOR_PORT:-22}"
ORCHESTRATOR_SSH_KEY="${ORCHESTRATOR_SSH_KEY:-$HOME/.ssh/id_ed25519}"

# If we are the orchestrator, run assign locally.
if [[ "$ORCHESTRATOR" == "$HOSTNAME" || "$ORCHESTRATOR" == "localhost" ]]; then
  orchestrator/assign.sh "$WORKER_NAME"
  exit $?
fi

# Otherwise, call assign.sh on the orchestrator via SSH.
ssh_args=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
if [[ -f "$ORCHESTRATOR_SSH_KEY" ]]; then
  ssh_args+=(-i "$ORCHESTRATOR_SSH_KEY")
fi

task_json="$(ssh -p "$ORCHESTRATOR_PORT" "${ssh_args[@]}" "$ORCHESTRATOR_USER@$ORCHESTRATOR" \
  "cd '$KICKARR_ROOT' && source config.sh && orchestrator/assign.sh '$WORKER_NAME'" 2>/dev/null || true)"

if [[ -z "$task_json" ]]; then
  exit 0
fi

printf '%s\n' "$task_json"
