#!/usr/bin/env bash
# Tests for Tools/ci/keep-red-macos-results.sh, against a stand-in for xcrun.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

check() { # check NAME WANT GOT
  if [[ "$2" == "$3" ]]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"
  fi
}

mkdir "$work/bin"
cat >"$work/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4 $6" == "xcresulttool export diagnostics --path --output-path" ]] || exit 64
[[ -f "$5/session" ]] || exit 1
mkdir -p "$7/deep down" && cp "$5/session" "$7/deep down/Session-graphcodeTests-1.log"
STUB
chmod +x "$work/bin/xcrun"

group() { # group NAME LOG [SESSION]
  mkdir -p "$work/logs/$1.xcresult"
  printf '%s\n' "$2" >"$work/logs/$1.log"
  [[ -z "${3:-}" ]] || printf '%s\n' "$3" >"$work/logs/$1.xcresult/session"
}
keep() {
  rm -f "$work/out/red.tar.gz"
  PATH="$work/bin:$PATH" bash "$here/../keep-red-macos-results.sh" "$work/logs" "$work/out/red.tar.gz" \
    >"$work/said" 2>&1
}
kept() { tar -tzf "$work/out/red.tar.gz" 2>/dev/null | grep -oE '^[^/]+' | sort -u | tr '\n' ' '; }

group good '** TEST EXECUTE SUCCEEDED **' 'nothing'
keep
check "passes when no group failed" 0 "$?"
check "packs nothing when no group failed" "" "$(kept)"

group red '** TEST EXECUTE FAILED **' 'Test operation failure: "Test crashed with signal pipe while preparing to run tests."'
group again $'Restarting after unexpected exit\n** TEST EXECUTE SUCCEEDED **' 'The test runner exited with code 3 before finishing'
group stopped 'no end, the job ran out of time'
keep
check "passes with failed groups" 0 "$?"
check "packs each failed, restarted or unfinished group and no other" \
  "again.log again.xcresult red.log red.xcresult stopped.log stopped.xcresult " "$(kept)"
check "names the signal" 1 "$(grep -c '^::error.*red: Test crashed with signal pipe' "$work/said")"
check "names the exit code, though the group ended green" 1 \
  "$(grep -c '^::error.*again: The test runner exited with code 3' "$work/said")"

rm -rf "$work/logs"
keep
check "passes when the build failed and there are no logs" 0 "$?"

workflow="$here/../../../.github/workflows/macos-shared-regression.yml"
check "the macos job runs it" 1 "$(grep -c 'Tools/ci/keep-red-macos-results.sh .build/test-logs' "$workflow")"
check "after the step whose failure it asks for" "1 2" \
  "$(grep -c '^ *id: tests$' "$workflow") $(grep -c "failure() && steps.tests.outcome == 'failure'" "$workflow")"
check "and uploads what it packed" 1 "$(grep -c '^ *path: .build/red-macos-tests.tar.gz' "$workflow")"

echo "keep-red-macos-results: $passed passed, $failed failed"
[[ $failed -eq 0 ]]
