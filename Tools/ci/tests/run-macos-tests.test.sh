#!/usr/bin/env bash
# Tests for Tools/ci/run-macos-tests.sh, against stand-ins for xcodebuild and xcbeautify.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
runner="$here/../run-macos-tests.sh"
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
cat >"$work/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
case " $* " in
  *" build-for-testing "*)
    [[ "${STUB_MODE:-}" == build-fails ]] && exit 65
    mkdir -p "$GRAPHCODE_TEST_DERIVED_DATA/Build/Products"
    : >"$GRAPHCODE_TEST_DERIVED_DATA/Build/Products/graphcode.xctestrun" ;;
  *)
    count=7
    [[ "${STUB_MODE:-}" == empty-group && "$*" == *-only-testing:* ]] && count=0
    echo "✔ Test run with $count tests in 1 suite passed after 0.1 seconds."
    [[ "${STUB_MODE:-}" == group-fails && "$*" == *-only-testing:*ZmxUnknown* ]] && exit 65
    [[ "${STUB_MODE:-}" == rest-fails && "$*" == *-skip-testing:* ]] && exit 65 ;;
esac
exit 0
STUB
printf '#!/usr/bin/env bash\ncat\n' >"$work/bin/xcbeautify"
chmod +x "$work/bin/"*

run() { # run MODE
  : >"$work/calls"
  rm -rf "$work/derived"
  PATH="$work/bin:$PATH" CALLS="$work/calls" STUB_MODE="$1" \
    GRAPHCODE_TEST_DERIVED_DATA="$work/derived" GRAPHCODE_TEST_LOGS="$work/logs" \
    bash "$runner" w.xcworkspace graphcode platform=macOS >"$work/out" 2>&1
}

run ok
check "passes when every group passes" 0 "$?"
check "builds once" 1 "$(grep -c build-for-testing "$work/calls")"
check "runs three processes" 3 "$(grep -c test-without-building "$work/calls")"
check "what the named groups run is exactly what the last group skips" \
  "$(grep -oE -- '-only-testing:\S+' "$work/calls" | cut -d: -f2 | sort)" \
  "$(grep -oE -- '-skip-testing:\S+' "$work/calls" | cut -d: -f2 | sort)"
check "no suite is in two groups" "" \
  "$(grep -oE -- '-only-testing:\S+' "$work/calls" | sort | uniq -d)"
for suite in $(grep -oE -- '-only-testing:\S+' "$work/calls" | sed 's|.*/||'); do
  check "$suite exists" 1 "$(grep -rhE "^struct $suite( |\$)" "$here/../../../graphcode/Tests" | wc -l | tr -d ' ')"
done
GRAPHCODE_TEST_BUILD_ONLY=1 run ok
check "build-only passes" 0 "$?"
check "build-only runs no tests" 0 "$(grep -c test-without-building "$work/calls")"
for mode in build-fails group-fails rest-fails empty-group; do
  run "$mode"
  check "$mode fails the run" 1 "$?"
done

echo "run-macos-tests: $passed passed, $failed failed"
[[ $failed -eq 0 ]]
