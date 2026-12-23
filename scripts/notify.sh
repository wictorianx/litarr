#!/usr/bin/env bash
# KickArr v1 — notify.sh
# Sends a notification via the telegram_notify add-on.
# Usage: ./scripts/notify.sh "Upload complete: vod=abc123"
#   or:  echo "Upload complete" | ./scripts/notify.sh
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/notify.lock"
exec 7>"$LOCK"
flock 7

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

addon="$(dirname "$0")/../extensions/telegram_notify.sh"
if [[ ! -x "$addon" ]]; then
  echo "[$(now_ts)] telegram_notify add-on not found: $addon" >> "$FAIL_LOG"
  exit 1
fi

if [[ $# -gt 0 ]]; then
  response="$("$addon" "$*" 2>&1)" || true
else
  response="$("$addon" 2>&1)" || true
fi

if printf '%s' "$response" | grep -q '"ok":true'; then
  echo "[$(now_ts)] notification sent"
else
  echo "[$(now_ts)] notification failed: $response" >> "$FAIL_LOG"
  exit 1
fi
