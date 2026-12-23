#!/usr/bin/env bash
# Verify Telegram sends are bounded and remain best-effort using a local curl stub.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

cat > "$STUB_DIR/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TELEGRAM_CURL_LOG"
exit 7
EOF
chmod +x "$STUB_DIR/curl"

log_file="$STUB_DIR/requests.log"
if ! env PATH="$STUB_DIR:$PATH" TELEGRAM_CURL_LOG="$log_file" \
  TELEGRAM_TOKEN=test-token TELEGRAM_CHAT=test-chat \
  TELEGRAM_CONNECT_TIMEOUT=2 TELEGRAM_REQUEST_TIMEOUT=4 \
  bash "$HERE/telegram-notify.sh" "test message"; then
  echo "FAIL (notifier propagated curl failure)"
  exit 1
fi

if [ "$(wc -l < "$log_file")" != "2" ]; then
  echo "FAIL (expected two Telegram send attempts)"
  cat "$log_file"
  exit 1
fi
if [ "$(grep -Fc -- '--connect-timeout 2 --max-time 4' "$log_file")" != "2" ]; then
  echo "FAIL (expected bounded timeout flags on both Telegram requests)"
  cat "$log_file"
  exit 1
fi

zero_log="$STUB_DIR/zero-requests.log"
if ! env PATH="$STUB_DIR:$PATH" TELEGRAM_CURL_LOG="$zero_log" TELEGRAM_TOKEN=test-token TELEGRAM_CHAT=test-chat TELEGRAM_CONNECT_TIMEOUT=2 TELEGRAM_REQUEST_TIMEOUT=0 bash "$HERE/telegram-notify.sh" "test message"; then
  echo "FAIL (notifier propagated curl failure with zero request timeout)"
  exit 1
fi
if [ "$(wc -l < "$zero_log")" != "2" ] ||
  [ "$(grep -Fc -- '--connect-timeout 2 --max-time 15' "$zero_log")" != "2" ]; then
  echo "FAIL (zero Telegram request timeout did not fall back to bounded default)"
  cat "$zero_log"
  exit 1
fi

echo "Telegram notifier timeout tests passed."
