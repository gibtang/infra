#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/runner-monitor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/config"
printf 'example/runner-repo\n' >"$TMP/config/repos"
export RUNNER_MONITOR_REPOS_FILE="$TMP/config/repos"
export TELEGRAM_TOKEN=test-token TELEGRAM_CHAT=test-chat
export TELEGRAM_CAPTURE="$TMP/telegram.log"
: >"$TELEGRAM_CAPTURE"

cat >"$TMP/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == api && "$#" -eq 2 ]] || exit 2
mode="${STUB_MODE:-offline}"
[[ "$mode" != slow ]] || exec sleep 2
if [[ "$mode" == slow_notify ]]; then sleep 1; fi
route="$2"
page="${route##*&page=}"

if [[ "$route" == *actions/runs\?status=queued\&* ]]; then
  case "$mode" in
    noqueue|drain|inprogress) printf '{"total_count":0,"workflow_runs":[]}\n' ;;
    nonactionable)
      printf '{"total_count":3,"workflow_runs":[{"id":201,"status":"pending","created_at":"2000-01-01T00:00:00Z"},{"id":202,"status":"waiting","created_at":"2000-01-01T00:00:00Z"},{"id":203,"status":"completed","conclusion":"cancelled","created_at":"2000-01-01T00:00:00Z"}]}\n'
      ;;
    many_runs)
      printf '{"total_count":2,"workflow_runs":[{"id":123,"status":"queued","created_at":"2000-01-01T00:00:00Z"},{"id":124,"status":"queued","created_at":"2000-01-01T00:00:00Z"}]}\n'
      ;;
    paginated)
      if [[ "$page" == 1 ]]; then
        printf '{"total_count":2,"workflow_runs":[{"id":123,"status":"queued","created_at":"2000-01-01T00:00:00Z"}]}\n'
      else
        printf '{"total_count":2,"workflow_runs":[{"id":124,"status":"queued","created_at":"2000-01-01T00:00:00Z"}]}\n'
      fi
      ;;
    *) printf '{"total_count":1,"workflow_runs":[{"id":123,"status":"queued","created_at":"2000-01-01T00:00:00Z"}]}\n' ;;
  esac
elif [[ "$route" == *actions/runs\?status=in_progress\&* ]]; then
  if [[ "$mode" == inprogress ]]; then
    printf '{"total_count":1,"workflow_runs":[{"id":124,"status":"in_progress","created_at":"2000-01-01T00:00:00Z"}]}\n'
  else
    printf '{"total_count":0,"workflow_runs":[]}\n'
  fi
elif [[ "$route" == *actions/runs\?status=pending\&* ]]; then
  if [[ "$mode" == nonactionable ]]; then
    printf '{"total_count":1,"workflow_runs":[{"id":201,"status":"pending","created_at":"2000-01-01T00:00:00Z"}]}\n'
  else
    printf '{"total_count":0,"workflow_runs":[]}\n'
  fi
elif [[ "$route" == *actions/runners\?* ]]; then
  [[ "$mode" != api_error ]] || exit 1
  case "$mode" in
    noqueue|drain|matched|healthy)
      printf '{"total_count":1,"runners":[{"id":1,"runner_group_id":7,"runner_group_name":"workers","name":"runner","status":"online","busy":false,"labels":[{"name":"SELF-HOSTED"},{"name":"Linux"},{"name":"X64"}]}]}\n'
      ;;
    partial)
      printf '{"total_count":1,"runners":[{"id":1,"runner_group_id":7,"name":"runner","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"}]}]}\n'
      ;;
    mixed_unknown)
      printf '{"total_count":1,"runners":[{"id":1,"name":"runner","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      ;;
    wrong_group)
      printf '{"total_count":1,"runners":[{"id":1,"runner_group_id":8,"name":"runner","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      ;;
    unknown_group)
      printf '{"total_count":1,"runners":[{"id":1,"name":"runner","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      ;;
    paginated)
      if [[ "$page" == 1 ]]; then
        printf '{"total_count":2,"runners":[{"id":1,"runner_group_id":7,"status":"offline","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      else
        printf '{"total_count":2,"runners":[{"id":2,"runner_group_id":7,"status":"offline","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      fi
      ;;
    *)
      printf '{"total_count":1,"runners":[{"id":1,"runner_group_id":7,"name":"runner","status":"offline","busy":false,"labels":[{"name":"self-hosted"},{"name":"linux"},{"name":"x64"}]}]}\n'
      ;;
  esac
elif [[ "$route" == *actions/runs/123/jobs\?* ]]; then
  if [[ "$mode" == mixed_unknown ]]; then
    printf '{"total_count":2,"jobs":[{"id":17,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64","gpu"],"runner_group_id":7,"runner_group_name":"workers"},{"id":18,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7,"runner_group_name":"workers"}]}\n'
  elif [[ "$mode" == hosted ]]; then
    printf '{"total_count":1,"jobs":[{"id":20,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["ubuntu-latest"]}]}\n'
  elif [[ "$mode" == invalid_status ]]; then
    printf '{"total_count":1,"jobs":[{"id":21,"status":"queued-ish","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7}]}\n'
  elif [[ "$mode" == paginated ]]; then
    if [[ "$page" == 1 ]]; then
      printf '{"total_count":2,"jobs":[{"id":7,"status":"completed","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7}]}\n'
    else
      printf '{"total_count":2,"jobs":[{"id":8,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7}]}\n'
    fi
  elif [[ "$mode" == inprogress ]]; then
    printf '{"total_count":2,"jobs":[{"id":8,"status":"in_progress","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7},{"id":9,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7}]}\n'
  else
    printf '{"total_count":1,"jobs":[{"id":7,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7,"runner_group_name":"workers"}]}\n'
  fi
elif [[ "$route" == *actions/runs/124/jobs\?* ]]; then
  if [[ "$mode" == inprogress ]]; then
    printf '{"total_count":2,"jobs":[{"id":8,"status":"in_progress","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7},{"id":9,"status":"queued","created_at":"2000-01-01T00:00:00Z","labels":["self-hosted","linux","x64"],"runner_group_id":7}]}\n'
  else
    printf '{"total_count":0,"jobs":[]}\n'
  fi
else
  exit 2
fi
GH_STUB

cat >"$TMP/bin/curl" <<'CURL_STUB'
#!/usr/bin/env bash
set -euo pipefail
message=""
while (($#)); do
  if [[ "$1" == --data-urlencode ]]; then
    shift
    message="${1#text=}"
  fi
  shift
done
printf '%s\n' "$message" >>"$TELEGRAM_CAPTURE"
CURL_STUB
chmod +x "$TMP/bin/gh" "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
count_notifications() { wc -l <"$TELEGRAM_CAPTURE" | tr -d '[:space:]'; }
run_monitor() {
  local state="$1" mode="$2"
  shift 2
  env STUB_MODE="$mode" XDG_STATE_HOME="$TMP/state-$state" bash "$SCRIPT" "$@"
}
assert_no_literal_newline_escape() {
  [[ "$1" != *'\n'* ]] || fail "$2 printed a literal backslash-n instead of a newline"
}

# Offline aged queues alert once; in-progress workflows are scanned for queued siblings.
alert_output="$(run_monitor episode offline 2>&1)"
assert_no_literal_newline_escape "$alert_output" 'outage alert diagnostic'
[[ "$(count_notifications)" == 2 ]] || fail 'offline queue did not alert once'
grep -q 'Runner queue outage' "$TELEGRAM_CAPTURE" || fail 'outage notification missing'
run_monitor episode offline >/dev/null
[[ "$(count_notifications)" == 2 ]] || fail 'repeated outage was not deduplicated'
run_monitor in-progress inprogress >/dev/null
[[ "$(count_notifications)" == 4 ]] || fail 'queued sibling of an in-progress run was missed'

# Online capacity alone is not recovery while queued jobs remain; a complete drain recovers once.
run_monitor episode matched >/dev/null
[[ "$(count_notifications)" == 4 ]] || fail 'queued jobs caused premature recovery'
recovery_output="$(run_monitor episode noqueue 2>&1)"
assert_no_literal_newline_escape "$recovery_output" 'recovery diagnostic'
[[ "$(count_notifications)" == 6 ]] || fail 'queue drain did not send one recovery'
run_monitor episode noqueue >/dev/null
[[ "$(count_notifications)" == 6 ]] || fail 'queue-drained recovery was not deduplicated'

# Pending, approval-waiting and superseded runs are ignored.
before="$(count_notifications)"
run_monitor nonactionable nonactionable >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'non-actionable statuses caused an alert'

# GitHub-hosted jobs do not alert or block a self-hosted queue recovery.
run_monitor hosted hosted >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'GitHub-hosted queue caused an alert'
run_monitor hosted offline >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'self-hosted outage was not recorded'
run_monitor hosted hosted >/dev/null
[[ "$(count_notifications)" == "$((before + 4))" ]] || fail 'GitHub-hosted queue blocked recovery'
before="$(count_notifications)"

# Labels are case-insensitive, but all labels and the eligible runner group must match.
run_monitor matching matched >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'case-insensitive matching runner did not suppress an alert'
run_monitor partial partial >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'partial label match suppressed an alert'
before="$(count_notifications)"
run_monitor wrong-group wrong_group >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'runner from a different group was treated as eligible'

# When matching labels exist but group eligibility is unknown, preserve the episode state.
run_monitor unknown-group offline >/dev/null
before="$(count_notifications)"
if unknown_output="$(run_monitor unknown-group unknown_group 2>&1)"; then
  fail 'unknown runner-group eligibility unexpectedly succeeded'
fi
assert_no_literal_newline_escape "$unknown_output" 'unknown-group diagnostic'
[[ "$unknown_output" == *'capacity unknown'* ]] || fail 'unknown-group diagnostic was missing'
[[ "$(count_notifications)" == "$before" ]] || fail 'unknown group eligibility sent a recovery'
run_monitor unknown-group offline >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'unknown group eligibility cleared the outage episode'

# A confirmed outage still alerts when another queued job has unknown group eligibility.
before="$(count_notifications)"
if mixed_output="$(run_monitor mixed mixed_unknown 2>&1)"; then
  fail 'mixed group eligibility unexpectedly reported a complete scan'
fi
assert_no_literal_newline_escape "$mixed_output" 'mixed-capacity diagnostic'
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'unknown sibling suppressed a confirmed outage alert'
if run_monitor mixed unknown_group >/dev/null 2>&1; then
  fail 'unknown runner-group eligibility unexpectedly succeeded'
fi
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'unknown group eligibility sent a recovery'
run_monitor mixed offline >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'unknown group eligibility cleared the outage episode'

# Invalid job statuses must preserve an active episode.
run_monitor invalid-status offline >/dev/null
before="$(count_notifications)"
if run_monitor invalid-status invalid_status >/dev/null 2>&1; then
  fail 'invalid job status unexpectedly succeeded'
fi
[[ "$(count_notifications)" == "$before" ]] || fail 'invalid job status sent a recovery'
run_monitor invalid-status offline >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'invalid job status cleared the active episode'

# API failure does not report recovery or clear state.
run_monitor api-outage offline >/dev/null
before="$(count_notifications)"
if scan_incomplete_output="$(run_monitor api-outage api_error 2>&1)"; then
  fail 'API failure unexpectedly succeeded'
fi
assert_no_literal_newline_escape "$scan_incomplete_output" 'scan-incomplete diagnostic'
[[ "$(count_notifications)" == "$before" ]] || fail 'API error sent a recovery notification'
run_monitor api-outage offline >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'API error cleared the active episode'

# State persistence failure must not send an alert or recovery.
repo_key="$(printf 'example/runner-repo' | sha256sum | cut -d' ' -f1)"
mkdir -p "$TMP/state-write-fail/runner-monitor/$repo_key.state"
before="$(count_notifications)"
if write_failure_output="$(run_monitor write-fail offline 2>&1)"; then
  fail 'state write failure unexpectedly succeeded'
fi
assert_no_literal_newline_escape "$write_failure_output" 'state-persistence diagnostic'
[[ "$(count_notifications)" == "$before" ]] || fail 'state write failure sent a notification'

# Dry-run prints its transition without sending or persisting it.
before="$(count_notifications)"
dry_output="$(run_monitor dry-run dry_run --dry-run)"
[[ "$dry_output" == *'would alert'* ]] || fail 'dry-run did not print its intended transition'
[[ "$(count_notifications)" == "$before" ]] || fail 'dry-run sent a notification'
[[ ! -e "$TMP/state-dry-run/runner-monitor" ]] || fail 'dry-run wrote monitor state'

run_monitor dry-recovery offline >/dev/null
before="$(count_notifications)"
dry_recovery_output="$(run_monitor dry-recovery noqueue --dry-run)"
[[ "$dry_recovery_output" == *'would recover repo_key='* ]] || fail 'dry-run recovery did not print its intended transition'
assert_no_literal_newline_escape "$dry_recovery_output" 'dry-run recovery output'
[[ "$(count_notifications)" == "$before" ]] || fail 'dry-run recovery sent a notification'
run_monitor dry-run dry_run >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'dry-run suppressed the later real alert'

# Pagination is followed for run, job and runner collections.
before="$(count_notifications)"
env STUB_MODE=paginated XDG_STATE_HOME="$TMP/state-paginated" RUNNER_MONITOR_PAGE_SIZE=1 bash "$SCRIPT" >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'paginated queued job was missed'

# A per-repository lookup cap leaves the active state unchanged.
run_monitor capped offline >/dev/null
before="$(count_notifications)"
if env STUB_MODE=many_runs XDG_STATE_HOME="$TMP/state-capped" RUNNER_MONITOR_MAX_RUN_LOOKUPS=1 bash "$SCRIPT" >/dev/null 2>&1; then
  fail 'run lookup cap was not enforced'
fi
[[ "$(count_notifications)" == "$before" ]] || fail 'run lookup cap reported recovery'
run_monitor capped offline >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'run lookup cap cleared active state'

# Insufficient notification reserve must not persist an outage transition.
before="$(count_notifications)"
if env STUB_MODE=slow_notify XDG_STATE_HOME="$TMP/state-notification-deadline" RUNNER_MONITOR_SCAN_TIMEOUT_SECONDS=14 bash "$SCRIPT" >/dev/null 2>&1; then
  fail 'notification reserve deadline was not enforced'
fi
[[ "$(count_notifications)" == "$before" ]] || fail 'insufficient notification reserve sent a notification'
run_monitor notification-deadline offline >/dev/null
[[ "$(count_notifications)" == "$((before + 2))" ]] || fail 'unattempted transition was persisted'

# The total scan deadline prevents an unbounded API call and preserves prior state.
run_monitor deadline offline >/dev/null
before="$(count_notifications)"
if env STUB_MODE=slow XDG_STATE_HOME="$TMP/state-deadline" RUNNER_MONITOR_SCAN_TIMEOUT_SECONDS=1 bash "$SCRIPT" >/dev/null 2>&1; then
  fail 'scan deadline was not enforced'
fi
[[ "$(count_notifications)" == "$before" ]] || fail 'scan deadline reported recovery'
run_monitor deadline offline >/dev/null
[[ "$(count_notifications)" == "$before" ]] || fail 'scan deadline cleared active state'

# Metrics older than eight days are pruned.
metrics_dir="$TMP/state-metrics/runner-monitor"
mkdir -p "$metrics_dir"
old="$(($(date +%s) - 9 * 24 * 60 * 60))"
printf '%s\told-repo-key\t900\t1\t0\t0\t0\toutage\n' "$old" >"$metrics_dir/metrics.tsv"
run_monitor metrics noqueue >/dev/null
if grep -q 'old-repo-key' "$metrics_dir/metrics.tsv"; then
  fail 'metrics older than eight days were retained'
fi
[[ "$(wc -l <"$metrics_dir/metrics.tsv" | tr -d '[:space:]')" == 1 ]] || fail 'current metrics row missing'

echo 'All runner monitor tests passed.'
