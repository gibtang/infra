#!/usr/bin/env bash
# Close same-repository issues linked by merged PRs in a verified release range.
#
# Usage: close-pr-issues.sh <base-sha> <head-sha> [comment]
#
# Call only after the caller verifies production deployment. Issue
# links must use full same-repository GitHub URLs; incidental "#123" mentions
# never close issues.
# Ranges over CLOSE_PR_ISSUES_MAX_COMMITS (default 100) fail before GH requests.
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <base-sha> <head-sha> [comment]" >&2
  exit 2
fi

if [ "${RELEASE_VERIFIED:-}" != "true" ]; then
  echo "ERROR: release verification is required before issue closure." >&2
  exit 2
fi

: "${GH_REPO:?GH_REPO is required}"
base_sha="$1"
head_sha="$2"
comment="${3:-Closed after verified production deploy}"
max_commit_lookups="${CLOSE_PR_ISSUES_MAX_COMMITS:-100}"

if ! [[ "$max_commit_lookups" =~ ^[1-9][0-9]*$ ]] || (( max_commit_lookups > 100 )); then
  echo "ERROR: CLOSE_PR_ISSUES_MAX_COMMITS must be between 1 and 100." >&2
  exit 2
fi

if [ "$base_sha" = "$head_sha" ]; then
  echo "Release range is empty; nothing to close."
  exit 0
fi

if ! git merge-base --is-ancestor "$base_sha" "$head_sha"; then
  echo "::warning::Release base is not an ancestor of target SHA; skipping issue closure."
  exit 0
fi

commits="$(git rev-list --reverse "${base_sha}..${head_sha}")"
if [ -z "$commits" ]; then
  echo "Release range contains no commits; nothing to close."
  exit 0
fi

commit_count="$(printf '%s\n' "$commits" | wc -l | tr -d '[:space:]')"
if (( commit_count > max_commit_lookups )); then
  echo "ERROR: release range has ${commit_count} commits; limit is ${max_commit_lookups}. Refusing issue closure to protect GitHub API quota." >&2
  exit 1
fi

pr_file="$(mktemp)"
issue_file="$(mktemp)"
trap 'rm -f "$pr_file" "$issue_file"' EXIT

while IFS= read -r sha; do
  [ -n "$sha" ] || continue
  pr_json="$(gh api "repos/${GH_REPO}/commits/${sha}/pulls")"
  printf '%s' "$pr_json" | python3 -c '
import json, sys
for pr in json.load(sys.stdin):
    if pr.get("merged_at") and isinstance(pr.get("number"), int):
        print(pr["number"])
' >> "$pr_file"
done <<< "$commits"

pr_numbers="$(sort -un "$pr_file")"
if [ -z "$pr_numbers" ]; then
  echo "No merged PRs in verified release range; nothing to close."
  exit 0
fi

while IFS= read -r pr_number; do
  [ -n "$pr_number" ] || continue
  pr_info="$(gh pr view "$pr_number" --json body,state)"
  pr_state="$(printf '%s' "$pr_info" | python3 -c '
import json, sys
print(json.load(sys.stdin).get("state", ""))
')"
  if [ "$pr_state" != "MERGED" ]; then
    echo "ERROR: PR #${pr_number} is not reported as merged." >&2
    exit 1
  fi

  issue_numbers="$(printf '%s' "$pr_info" | python3 -c '
import json, re, sys
repo = sys.argv[1]
body = json.load(sys.stdin).get("body") or ""
pattern = r"https://github\.com/" + re.escape(repo) + r"/issues/([1-9][0-9]*)\b"
for number in sorted(set(re.findall(pattern, body)), key=int):
    print(number)
' "$GH_REPO")"
  if [ -n "$issue_numbers" ]; then
    printf '%s\n' "$issue_numbers" >> "$issue_file"
  fi
done <<< "$pr_numbers"

issue_numbers="$(sort -un "$issue_file")"
if [ -z "$issue_numbers" ]; then
  echo "Merged PRs contain no full same-repository issue URLs."
  exit 0
fi

closed=0
while IFS= read -r number; do
  [ -n "$number" ] || continue
  issue_json="$(gh issue view "$number" --json state)"
  state="$(printf '%s' "$issue_json" | python3 -c '
import json, sys
print(json.load(sys.stdin).get("state", ""))
')"
  case "$state" in
    OPEN)
      gh issue close "$number" --comment "$comment" >/dev/null
      echo "Closed issue #${number}"
      closed=$((closed + 1))
      ;;
    CLOSED)
      echo "Issue #${number} already closed; skipping."
      ;;
    *)
      echo "ERROR: unexpected state for issue #${number}: ${state:-missing}" >&2
      exit 1
      ;;
  esac
done <<< "$issue_numbers"

echo "Done: ${closed} issue(s) closed."
