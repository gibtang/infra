#!/usr/bin/env bash
# Smoke test for coolify-deploy.sh using a stubbed curl.
#
# The stub mimics curl's -o <file> (body) + -w '%{http_code}' (stdout) contract.
# Behaviour is driven by env vars so each test can script the API:
#   STUB_TRIGGER_HTTP   status code for POST /api/v1/deploy        (default 200)
#   STUB_TRIGGER_BODY   body for POST /api/v1/deploy               (default deployment_uuid json)
#   STUB_STATUS_HTTP    status code for GET /api/v1/deployments/*  (default 200)
#   STUB_STATUS_BODY    body for GET /api/v1/deployments/*         (default finished)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trap 'rm -f "$HERE/curl" "$HERE/status-count" "$HERE/post-count" "$HERE/request-log" "$HERE/timeout-marker"' EXIT

make_stub_curl() {
  cat > "$HERE/curl" <<'EOF'
#!/usr/bin/env bash
out_file=""
fmt=""
method="GET"
connect_timeout=""
max_time=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    --connect-timeout) connect_timeout="$2"; shift 2 ;;
    --max-time) max_time="$2"; shift 2 ;;
    -H|-d|--data-urlencode) shift 2 ;;
    -s) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [ -n "${STUB_REQUEST_LOG:-}" ]; then
  printf '%s connect=%s max=%s\n' "$method" "$connect_timeout" "$max_time" >> "$STUB_REQUEST_LOG"
fi
if [ "$method" = "POST" ]; then
  if [ -n "${STUB_POST_COUNT_FILE:-}" ]; then
    post_count=0
    [ ! -f "$STUB_POST_COUNT_FILE" ] || post_count="$(cat "$STUB_POST_COUNT_FILE")"
    printf '%s' "$((post_count + 1))" > "$STUB_POST_COUNT_FILE"
  fi
  if [ -n "${STUB_TRIGGER_DELAY:-}" ]; then sleep "$STUB_TRIGGER_DELAY"; fi
  if [ "${STUB_TRIGGER_CURL_TIMEOUT:-0}" = "1" ]; then
    [ -n "$fmt" ] && echo "000"
    exit 28
  fi
  if [ "${STUB_TRIGGER_CURL_FAIL:-0}" = "1" ]; then
    [ -n "$fmt" ] && echo "000"
    exit 7
  fi
  body="${STUB_TRIGGER_BODY}"
  [ -n "$body" ] || body='{"message":"Deployment request queued.","deployment_uuid":"dep123"}'
  [ -n "$out_file" ] && printf '%s' "$body" > "$out_file"
  [ -n "$fmt" ] && echo "${STUB_TRIGGER_HTTP:-200}"
else
  status_poll_count=1
  if [ -n "${STUB_STATUS_COUNT_FILE:-}" ]; then
    status_poll_count=0
    [ ! -f "$STUB_STATUS_COUNT_FILE" ] || status_poll_count="$(cat "$STUB_STATUS_COUNT_FILE")"
    status_poll_count=$((status_poll_count + 1))
    printf '%s' "$status_poll_count" > "$STUB_STATUS_COUNT_FILE"
  fi
  case "$status_poll_count" in
    1) status_http="${STUB_STATUS_HTTP_1:-${STUB_STATUS_HTTP:-200}}"; body="${STUB_STATUS_BODY_1:-${STUB_STATUS_BODY:-}}" ;;
    2) status_http="${STUB_STATUS_HTTP_2:-${STUB_STATUS_HTTP:-200}}"; body="${STUB_STATUS_BODY_2:-${STUB_STATUS_BODY:-}}" ;;
    3) status_http="${STUB_STATUS_HTTP_3:-${STUB_STATUS_HTTP:-200}}"; body="${STUB_STATUS_BODY_3:-${STUB_STATUS_BODY:-}}" ;;
    4) status_http="${STUB_STATUS_HTTP_4:-${STUB_STATUS_HTTP:-200}}"; body="${STUB_STATUS_BODY_4:-${STUB_STATUS_BODY:-}}" ;;
    5) status_http="${STUB_STATUS_HTTP_5:-${STUB_STATUS_HTTP:-200}}"; body="${STUB_STATUS_BODY_5:-${STUB_STATUS_BODY:-}}" ;;
    *) status_http="${STUB_STATUS_HTTP:-200}"; body="${STUB_STATUS_BODY:-}" ;;
  esac
  [ -n "$body" ] || body='{"status":"finished"}'
  [ -n "$out_file" ] && printf '%s' "$body" > "$out_file"
  [ -n "$fmt" ] && echo "$status_http"
fi
exit 0
EOF
  chmod +x "$HERE/curl"
}

run_test() {
  local name="$1"; shift
  local expected_exit="$1"; shift
  echo -n "  $name ... "
  if "$@" > /tmp/out 2>&1; then
    actual_exit=0
  else
    actual_exit=$?
  fi
  if [ "$actual_exit" = "$expected_exit" ]; then
    echo "OK"
  else
    echo "FAIL (expected exit $expected_exit, got $actual_exit)"
    cat /tmp/out
    return 1
  fi
}

export PATH="$HERE:$PATH"

# Test 1: no uuid -> exit 2
make_stub_curl
run_test "no uuid argument" 2 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t bash "$HERE/coolify-deploy.sh"

# Test 2: missing token -> exit 3
make_stub_curl
run_test "missing token" 3 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN= bash "$HERE/coolify-deploy.sh" abc123

# Test 3: trigger 200 + poll finished -> exit 0
make_stub_curl
run_test "deploy finishes" 0 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 bash "$HERE/coolify-deploy.sh" abc123

# Test 4: trigger non-200 -> exit 4
make_stub_curl
run_test "trigger fails" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t STUB_TRIGGER_HTTP=500 bash "$HERE/coolify-deploy.sh" abc123

# Test 5: poll returns failed -> exit 4
make_stub_curl
run_test "deployment fails" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 STUB_STATUS_BODY='{"status":"failed"}' bash "$HERE/coolify-deploy.sh" abc123

# Test 6: poll returns cancelled -> exit 4
make_stub_curl
run_test "deployment cancelled" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 STUB_STATUS_BODY='{"status":"cancelled"}' bash "$HERE/coolify-deploy.sh" abc123

# Test 7: poll times out -> exit 5
make_stub_curl
run_test "deploy wait times out" 5 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=1 DEPLOY_TIMEOUT=1 STUB_STATUS_BODY='{"status":"in_progress"}' bash "$HERE/coolify-deploy.sh" abc123

# Test 8: trigger returns no deployment_uuid -> exit 4 without claiming success
make_stub_curl
run_test "trigger returns no deployment uuid" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t STUB_TRIGGER_BODY='{"message":"Deployment request queued."}' bash "$HERE/coolify-deploy.sh" abc123

# Test 9: preserve nested deployment_uuid responses
make_stub_curl
run_test "nested deployment uuid" 0 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 STUB_TRIGGER_BODY='{"deployments":[{"deployment_uuid":"dep123"}]}' bash "$HERE/coolify-deploy.sh" abc123

# Test 10: status endpoint unavailable -> fails closed after 3 attempts
make_stub_curl
rm -f "$HERE/status-count"
run_test "status endpoint unavailable" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 STUB_STATUS_HTTP=404 STUB_STATUS_COUNT_FILE="$HERE/status-count" bash "$HERE/coolify-deploy.sh" abc123
if [ "$(cat "$HERE/status-count")" != "3" ]; then
  echo "FAIL (expected 3 status polls before failing closed)"
  exit 1
fi

# Test 11: a successful poll resets consecutive status failures
make_stub_curl
rm -f "$HERE/status-count"
run_test "status polling retries consecutive failures" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 STUB_STATUS_COUNT_FILE="$HERE/status-count" STUB_STATUS_HTTP_1=404 STUB_STATUS_HTTP_2=200 STUB_STATUS_HTTP_3=404 STUB_STATUS_HTTP_4=404 STUB_STATUS_HTTP_5=404 STUB_STATUS_BODY='{"status":"in_progress"}' bash "$HERE/coolify-deploy.sh" abc123
if [ "$(cat "$HERE/status-count")" != "5" ]; then
  echo "FAIL (expected 5 status polls after a successful poll reset)"
  exit 1
fi

# Test 12: all UUIDs consume one shared deadline; an expired budget starts no later UUID.
make_stub_curl
rm -f "$HERE/status-count" "$HERE/post-count" "$HERE/request-log"
run_test "multiple UUIDs share the deadline" 5 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=1 DEPLOY_TIMEOUT=1 STUB_TRIGGER_DELAY=0.55 STUB_STATUS_COUNT_FILE="$HERE/status-count" STUB_POST_COUNT_FILE="$HERE/post-count" STUB_REQUEST_LOG="$HERE/request-log" STUB_STATUS_BODY='{"status":"in_progress"}' bash "$HERE/coolify-deploy.sh" abc123 def456
if [ "$(cat "$HERE/post-count")" != "1" ]; then
  echo "FAIL (expected one POST before the global deadline expired)"
  exit 1
fi
if ! awk '
  {
    connect = max = -1
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^connect=/) { split($i, field, "="); connect = field[2] + 0 }
      if ($i ~ /^max=/) { split($i, field, "="); max = field[2] + 0 }
    }
    if (connect < 0 || max < 0 || connect > 1 || max > 1) exit 1
  }
  END { if (NR != 2) exit 1 }
' "$HERE/request-log"; then
  echo "FAIL (expected each request timeout to be clamped to the one-second budget)"
  cat "$HERE/request-log"
  exit 1
fi

# Test 13: POST and GET both carry bounded curl timeouts.
make_stub_curl
rm -f "$HERE/request-log"
run_test "curl requests have timeouts" 0 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t POLL_INTERVAL=0 DEPLOY_TIMEOUT=20 COOLIFY_CONNECT_TIMEOUT=3 COOLIFY_REQUEST_TIMEOUT=8 STUB_REQUEST_LOG="$HERE/request-log" bash "$HERE/coolify-deploy.sh" abc123
if [ "$(wc -l < "$HERE/request-log")" != "2" ] ||
  ! grep -Fq 'POST connect=3.000 max=8.000' "$HERE/request-log" ||
  ! grep -Fq 'GET connect=3.000 max=8.000' "$HERE/request-log"; then
  echo "FAIL (expected bounded timeout options on POST and GET)"
  cat "$HERE/request-log"
  exit 1
fi

# Test 14: a curl/network failure on POST is ambiguous and is never retried.
make_stub_curl
rm -f "$HERE/post-count"
run_test "ambiguous POST is not repeated" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t STUB_TRIGGER_CURL_FAIL=1 STUB_POST_COUNT_FILE="$HERE/post-count" bash "$HERE/coolify-deploy.sh" abc123
if [ "$(cat "$HERE/post-count")" != "1" ]; then
  echo "FAIL (expected one ambiguous POST attempt)"
  exit 1
fi

# Test 15: reject executable/non-numeric deploy timeouts before arithmetic evaluation.
make_stub_curl
marker="$HERE/timeout-marker"
rm -f "$marker"
malicious_timeout="\$(touch \"$marker\")"
run_test "invalid deploy timeout rejected" 6 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t DEPLOY_TIMEOUT="$malicious_timeout" bash "$HERE/coolify-deploy.sh" abc123
if [ -e "$marker" ] || ! grep -Fq 'DEPLOY_TIMEOUT must be a nonnegative decimal integer' /tmp/out; then
  echo "FAIL (expected a clear validation error without evaluating DEPLOY_TIMEOUT)"
  exit 1
fi

# Test 16: zero Coolify request timeout is rejected before any request.
make_stub_curl
rm -f "$HERE/request-log"
run_test "zero Coolify request timeout rejected" 6 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t COOLIFY_REQUEST_TIMEOUT=0 STUB_REQUEST_LOG="$HERE/request-log" bash "$HERE/coolify-deploy.sh" abc123
if [ -e "$HERE/request-log" ]; then
  echo "FAIL (invalid request timeout reached curl)"
  exit 1
fi

# Test 17: a curl timeout with budget remaining is an unverified trigger failure.
make_stub_curl
rm -f "$HERE/post-count"
run_test "request timeout remains unverified" 4 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t STUB_TRIGGER_CURL_TIMEOUT=1 STUB_POST_COUNT_FILE="$HERE/post-count" bash "$HERE/coolify-deploy.sh" abc123
if [ "$(cat "$HERE/post-count")" != "1" ]; then
  echo "FAIL (expected one POST after request timeout)"
  exit 1
fi

# Test 18: a POST curl timeout at the global deadline returns timeout and starts no later UUID.
make_stub_curl
rm -f "$HERE/post-count"
run_test "POST timeout at deadline" 5 env COOLIFY_API_URL=https://x.example COOLIFY_API_TOKEN=t DEPLOY_TIMEOUT=1 STUB_TRIGGER_DELAY=1.1 STUB_TRIGGER_CURL_TIMEOUT=1 STUB_POST_COUNT_FILE="$HERE/post-count" bash "$HERE/coolify-deploy.sh" abc123 def456
if [ "$(cat "$HERE/post-count")" != "1" ]; then
  echo "FAIL (expected one POST at the expired global deadline)"
  exit 1
fi

echo "All tests passed."
