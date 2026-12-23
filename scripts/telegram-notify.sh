#!/usr/bin/env bash
# telegram-notify.sh - send a message to Telegram.
#
# Usage: telegram-notify.sh "<message>"
#
# Env:
#   TELEGRAM_TOKEN            Bot token (if unset: silent no-op)
#   TELEGRAM_CHAT             Primary chat ID (if unset: silent no-op)
#   TELEGRAM_CONNECT_TIMEOUT  curl connect timeout in seconds (default: 5)
#   TELEGRAM_REQUEST_TIMEOUT  curl request timeout in seconds (default: 15; invalid/nonpositive values use the default)
#
# Always sends to BOTH the primary chat AND the agent group -1003669787601
# (matches the Jenkins tg() function for the "Mecha Unlimited" builder group).
#
# Never fails the pipeline - Telegram is best-effort notification only.
set -uo pipefail

msg="${1:-}"
agent_chat="-1003669787601"
connect_timeout="${TELEGRAM_CONNECT_TIMEOUT:-5}"
request_timeout_default=15
request_timeout="${TELEGRAM_REQUEST_TIMEOUT:-$request_timeout_default}"
if ! awk -v value="$request_timeout" 'BEGIN {
  if (value !~ /^[0-9]+([.][0-9]+)?$/ || value + 0 <= 0) exit 1
}'; then
  request_timeout="$request_timeout_default"
fi

if [ -z "${TELEGRAM_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT:-}" ]; then
  exit 0
fi

send_one() {
  local chat="$1"
  curl --connect-timeout "$connect_timeout" --max-time "$request_timeout" \
    -s -o /dev/null \
    -X POST "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
    -d chat_id="$chat" \
    --data-urlencode text="$msg" \
    -d parse_mode=HTML \
    -d disable_web_page_preview=true \
    || true
}

send_one "$TELEGRAM_CHAT"
send_one "$agent_chat"
