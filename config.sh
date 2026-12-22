#!/usr/bin/env bash
# KickArr v1 — central configuration (single Pi, cron-driven, zero-daemon)
set -euo pipefail

# Resolve repo root from this file's location so the tree is relocatable.
KICKARR_ROOT="${KICKARR_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# --- Directory layout -------------------------------------------------------
STORAGE_DIR="$KICKARR_ROOT/storage"        # local VOD staging (USB recommended)
CHUNKS_DIR="$KICKARR_ROOT/chunks"          # temp chunks (deleted after upload)
LOCKS_DIR="$KICKARR_ROOT/.locks"
QUEUE_FILE="$KICKARR_ROOT/queue.txt"       # pending VOD URLs (one per line)
DONE_LOG="$KICKARR_ROOT/done.log"          # completed VOD URLs (skip on rediscovery)
FAIL_LOG="$KICKARR_ROOT/fail.log"          # failed URLs + timestamp
MANIFEST="$KICKARR_ROOT/manifest.jsonl"    # JSONL: one line per VOD/chunk state change

# --- Telegram (C MTProto uploader, streams from stdin) ----------------------
TG_UPLOAD="$KICKARR_ROOT/bin/tg_upload_stream"
TG_UPLOAD_KEYS="$KICKARR_ROOT/c/keys"      # dc1.pem..dc5.pem (populate before use)

# TODO: fill these in (env override OK)
TG_CHAT_ID="${TG_CHAT_ID:-}"
TELEGRAM_API_ID="${TELEGRAM_API_ID:-}"
TELEGRAM_API_HASH="${TELEGRAM_API_HASH:-}"

# --- Limits -----------------------------------------------------------------
MIN_FREE_GB="${MIN_FREE_GB:-2}"
CHUNK_SIZE_MIB="${CHUNK_SIZE_MIB:-1900}"   # stay under 2 GB Telegram cap

# --- Kick streamers to discover (space separated) ---------------------------
# TODO: e.g. STREAMERS="xqc pokimane"
STREAMERS="${STREAMERS:-purplebixi}"

# Ensure directories exist
mkdir -p "$STORAGE_DIR" "$CHUNKS_DIR" "$LOCKS_DIR"

export \
  KICKARR_ROOT \
  STORAGE_DIR CHUNKS_DIR LOCKS_DIR QUEUE_FILE DONE_LOG FAIL_LOG MANIFEST \
  TG_UPLOAD TG_UPLOAD_KEYS \
  TG_CHAT_ID TELEGRAM_API_ID TELEGRAM_API_HASH \
  MIN_FREE_GB CHUNK_SIZE_MIB \
  STREAMERS
