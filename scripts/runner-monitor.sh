#!/usr/bin/env bash
# Observe self-hosted GitHub Actions runner queues once per invocation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOS_FILE="${RUNNER_MONITOR_REPOS_FILE:-$HOME/.config/runner-monitor/repos}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/runner-monitor"
METRICS_FILE="$STATE_DIR/metrics.tsv"
NOTIFIER="$SCRIPT_DIR/telegram-notify.sh"
NOTIFICATION_TIMEOUT_SECONDS=10
NOTIFICATION_RESERVE_SECONDS=$((NOTIFICATION_TIMEOUT_SECONDS + 3))
DRY_RUN=0

if [[ "${1:-}" == "--dry-run" && "$#" -eq 1 ]]; then
  DRY_RUN=1
elif [[ "$#" -ne 0 ]]; then
  printf 'runner-monitor: usage: %s [--dry-run]\n' "${0##*/}" >&2
  exit 2
fi

if [[ ! -r "$REPOS_FILE" ]]; then
  printf 'runner-monitor: repository list is unavailable\n' >&2
  exit 1
fi

if ! command -v gh >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
  printf 'runner-monitor: required command is unavailable\n' >&2
  exit 1
fi

SCAN_TIMEOUT_SECONDS="${RUNNER_MONITOR_SCAN_TIMEOUT_SECONDS:-150}"
PAGE_SIZE="${RUNNER_MONITOR_PAGE_SIZE:-100}"
MAX_API_PAGES="${RUNNER_MONITOR_MAX_API_PAGES:-10}"
MAX_RUN_LOOKUPS="${RUNNER_MONITOR_MAX_RUN_LOOKUPS:-20}"
if [[ ! "$SCAN_TIMEOUT_SECONDS" =~ ^[1-9][0-9]*$ ]] || (( SCAN_TIMEOUT_SECONDS > 150 )) ||
   [[ ! "$PAGE_SIZE" =~ ^[1-9][0-9]*$ ]] || (( PAGE_SIZE > 100 )) ||
   [[ ! "$MAX_API_PAGES" =~ ^[1-9][0-9]*$ ]] || (( MAX_API_PAGES > 10 )) ||
   [[ ! "$MAX_RUN_LOOKUPS" =~ ^[1-9][0-9]*$ ]] || (( MAX_RUN_LOOKUPS > 100 )); then
  printf 'runner-monitor: invalid scan bounds\n' >&2
  exit 2
fi

if (( ! DRY_RUN )); then
  if ! mkdir -p "$STATE_DIR" || ! chmod 700 "$STATE_DIR"; then
    printf 'runner-monitor: state directory is unavailable\n' >&2
    exit 1
  fi
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
SCAN_STARTED="$(date +%s)"
SCAN_DEADLINE=$((SCAN_STARTED + SCAN_TIMEOUT_SECONDS))
COLLECT_COUNTER=0

remaining_scan_seconds() {
  local now
  now="$(date +%s)"
  printf '%s\n' "$((SCAN_DEADLINE - now))"
}

scan_expired() {
  local now
  now="$(date +%s)"
  (( now >= SCAN_DEADLINE ))
}

api_get() {
  local route="$1" output="$2" remaining call_timeout
  remaining="$(remaining_scan_seconds)"
  (( remaining > 0 )) || return 124
  call_timeout=8
  (( remaining < call_timeout )) && call_timeout="$remaining"
  timeout -k 1s "${call_timeout}s" gh api "$route" >"$output" 2>/dev/null
}

valid_runs_response() {
  jq -e '
    type == "object" and (.total_count | type == "number") and (.total_count >= 0) and (.total_count | floor) == .total_count and
    (.workflow_runs | type == "array") and
    all(.workflow_runs[];
      type == "object" and (.id | type == "number") and (.status | type == "string") and
      ((.created_at == null) or (.created_at | type == "string")))
  ' "$1" >/dev/null 2>&1
}

valid_jobs_response() {
  jq -e '
    type == "object" and (.total_count | type == "number") and (.total_count >= 0) and (.total_count | floor) == .total_count and
    (.jobs | type == "array") and
    all(.jobs[];
      type == "object" and (.id | type == "number") and
      (.status == "queued" or .status == "in_progress" or .status == "completed" or
       .status == "waiting" or .status == "requested" or .status == "pending") and
      ((.created_at == null) or (.created_at | type == "string")) and
      ((.labels == null) or ((.labels | type == "array") and all(.labels[]; type == "string"))) and
      ((has("runner_group_id") | not) or (.runner_group_id == null) or (.runner_group_id | type == "number")) and
      ((has("runner_group_name") | not) or (.runner_group_name == null) or (.runner_group_name | type == "string")))
  ' "$1" >/dev/null 2>&1
}

valid_runners_response() {
  jq -e '
    type == "object" and (.total_count | type == "number") and (.total_count >= 0) and (.total_count | floor) == .total_count and
    (.runners | type == "array") and
    all(.runners[];
      type == "object" and (.id | type == "number") and (.status | type == "string") and
      (.busy | type == "boolean") and (.labels | type == "array") and
      all(.labels[]; type == "object" and (.name | type == "string")) and
      ((has("runner_group_id") | not) or (.runner_group_id == null) or (.runner_group_id | type == "number")) and
      ((has("runner_group_name") | not) or (.runner_group_name == null) or (.runner_group_name | type == "string")))
  ' "$1" >/dev/null 2>&1
}

collect_pages() {
  local base_route="$1" field="$2" output="$3" validator="$4"
  local page=1 page_total=-1 total=-1 page_items fetched=0 page_file separator
  local -a page_files=()
  COLLECT_COUNTER=$((COLLECT_COUNTER + 1))
  if [[ "$base_route" == *\?* ]]; then separator='&'; else separator='?'; fi

  while (( page <= MAX_API_PAGES )); do
    page_file="$TMP_DIR/page-${COLLECT_COUNTER}-${page}.json"
    if ! api_get "${base_route}${separator}per_page=${PAGE_SIZE}&page=${page}" "$page_file" || ! "$validator" "$page_file"; then
      return 1
    fi
    page_total="$(jq -r '.total_count' "$page_file")"
    page_items="$(jq --arg field "$field" '.[$field] | length' "$page_file")"
    if (( page == 1 )); then
      total="$page_total"
    elif (( page_total != total )); then
      return 1
    fi
    if (( page_items > PAGE_SIZE )); then
      return 1
    fi
    page_files+=("$page_file")
    fetched=$((fetched + page_items))
    if (( fetched > total )); then
      return 1
    elif (( fetched == total )); then
      if ! jq -s --arg field "$field" \
        '{total_count: .[0].total_count} + {($field): [ .[] | .[$field][] ]}' \
        "${page_files[@]}" >"$output" 2>/dev/null; then
        return 1
      fi
      if ! jq -e --arg field "$field" \
        '(.[$field] | map(.id) | unique | length) == (.[$field] | length)' \
        "$output" >/dev/null 2>&1; then
        return 1
      fi
      return 0
    elif (( page_items == 0 )); then
      return 1
    fi
    page=$((page + 1))
  done
  return 1
}

record_metric() {
  local now="$1" key="$2" age="$3" queue="$4" online="$5" busy="$6" idle="$7" status="$8"
  local prune_file cutoff
  if (( DRY_RUN )); then
    return 0
  fi
  if ! printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$now" "$key" "$age" "$queue" "$online" "$busy" "$idle" "$status" >>"$METRICS_FILE"; then
    return 1
  fi
  chmod 600 "$METRICS_FILE" || return 1
  cutoff=$((now - 8 * 24 * 60 * 60))
  prune_file="$(mktemp "$STATE_DIR/.metrics.XXXXXX")" || return 1
  if ! awk -F '\t' -v cutoff="$cutoff" '$1 ~ /^[0-9]+$/ && $1 >= cutoff' "$METRICS_FILE" >"$prune_file"; then
    rm -f "$prune_file"
    return 1
  fi
  chmod 600 "$prune_file" && mv -f "$prune_file" "$METRICS_FILE"
}

save_state() {
  local key="$1" state="$2" state_file="$STATE_DIR/$key.state" temp_file
  temp_file="$(mktemp "$STATE_DIR/.state.XXXXXX" 2>/dev/null)" || return 1
  if ! printf '%s\n' "$state" >"$temp_file" || ! chmod 600 "$temp_file" 2>/dev/null ||
     ! mv -fT "$temp_file" "$state_file" 2>/dev/null; then
    rm -f "$temp_file" 2>/dev/null || true
    return 1
  fi
}

send_notification() {
  local message="$1"
  # The notifier uses curl without a timeout; this outer timeout bounds the whole call.
  timeout -k 1s "${NOTIFICATION_TIMEOUT_SECONDS}s" bash "$NOTIFIER" "$message" >/dev/null 2>&1 || true
}

repo_error() {
  local key="$1" status="${2:-api_error}" now
  now="$(date +%s)"
  record_metric "$now" "$key" - - - - - "$status" || true
  printf 'runner-monitor: scan incomplete (repo_key=%s status=%s)\n' "$key" "$status" >&2
  return 1
}

inspect_repo() {
  local repo="$1" key="$2" queued_file pending_file in_progress_file runners_file
  local runs_file run_id run_created run_record jobs_file job_file job job_created job_epoch job_age match_result
  local online busy idle queue_count=0 unmatched_count=0 actionable_count=0 unknown_count=0 max_age=0 now
  local prior_state=clear next_state status transition="" reason="" state_file remaining
  local -a queued_records=() in_progress_records=() run_records=() queued_jobs=()
  local -A seen_runs=()

  queued_file="$TMP_DIR/queued-$key.json"
  pending_file="$TMP_DIR/pending-$key.json"
  in_progress_file="$TMP_DIR/in-progress-$key.json"
  runners_file="$TMP_DIR/runners-$key.json"
  if ! collect_pages "repos/$repo/actions/runs?status=queued" workflow_runs "$queued_file" valid_runs_response ||
     ! collect_pages "repos/$repo/actions/runs?status=pending" workflow_runs "$pending_file" valid_runs_response ||
     ! collect_pages "repos/$repo/actions/runs?status=in_progress" workflow_runs "$in_progress_file" valid_runs_response ||
     ! collect_pages "repos/$repo/actions/runners" runners "$runners_file" valid_runners_response; then
    repo_error "$key" api_error
    return 1
  fi

  online="$(jq '[.runners[] | select(.status == "online")] | length' "$runners_file")"
  busy="$(jq '[.runners[] | select(.busy == true)] | length' "$runners_file")"
  idle="$(jq '[.runners[] | select(.status == "online" and .busy == false)] | length' "$runners_file")"
  mapfile -t queued_records < <(jq -r '.workflow_runs[] | select(.status == "queued") | [.id, (.created_at // "")] | @tsv' "$queued_file")
  mapfile -t in_progress_records < <(jq -r '.workflow_runs[] | select(.status == "in_progress") | [.id, (.created_at // "")] | @tsv' "$in_progress_file")
  run_records+=("${queued_records[@]}" "${in_progress_records[@]}")

  local -a unique_run_records=()
  for run_record in "${run_records[@]}"; do
    IFS=$'\t' read -r run_id run_created <<<"$run_record"
    [[ -n "$run_id" ]] || continue
    [[ -n "${seen_runs[$run_id]:-}" ]] && continue
    seen_runs[$run_id]=1
    unique_run_records+=("$run_record")
  done
  if (( ${#unique_run_records[@]} > MAX_RUN_LOOKUPS )); then
    repo_error "$key" run_lookup_cap
    return 1
  fi

  now="$(date +%s)"
  for run_record in "${unique_run_records[@]}"; do
    if scan_expired; then
      repo_error "$key" scan_timeout
      return 1
    fi
    IFS=$'\t' read -r run_id run_created <<<"$run_record"
    jobs_file="$TMP_DIR/jobs-$key-$run_id.json"
    if ! collect_pages "repos/$repo/actions/runs/$run_id/jobs" jobs "$jobs_file" valid_jobs_response; then
      repo_error "$key" api_error
      return 1
    fi
    mapfile -t queued_jobs < <(jq -c '.jobs[] | select(.status == "queued")' "$jobs_file")
    for job in "${queued_jobs[@]}"; do
      if scan_expired; then
        repo_error "$key" scan_timeout
        return 1
      fi
      job_file="$TMP_DIR/job-$key-$run_id-$queue_count.json"
      printf '%s\n' "$job" >"$job_file"
      if ! job_is_self_hosted="$(jq -r '
        if (.labels | type) != "array" or (.labels | length) == 0 or any(.labels[]; type != "string")
        then "invalid"
        else any(.labels[]; ascii_downcase == "self-hosted")
        end
      ' "$job_file" 2>/dev/null)"; then
        repo_error "$key" parse_error
        return 1
      fi
      case "$job_is_self_hosted" in
        true) ;;
        false) continue ;;
        *)
          repo_error "$key" parse_error
          return 1
          ;;
      esac
      job_created="$(jq -r '.created_at // empty' "$job_file")"
      [[ -n "$job_created" ]] || job_created="$run_created"
      if [[ -z "$job_created" ]] || ! job_epoch="$(date -u -d "$job_created" +%s 2>/dev/null)"; then
        repo_error "$key" parse_error
        return 1
      fi
      job_age=$((now - job_epoch))
      (( job_age < 0 )) && job_age=0
      (( job_age > max_age )) && max_age="$job_age"
      queue_count=$((queue_count + 1))

      if ! match_result="$(jq -r --slurpfile runners "$runners_file" '
        .labels as $job_labels
        | (.runner_group_id // null) as $job_group_id
        | (.runner_group_name // null) as $job_group_name
        | if ($job_labels | type) != "array" or ($job_labels | length) == 0 or any($job_labels[]; type != "string")
          then "invalid"
          else
            ([ $runners[0].runners[]
               | select(.status == "online" and .busy == false)
               | {
                   labels: [.labels[].name | ascii_downcase],
                   group_id: .runner_group_id,
                   group_name: .runner_group_name
                 }
               | select(.labels as $available
                   | all($job_labels[]; . as $required | ($available | index($required | ascii_downcase)) != null))
             ] as $label_matches
             | if ($label_matches | length) == 0 then "unmatched"
               elif ($job_group_id | type) == "number" then
                 if any($label_matches[]; .group_id == $job_group_id) then "matched"
                 elif any($label_matches[];
                   (.group_id == null) and ($job_group_name != null) and (.group_name != null) and
                   ((.group_name | ascii_downcase) == ($job_group_name | ascii_downcase))) then "matched"
                 elif any($label_matches[];
                   (.group_id == null) and (($job_group_name == null) or (.group_name == null))) then "unknown"
                 else "unmatched" end
               elif ($job_group_name | type) == "string" then
                 if any($label_matches[];
                   (.group_name | type) == "string" and
                   ((.group_name | ascii_downcase) == ($job_group_name | ascii_downcase))) then "matched"
                 elif any($label_matches[]; (.group_name | type) != "string") then "unknown"
                 else "unmatched" end
               else "unknown" end)
          end
      ' "$job_file" 2>/dev/null)"; then
        repo_error "$key" parse_error
        return 1
      fi
      case "$match_result" in
        matched) ;;
        unmatched)
          unmatched_count=$((unmatched_count + 1))
          if (( job_age > 600 )); then
            actionable_count=$((actionable_count + 1))
          fi
          ;;
        unknown)
          unknown_count=$((unknown_count + 1))
          ;;
        *)
          repo_error "$key" parse_error
          return 1
          ;;
      esac
    done
  done

  if scan_expired; then
    repo_error "$key" scan_timeout
    return 1
  fi
  if (( unknown_count > 0 && actionable_count == 0 )); then
    record_metric "$now" "$key" "$max_age" "$queue_count" "$online" "$busy" "$idle" capacity_unknown || true
    printf 'runner-monitor: capacity unknown (repo_key=%s)\n' "$key" >&2
    return 1
  fi
  state_file="$STATE_DIR/$key.state"
  if [[ -f "$state_file" ]]; then
    if ! IFS= read -r prior_state <"$state_file" || [[ "$prior_state" != active && "$prior_state" != clear ]]; then
      repo_error "$key" state_error
      return 1
    fi
  fi

  next_state="$prior_state"
  if [[ "$prior_state" == active ]]; then
    if (( queue_count == 0 )); then
      next_state=clear
      transition=recovery
      reason=queue_drained
    fi
  elif (( actionable_count > 0 )); then
    next_state=active
    transition=alert
  fi

  if [[ "$next_state" == active ]]; then
    status=outage
  elif (( queue_count == 0 )); then
    status=healthy
  else
    status=warming
  fi

  if [[ -n "$transition" && "$DRY_RUN" -eq 0 ]]; then
    remaining="$(remaining_scan_seconds)"
    if (( remaining < NOTIFICATION_RESERVE_SECONDS )); then
      repo_error "$key" notification_deadline
      return 1
    fi
    if [[ ! -r "$NOTIFIER" ]]; then
      repo_error "$key" notifier_unavailable
      return 1
    fi
    if ! save_state "$key" "$next_state"; then
      record_metric "$now" "$key" "$max_age" "$queue_count" "$online" "$busy" "$idle" state_error || true
      printf 'runner-monitor: state persistence failed (repo_key=%s)\n' "$key" >&2
      return 1
    fi
  fi

  if [[ "$transition" == alert ]]; then
    if (( DRY_RUN )); then
      printf 'would alert repo_key=%s queue_count=%s oldest_age_s=%s actionable_count=%s\n' "$key" "$queue_count" "$max_age" "$actionable_count"
    else
      send_notification "Runner queue outage: <code>$repo</code> has $actionable_count queued job(s) older than 10 minutes with no online idle matching runner. Oldest queued job age: ${max_age}s."
    fi
  elif [[ "$transition" == recovery ]]; then
    if (( DRY_RUN )); then
      printf 'would recover repo_key=%s reason=%s\n' "$key" "$reason"
    else
      send_notification "Runner queue recovered: <code>$repo</code> ($reason)."
    fi
  fi
  record_metric "$now" "$key" "$max_age" "$queue_count" "$online" "$busy" "$idle" "$status" || true
  if (( unknown_count > 0 )); then
    printf 'runner-monitor: confirmed transition with unknown capacity (repo_key=%s)\n' "$key" >&2
    return 1
  fi
}

any_error=0
declare -A seen_repos=()
while IFS= read -r repo || [[ -n "$repo" ]]; do
  if scan_expired; then
    printf 'runner-monitor: scan deadline reached; remaining repositories unchanged\n' >&2
    any_error=1
    break
  fi
  repo="${repo#"${repo%%[![:space:]]*}"}"
  repo="${repo%"${repo##*[![:space:]]}"}"
  [[ -z "$repo" || "$repo" == \#* ]] && continue
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf 'runner-monitor: invalid repository entry in configuration\n' >&2
    any_error=1
    continue
  fi
  [[ -n "${seen_repos[$repo]:-}" ]] && continue
  seen_repos[$repo]=1
  repo_key="$(printf '%s' "$repo" | sha256sum | cut -d' ' -f1)"
  if ! inspect_repo "$repo" "$repo_key"; then
    any_error=1
  fi
done <"$REPOS_FILE"

exit "$any_error"
