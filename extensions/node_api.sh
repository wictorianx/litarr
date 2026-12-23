#!/usr/bin/env bash
# litarr node_api — start the per-node HTTP control endpoint (Tailscale reachable).
# Usage: ./extensions/node_api.sh          # foreground
#        NODE_API_PORT=9090 ./extensions/node_api.sh
set -euo pipefail

source "$(dirname "$0")/../config.sh"

export LITARR_ROOT="$KICKARR_ROOT"
export LITARR_STATE_DIR="$KICKARR_ROOT"
export LITARR_SCRIPTS_DIR="$KICKARR_ROOT/scripts"
export LITARR_DISTRIBUTED_DIR="$KICKARR_ROOT/distributed"
export LITARR_NODE_API_PORT="${NODE_API_PORT:-8080}"
export WORKER_NAME="${WORKER_NAME:-$(hostname)}"
export KICKARR_ROLE="${KICKARR_ROLE:-orchestrator}"
export NODE_HOSTS="${NODE_HOSTS:-$(hostname)}"

echo "[node_api] listening on 0.0.0.0:${LITARR_NODE_API_PORT} (Tailscale reachable)"
exec python3 "$(dirname "$0")/node_api.py"
