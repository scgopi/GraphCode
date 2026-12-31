#!/usr/bin/env bash
# After red macOS tests: pack the result bundle and log of each group that failed, and say
# how a test process died. Xcode writes the signal only into the bundle.
#
# Usage: keep-red-macos-results.sh LOGS OUT.tar.gz
# Tests: bash Tools/ci/tests/keep-red-macos-results.test.sh
set -uo pipefail

logs="${1:?logs}"
out="${2:?out}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

keep=()
for log in "$logs"/*.log; do
  [[ -f "$log" ]] || continue
  # A process that died can leave a green run behind: Xcode starts it again.
  if grep -aq 'TEST EXECUTE SUCCEEDED' "$log" && ! grep -aq 'Restarting after' "$log"; then
    continue
  fi
  name="$(basename "$log" .log)"
  keep+=("$name.log")
  [[ -d "$logs/$name.xcresult" ]] || continue
  keep+=("$name.xcresult")
  xcrun xcresulttool export diagnostics --path "$logs/$name.xcresult" \
    --output-path "$work/$name" >/dev/null 2>&1 || continue
  grep -rhaoE --include='Session-*.log' \
    'Test crashed with signal [a-z0-9 ]+|The test runner exited with code -?[0-9]+' "$work/$name" |
    sort -u | sed "s/^/::error title=macOS tests::$name: /"
done

[[ ${#keep[@]} -gt 0 ]] || { echo "No group failed."; exit 0; }
mkdir -p "$(dirname "$out")"
tar -czf "$out" -C "$logs" "${keep[@]}"
echo "Kept: ${keep[*]}"
