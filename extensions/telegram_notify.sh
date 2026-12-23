#!/usr/bin/env bash
# litarr extension: telegram_notify
# Telegram add-on — sends a text message via the Telegram Bot API.
# Add-on contract: message text as $1 or on stdin; replies with JSON on stdout.
# Usage: ./extensions/telegram_notify.sh "hello world"
#   or:  echo "hello world" | ./extensions/telegram_notify.sh
# Env:   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID
set -uo pipefail

TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

message=""
if [[ $# -gt 0 ]]; then
  message="$1"
else
  message="$(cat)"
fi

if [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" || -z "$message" ]]; then
  printf '{"ok":false,"error":"missing TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, or message"}\n'
  exit 1
fi

# Minimal URL-encode for query string (safe enough for typical status text).
encoded="$(printf '%s' "$message" | sed 's/ /%20/g; s/!/%21/g; s/#/%23/g; s/\$/%24/g; s/&/%26/g; s/'\''/%27/g; s/(/%28/g; s/)/%29/g; s/*/%2a/g; s/:/%3a/g; s/;/%3b/g; s/@/%40/g; s/,/%2c/g')"

response="$(curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
  -d "chat_id=${TELEGRAM_CHAT_ID}" \
  -d "text=${encoded}" \
  -d "parse_mode=HTML" 2>/dev/null || true)"

if [[ -z "$response" ]]; then
  printf '{"ok":false,"error":"curl request failed"}\n'
  exit 1
fi

printf '%s\n' "$response"
