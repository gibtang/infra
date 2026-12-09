#!/usr/bin/env bash
# Smoke test close-pr-issues.sh with a temporary Git range and stubbed gh CLI.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
REPO_DIR="$WORK/repo"
BIN="$WORK/bin"
mkdir -p "$BIN"
trap 'rm -rf "$WORK"' EXIT

git init -q "$REPO_DIR"
git -C "$REPO_DIR" config user.name "Pipeline test"
git -C "$REPO_DIR" config user.email "pipeline-test@example.invalid"
printf 'base\n' > "$REPO_DIR/file"
git -C "$REPO_DIR" add file
git -C "$REPO_DIR" commit -qm "base"
BASE_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

printf 'first\n' > "$REPO_DIR/file"
git -C "$REPO_DIR" add file
git -C "$REPO_DIR" commit -qm "first release commit"
FIRST_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

printf 'second\n' > "$REPO_DIR/file"
git -C "$REPO_DIR" add file
git -C "$REPO_DIR" commit -qm "second release commit"
SECOND_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

printf 'third\n' > "$REPO_DIR/file"
git -C "$REPO_DIR" add file
git -C "$REPO_DIR" commit -qm "direct push"
THIRD_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"
git -C "$REPO_DIR" checkout --orphan rewritten >/dev/null 2>&1
printf 'rewritten\n' > "$REPO_DIR/file"
git -C "$REPO_DIR" add file
git -C "$REPO_DIR" commit -qm "rewritten history"
REWRITTEN_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

make_stub_gh() {
  cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command_name="$1"
shift
case "$command_name" in
  api)
    endpoint="$1"
    prefix="repos/${GH_REPO}/commits/"
    if [[ "$endpoint" != "$prefix"*/pulls ]]; then
      echo "unexpected API endpoint: $endpoint" >&2
      exit 2
    fi
    sha="${endpoint#"$prefix"}"
    sha="${sha%/pulls}"
    if [[ "${GH_FAIL_API_SHA:-}" == "$sha" ]]; then
      exit 1
    fi
    cat "$GH_FIXTURE_DIR/pulls-${sha}.json"
    ;;
  pr)
    subcommand="$1"
    number="$2"
    [ "$subcommand" = "view" ] || exit 2
    cat "$GH_FIXTURE_DIR/pr-${number}.json"
    ;;
  issue)
    subcommand="$1"
    number="$2"
    shift 2
    case "$subcommand" in
      view)
        state="$(awk -F: -v number="$number" '$1 == number { print $2; found = 1 } END { if (!found) exit 1 }' "$GH_FIXTURE_DIR/states.txt")"
        printf '{"state":"%s"}\n' "$state"
        ;;
      close)
        [ "${GH_FAIL_CLOSE:-}" != "$number" ] || exit 1
        printf '%s\n' "$number" >> "$GH_FIXTURE_DIR/closed.log"
        ;;
      *)
        exit 2
        ;;
    esac
    ;;
  *)
    echo "unexpected gh command: $command_name" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "$BIN/gh"
}

run_test() {
  local name="$1" expected_exit="$2" expected_closed="$3"
  local base_sha="$4" head_sha="$5" verified="$6" fail_api_sha="$7" fail_close="$8" max_commits="${9:-100}"
  echo -n "  $name ... "
  rm -f "$WORK/closed.log"
  set +e
  (
    cd "$REPO_DIR"
    GH_REPO="gibtang/test-repo" \
      GH_FIXTURE_DIR="$WORK" \
      GH_FAIL_API_SHA="$fail_api_sha" \
      GH_FAIL_CLOSE="$fail_close" \
      RELEASE_VERIFIED="$verified" \
      CLOSE_PR_ISSUES_MAX_COMMITS="$max_commits" \
      PATH="$BIN:$PATH" \
      "$HERE/close-pr-issues.sh" "$base_sha" "$head_sha" "Test release comment"
  ) > "$WORK/output.log" 2>&1
  actual_exit=$?
  set -e
  touch "$WORK/closed.log"
  got_closed="$(sort -n "$WORK/closed.log" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
  if [ "$actual_exit" = "$expected_exit" ] && [ "$got_closed" = "$expected_closed" ]; then
    echo "OK"
  else
    echo "FAIL (exit=$actual_exit, closed='$got_closed', expected exit=$expected_exit closed='$expected_closed')"
    cat "$WORK/output.log"
    return 1
  fi
}

make_stub_gh
cat > "$WORK/pulls-${FIRST_SHA}.json" <<'EOF'
[{"number":7,"merged_at":"2026-12-01T00:00:00Z"}]
EOF
cat > "$WORK/pulls-${SECOND_SHA}.json" <<'EOF'
[{"number":8,"merged_at":"2026-12-02T00:00:00Z"}]
EOF
printf '[]\n' > "$WORK/pulls-${THIRD_SHA}.json"
cat > "$WORK/pr-7.json" <<'EOF'
{"state":"MERGED","body":"Refs https://github.com/gibtang/test-repo/issues/101. Incidental #102. Other repo https://github.com/gibtang/other/issues/103."}
EOF
cat > "$WORK/pr-8.json" <<'EOF'
{"state":"MERGED","body":"Refs https://github.com/gibtang/test-repo/issues/104 and https://github.com/gibtang/test-repo/issues/105."}
EOF
printf '101:OPEN\n102:OPEN\n103:OPEN\n104:OPEN\n105:CLOSED\n' > "$WORK/states.txt"

run_test "requires verified release" 2 "" "$BASE_SHA" "$SECOND_SHA" false "" ""
run_test "closes explicit same-repo URLs across release range" 0 "101 104" "$BASE_SHA" "$SECOND_SHA" true "" ""
run_test "commit lookup limit prevents API bursts" 1 "" "$BASE_SHA" "$SECOND_SHA" true "" "" 1
run_test "commit lookup limit cannot exceed hard cap" 2 "" "$BASE_SHA" "$SECOND_SHA" true "" "" 101
run_test "direct push without merged PR closes nothing" 0 "" "$SECOND_SHA" "$THIRD_SHA" true "" ""
run_test "unrelated base skips closure after history rewrite" 0 "" "$SECOND_SHA" "$REWRITTEN_SHA" true "" ""
run_test "GitHub API failure is visible" 1 "" "$BASE_SHA" "$FIRST_SHA" true "$FIRST_SHA" ""
run_test "issue close failure is visible" 1 "" "$BASE_SHA" "$FIRST_SHA" true "" "101"

echo "All tests passed."
