#!/usr/bin/env bash
# coolify-deploy.sh - trigger Coolify redeploy for one or more application UUIDs
# and wait until each deployment reaches a terminal state.
#
# Usage: coolify-deploy.sh <uuid> [<uuid> ...]
#
# Env:
#   COOLIFY_API_URL       Base URL (default: https://coolify-api.feedcode.dev)
#   COOLIFY_API_TOKEN     API token (required)
#   DEPLOY_TIMEOUT        Max seconds for the entire invocation (default: 900)
#   POLL_INTERVAL         Seconds between status polls (default: 10)
#   COOLIFY_CONNECT_TIMEOUT  Per-request curl connect timeout (default: 10)
#   COOLIFY_REQUEST_TIMEOUT Per-request curl timeout (default: 60)
#
# The POST /api/v1/deploy response carries a deployment_uuid; we poll
# GET /api/v1/deployments/<deployment_uuid> until the status is:
#   finished              -> success
#   failed|cancelled|error -> failure
# Unknown statuses keep polling. Missing IDs or an unavailable status endpoint
# fail closed because the deployment cannot be verified.
#
# Exits 0 if all deployments finished, non-zero otherwise:
#   2 = no UUID provided
#   3 = missing COOLIFY_API_TOKEN
#   4 = one or more deploys failed or could not be verified
#   5 = the invocation deadline expired
#   6 = invalid timeout configuration
set -euo pipefail

COOLIFY_API_URL="${COOLIFY_API_URL:-https://coolify-api.feedcode.dev}"
DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-900}"
POLL_INTERVAL="${POLL_INTERVAL:-10}"
COOLIFY_CONNECT_TIMEOUT="${COOLIFY_CONNECT_TIMEOUT:-10}"
COOLIFY_REQUEST_TIMEOUT="${COOLIFY_REQUEST_TIMEOUT:-60}"

# Normalize only after validating the decimal string; reject values too large
# to safely convert to milliseconds in Bash arithmetic.
if [[ ! "$DEPLOY_TIMEOUT" =~ ^[0-9]+$ ]]; then
  echo "ERROR: DEPLOY_TIMEOUT must be a nonnegative decimal integer" >&2
  exit 6
fi
timeout_digits="$DEPLOY_TIMEOUT"
while [ "${#timeout_digits}" -gt 1 ] && [ "${timeout_digits:0:1}" = "0" ]; do
  timeout_digits="${timeout_digits:1}"
done
if [ "${#timeout_digits}" -gt 12 ]; then
  echo "ERROR: DEPLOY_TIMEOUT is too large (maximum is 999999999999 seconds)" >&2
  exit 6
fi
DEPLOY_TIMEOUT="$timeout_digits"

positive_timeout() {
  awk -v value="$1" 'BEGIN {
    if (value !~ /^[0-9]+([.][0-9]+)?$/ || value + 0 <= 0) exit 1
  }'
}
if ! positive_timeout "$COOLIFY_REQUEST_TIMEOUT"; then
  echo "ERROR: COOLIFY_REQUEST_TIMEOUT must be a positive number of seconds" >&2
  exit 6
fi

if [ $# -eq 0 ]; then
  echo "Usage: $0 <uuid> [<uuid> ...]" >&2
  exit 2
fi

if [ -z "${COOLIFY_API_TOKEN:-}" ]; then
  echo "ERROR: COOLIFY_API_TOKEN is not set" >&2
  exit 3
fi

# Convert Bash's real-time clock to milliseconds without an external process.
now_ms() {
  local now_us="${EPOCHREALTIME/./}"
  printf '%s' "$((now_us / 1000))"
}

remaining_ms() {
  printf '%s' "$((DEADLINE_MS - $(now_ms)))"
}
DEADLINE_MS=$(($(now_ms) + DEPLOY_TIMEOUT * 1000))

# Return the smaller of a configured timeout and the remaining budget.
bounded_timeout() { # <configured-seconds> <remaining-ms>
  awk -v configured="$1" -v remaining_ms="$2" '
    BEGIN {
      remaining = remaining_ms / 1000
      timeout = configured + 0
      if (timeout > remaining) timeout = remaining
      if (timeout < 0.001) timeout = 0.001
      printf "%.3f", timeout
    }
  '
}

# Print one field of a JSON document to stdout; exit non-zero when absent.
json_field() { # <json> <field>
  printf '%s' "$1" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
v = data.get(sys.argv[1])
if v is None:
    sys.exit(1)
print(v)
' "$2" 2>/dev/null
}

# HTTP request against the Coolify API. Prints the status code to stdout;
# writes the response body to HTTP_BODY_FILE.
HTTP_BODY_FILE="$(mktemp)"
trap 'rm -f "$HTTP_BODY_FILE"' EXIT

http() { # <GET|POST> <url> [json-body]
  local method="$1" url="$2" body="${3-}" code remaining connect_timeout request_timeout
  remaining="$(remaining_ms)"
  if (( remaining <= 0 )); then
    printf 'TIMEOUT'
    return 0
  fi
  : > "$HTTP_BODY_FILE"
  connect_timeout="$(bounded_timeout "$COOLIFY_CONNECT_TIMEOUT" "$remaining")"
  request_timeout="$(bounded_timeout "$COOLIFY_REQUEST_TIMEOUT" "$remaining")"
  if [ "$method" = "POST" ]; then
    if code="$(curl --connect-timeout "$connect_timeout" --max-time "$request_timeout" \
      -s -o "$HTTP_BODY_FILE" -w '%{http_code}' -X POST "$url" \
      -H "Authorization: Bearer ${COOLIFY_API_TOKEN}" \
      -H 'Content-Type: application/json' \
      -d "$body")"; then
      :
    else
      local curl_rc=$?
      # A request timeout at the overall deadline is a deployment timeout;
      # a curl failure while budget remains is an unverified trigger.
      code="000"
      if [ "$curl_rc" -eq 28 ] && (( $(remaining_ms) <= 0 )); then
        code="TIMEOUT"
      fi
    fi
  else
    if code="$(curl --connect-timeout "$connect_timeout" --max-time "$request_timeout" \
      -s -o "$HTTP_BODY_FILE" -w '%{http_code}' "$url" \
      -H "Authorization: Bearer ${COOLIFY_API_TOKEN}")"; then
      :
    else
      code="000"
    fi
  fi
  printf '%s' "${code:-000}"
}

wait_for_deployment() { # <deployment_uuid> -> 0 finished | 1 failed/unverified | 2 timed out
  local dep_uuid="$1" start_ms status poll_fails=0 code remaining elapsed
  start_ms="$(now_ms)"
  status="n/a"
  while true; do
    remaining="$(remaining_ms)"
    if (( remaining <= 0 )); then
      echo "    ERROR: timed out after ${DEPLOY_TIMEOUT}s waiting for ${dep_uuid} (last status: ${status})" >&2
      return 2
    fi
    code="$(http GET "${COOLIFY_API_URL}/api/v1/deployments/${dep_uuid}")"
    if [ "$code" = "TIMEOUT" ] || (( $(remaining_ms) <= 0 )); then
      echo "    ERROR: timed out after ${DEPLOY_TIMEOUT}s waiting for ${dep_uuid} (last status: ${status})" >&2
      return 2
    fi
    if [ "$code" = "200" ]; then
      poll_fails=0
      status="$(json_field "$(cat "$HTTP_BODY_FILE")" status || true)"
      status="${status:-unknown}"
      elapsed=$((($(now_ms) - start_ms) / 1000))
      echo "    ${dep_uuid}: status=${status} waited=${elapsed}s"
      case "$status" in
        finished)
          return 0 ;;
        failed|cancelled|error)
          echo "    ERROR: deployment ${dep_uuid} ended with status '${status}'" >&2
          return 1 ;;
      esac
    else
      poll_fails=$((poll_fails + 1))
      echo "    WARN: status poll for ${dep_uuid} returned HTTP ${code} (attempt ${poll_fails})" >&2
      if [ "$poll_fails" -ge 3 ]; then
        echo "    ERROR: status endpoint unavailable; cannot verify deployment ${dep_uuid}" >&2
        return 1
      fi
    fi
    remaining="$(remaining_ms)"
    if (( remaining <= 0 )); then
      echo "    ERROR: timed out after ${DEPLOY_TIMEOUT}s waiting for ${dep_uuid} (last status: ${status})" >&2
      return 2
    fi
    local sleep_for
    sleep_for="$(bounded_timeout "$POLL_INTERVAL" "$remaining")"
    if [ "$sleep_for" != "0.000" ]; then
      sleep "$sleep_for"
    fi
  done
}

fail=0
for uuid in "$@"; do
  if (( $(remaining_ms) <= 0 )); then
    echo "  ERROR: invocation timed out after ${DEPLOY_TIMEOUT}s; not starting ${uuid}" >&2
    fail=5
    break
  fi

  code="$(http POST "${COOLIFY_API_URL}/api/v1/deploy" "{\"uuid\":\"${uuid}\"}")"
  if [ "$code" = "TIMEOUT" ]; then
    echo "  ERROR: invocation timed out before starting deploy for ${uuid}" >&2
    fail=5
    break
  fi
  body="$(cat "$HTTP_BODY_FILE")"
  echo "  ${uuid} -> HTTP ${code}: ${body}"
  if [ "$code" != "200" ]; then
    echo "  ERROR: deploy trigger for ${uuid} was not verified (HTTP ${code}); not retrying POST" >&2
    if [ "$fail" -lt 4 ]; then fail=4; fi
    continue
  fi
  dep_uuid="$(json_field "$body" deployment_uuid || true)"
  if [ -z "$dep_uuid" ]; then
    # Newer Coolify wraps the queue response: {"deployments":[{"deployment_uuid":...}]}
    dep_uuid="$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
deps = data.get("deployments")
if isinstance(deps, list) and deps:
    v = deps[0].get("deployment_uuid")
    if v:
        print(v)
' 2>/dev/null || true)"
  fi
  if [ -z "$dep_uuid" ]; then
    echo "  ERROR: deploy trigger returned no deployment_uuid; cannot verify ${uuid}" >&2
    if [ "$fail" -lt 4 ]; then fail=4; fi
    continue
  fi
  echo "  waiting for deployment ${dep_uuid} (invocation timeout ${DEPLOY_TIMEOUT}s)..."
  rc=0
  wait_for_deployment "$dep_uuid" || rc=$?
  if [ "$rc" = "2" ]; then
    fail=5
  elif [ "$rc" != "0" ] && [ "$fail" -lt 4 ]; then
    fail=4
  fi
done
exit $fail
