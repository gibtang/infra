#!/usr/bin/env bash
# Emit a markdown observation report for the runner-monitor metrics ledger.
#
# Usage: runner-report.sh [WINDOW_HOURS] [--with-github]
#   WINDOW_HOURS   observation window in hours (default: 24)
#   --with-github  also query GitHub for per-repo run outcomes in the window
#                  (requires authenticated `gh`; one bounded call per repo)
#
# Reads the same metrics ledger the monitor maintains; read-only otherwise.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOS_FILE="${RUNNER_MONITOR_REPOS_FILE:-$HOME/.config/runner-monitor/repos}"
METRICS_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/runner-monitor/metrics.tsv"
WINDOW_HOURS=24
WITH_GITHUB=0

case "${1:-}" in
  ""|24) WINDOW_HOURS=24 ;;
  *) WINDOW_HOURS="$1" ;;
esac
[ "${2:-}" = "--with-github" ] && WITH_GITHUB=1

if [[ ! -r "$METRICS_FILE" ]]; then
  echo "runner-report: metrics ledger is unavailable" >&2
  exit 1
fi

cutoff=$(( $(date +%s) - WINDOW_HOURS * 3600 ))
cutoff_iso=$(date -u -d "@$cutoff" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$cutoff" '+%Y-%m-%dT%H:%M:%SZ')
REPORT_TMP_AGG=$(mktemp "${TMPDIR:-/tmp}/runner-report.XXXXXX") || exit 1
trap 'rm -f "$REPORT_TMP_AGG"' EXIT

# Per-repo aggregate over the window.
awk -F '\t' -v cutoff="$cutoff" '
  $1 ~ /^[0-9]+$/ && $1 >= cutoff {
    key = $2
    obs[key]++
    queued[key] += $4
    if ($3 + 0 > maxage[key]) maxage[key] = $3 + 0
    if ($5 + 0 > minonline[key] || !(key in minonline)) minonline[key] = $5 + 0
    if ($8 == "active") act[key]++
    else if ($8 == "cleared") clear[key]++
    else if ($8 != "healthy") other[key]++
  }
  END {
    for (k in obs)
      printf "%s\t%d\t%d\t%d\t%d\t%d\t%d\n", k, obs[k], queued[k], maxage[k], minonline[k], act[k]+0, clear[k]+0
  }
' "$METRICS_FILE" | sort > "$REPORT_TMP_AGG"

# Translate privacy hashes back to repo names where the name is in the
# configured repos list (sha256 of the full name, as the monitor hashes it).
NAME_TMP=$(mktemp "${TMPDIR:-/tmp}/runner-report-names.XXXXXX")
if [[ -r "$REPOS_FILE" ]]; then
  while IFS= read -r r; do
    [[ -z "$r" || "$r" == \#* ]] && continue
    printf '%s\t%s\n' "$(printf '%s' "$r" | sha256sum | cut -d' ' -f1)" "$r" >> "$NAME_TMP"
  done < "$REPOS_FILE"
fi

total_obs=$(awk -F '\t' 'END{print NR}' "$REPORT_TMP_AGG")
unhealthy_repos=$(awk -F '\t' '$6 > 0 {c++} END{print c+0}' "$REPORT_TMP_AGG")
worst_age=$(awk -F '\t' 'BEGIN{m=0} {if ($4+0 > m) m=$4+0} END{print m}' "$REPORT_TMP_AGG")

echo "### Runner observation report — last ${WINDOW_HOURS}h"
echo
echo "- Window: $(date -u -d "@$cutoff" '+%Y-%m-%d %H:%M UTC') → $(date -u '+%Y-%m-%d %H:%M UTC')"
echo "- Ledger observations: **$total_obs** across repos"
echo "- Repos with an outage episode: **$unhealthy_repos**"
echo "- Worst queued-job age observed: **${worst_age}s**"
echo
echo "| repo | observations | queued-job samples | max queue age (s) | min online runners | episode: active | episode: cleared |"
echo "|---|---|---|---|---|---|---|"
awk -F '\t' -v names="$NAME_TMP" '
  BEGIN { while ((getline line < names) > 0) { split(line, f, "\t"); name[f[1]] = f[2] } }
  { k = ($1 in name) ? name[$1] : substr($1, 1, 12) "…"
    printf "| `%s` | %d | %d | %d | %d | %d | %d |\n", k, $2, $3, $4, $5, $6, $7 }
' "$REPORT_TMP_AGG"
rm -f "$NAME_TMP"

if [[ "$WITH_GITHUB" == 1 ]] && command -v gh >/dev/null 2>&1; then
  echo
  echo "### GitHub run outcomes — last ${WINDOW_HOURS}h"
  echo
  echo "| repo | runs | success | failure | cancelled |"
  echo "|---|---|---|---|---|"
  while IFS= read -r repo; do
    [[ -z "$repo" ]] && continue
    stats=$(gh api --paginate=false "repos/$repo/actions/runs?created=>=$cutoff_iso&per_page=100" \
      --jq '[.workflow_runs[] | .conclusion] | length as $n | {n: $n, s: map(select(. == "success")) | length, f: map(select(. == "failure")) | length, c: map(select(. == "cancelled")) | length} | "\(.n)\t\(.s)\t\(.f)\t\(.c)"' 2>/dev/null) || continue
    IFS=$'\t' read -r n s f c <<< "$stats"
    [[ -n "$n" ]] && printf '| `%s` | %s | %s | %s | %s |\n' "$repo" "$n" "$s" "$f" "$c"
  done < "$REPOS_FILE"
fi
