#!/usr/bin/env bash
# litarr — example configuration (copy to config.sh and fill in secrets)
# Never commit config.sh — it contains credentials.
set -euo pipefail

# --- Directory layout -------------------------------------------------------
KICKARR_ROOT="${KICKARR_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
STORAGE_DIR="$KICKARR_ROOT/storage"
CHUNKS_DIR="$KICKARR_ROOT/chunks"
LOCKS_DIR="$KICKARR_ROOT/.locks"
QUEUE_FILE="$KICKARR_ROOT/queue.txt"
DONE_LOG="$KICKARR_ROOT/done.log"
FAIL_LOG="$KICKARR_ROOT/fail.log"
MANIFEST="$KICKARR_ROOT/manifest.jsonl"

# --- Telegram add-on (tg_upload_stream, separate repo) ----------------------
TG_UPLOAD="$KICKARR_ROOT/bin/tg_upload_stream"

# Telegram MTProto credentials (from my.telegram.org/apps)
TG_CHAT_ID=""              # numeric chat/channel ID for uploads
TELEGRAM_API_ID=""         # from my.telegram.org
TELEGRAM_API_HASH=""       # from my.telegram.org

# --- Telegram Bot API (notifications + webui monitoring) --------------------
TELEGRAM_BOT_TOKEN=""      # from @BotFather
TELEGRAM_CHAT_ID=""        # numeric chat ID for notifications (separate channel ok)

# --- Limits -----------------------------------------------------------------
MIN_FREE_GB="${MIN_FREE_GB:-2}"
CHUNK_SIZE_MIB="${CHUNK_SIZE_MIB:-1900}"   # stay under 2 GB Telegram cap

# --- Kick streamers to discover (space separated) ---------------------------
STREAMERS="${STREAMERS:-purplebixi xqc trainwreckstv}"

# --- Streamer priority (higher number = discovered/uploaded first) ----------
# Format: STREAMER_PRIORITY_<STREAMER_UPPERCASE_WITH_UNDERSCORES>=<int>
STREAMER_PRIORITY_DEFAULT="${STREAMER_PRIORITY_DEFAULT:-50}"
# Example: STREAMER_PRIORITY_XQC=90

# --- Retry / rate limiting --------------------------------------------------
# Max retry attempts per hour per task (token bucket refills on the hour).
RETRY_TOKENS_PER_HOUR="${RETRY_TOKENS_PER_HOUR:-5}"
# Purge tasks older than this many days (kick deletes VODs after ~30 days).
MAX_AGE_DAYS="${MAX_AGE_DAYS:-30}"

# --- Distributed settings (Tailscale-first) ---------------------------------
# This node's role: "orchestrator" or "worker"
KICKARR_ROLE="${KICKARR_ROLE:-orchestrator}"

# This node's name (defaults to hostname)
WORKER_NAME="${WORKER_NAME:-$(hostname)}"

# Comma-separated list of all nodes in the cluster (Tailscale IPs or hostnames)
# Set via env: NODE_HOSTS="100.64.0.2,100.64.0.3"
NODE_HOSTS="${NODE_HOSTS:-$(hostname)}"

# Per-node priority for leader election (lower = higher priority).
# Set via env: NODE_PRIORITY_PI1=10 NODE_PRIORITY_PI2=20
NODE_PRIORITY_DEFAULT="${NODE_PRIORITY_DEFAULT:-100}"

# How many minutes before a leader heartbeat is considered stale
HEARTBEAT_STALE_MIN="${HEARTBEAT_STALE_MIN:-10}"

# How many minutes before a claimed task is considered orphaned (auto-recover)
CLAIM_STALE_MIN="${CLAIM_STALE_MIN:-10}"

# Port for the node_api HTTP extension (webui talks to this over Tailscale)
NODE_API_PORT="${NODE_API_PORT:-8080}"

# Port for the webui extension (if running locally)
WEBUI_PORT="${WEBUI_PORT:-3000}"

# State replication: which files to rsync from the leader
STATE_DIR="${STATE_DIR:-$KICKARR_ROOT}"
STATE_FILES="${STATE_FILES:-manifest.jsonl done.log fail.log queue.txt}"
RSYNC_OPTS="${RSYNC_OPTS:--avz --delete --ignore-errors}"

# Ensure directories exist
mkdir -p "$STORAGE_DIR" "$CHUNKS_DIR" "$LOCKS_DIR"

export \
  KICKARR_ROOT KICKARR_ROLE WORKER_NAME \
  STORAGE_DIR CHUNKS_DIR LOCKS_DIR QUEUE_FILE DONE_LOG FAIL_LOG MANIFEST \
  TG_UPLOAD \
  TG_CHAT_ID TELEGRAM_API_ID TELEGRAM_API_HASH \
  TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID \
  MIN_FREE_GB CHUNK_SIZE_MIB \
  STREAMERS \
  STREAMER_PRIORITY_DEFAULT \
  RETRY_TOKENS_PER_HOUR MAX_AGE_DAYS \
  NODE_HOSTS NODE_PRIORITY_DEFAULT HEARTBEAT_STALE_MIN CLAIM_STALE_MIN \
  NODE_API_PORT WEBUI_PORT \
  STATE_DIR STATE_FILES RSYNC_OPTS
