#!/usr/bin/env bash
# Tests for Tools/ci/run-macos-tests.sh and split-macos-tests.py, against stand-ins for
# xcodebuild and xcbeautify.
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
# A file for each call: the groups run at the same time, and lines this long would mix.
echo "$*" >"$CALLS/$$"
case " $* " in
  *" build-for-testing "*)
    [[ "${STUB_MODE:-}" == build-fails ]] && exit 65
    mkdir -p "$GRAPHCODE_TEST_DERIVED_DATA/Build/Products"
    : >"$GRAPHCODE_TEST_DERIVED_DATA/Build/Products/graphcode.xctestrun" ;;
  *)
    count=7
    [[ "${STUB_MODE:-}" == empty-group && "$*" == *-only-testing:* ]] && count=0
    echo "✔ Test run with $count tests in 1 suite passed after 0.1 seconds."
    [[ "${STUB_MODE:-}" == crashes ]] && printf '%s\n' "Restarting after unexpected exit in SlowTests" \
      '✘ Test late(isPost:) recorded an issue with 1 argument isPost → true' && exit 65
    [[ "${STUB_MODE:-}" == group-fails && "$*" == *-only-testing:*ZmxUnknown* ]] && exit 65
    [[ "${STUB_MODE:-}" == rest-fails && "$*" == *-skip-testing:* ]] && exit 65 ;;
esac
exit 0
STUB
printf '#!/usr/bin/env bash\ncat\n' >"$work/bin/xcbeautify"
chmod +x "$work/bin/"*

run() { # run MODE
  local status
  rm -rf "$work/derived" "$work/calls.d"
  mkdir "$work/calls.d"
  PATH="$work/bin:$PATH" CALLS="$work/calls.d" STUB_MODE="$1" \
    GRAPHCODE_TEST_DERIVED_DATA="$work/derived" GRAPHCODE_TEST_LOGS="$work/logs" \
    bash "$runner" w.xcworkspace graphcode platform=macOS >"$work/out" 2>&1
  status=$?
  find "$work/calls.d" -type f -exec cat {} + >"$work/calls"
  return "$status"
}

run ok
check "passes when every group passes" 0 "$?"
check "builds once" 1 "$(grep -c build-for-testing "$work/calls")"
check "runs four processes" 4 "$(grep -c test-without-building "$work/calls")"
check "what the named groups run is exactly what the last group skips" \
  "$(grep -oE -- '-only-testing:\S+' "$work/calls" | cut -d: -f2 | sort)" \
  "$(grep -oE -- '-skip-testing:\S+' "$work/calls" | cut -d: -f2 | sort)"
check "no suite is in two groups" "" \
  "$(grep -oE -- '-only-testing:\S+' "$work/calls" | sort | uniq -d)"
check "suites that share the app's settings stay out of the named groups" 0 \
  "$(grep -cE -- '-only-testing:graphcodeTests/(ProjectFeatureTests|LoopWorkspaceFeatureTests)( |$)' "$work/calls")"
GRAPHCODE_TEST_GROUPS=3 run ok
check "runs as many processes as it is told to" 3 "$(grep -c test-without-building "$work/calls")"
GRAPHCODE_TEST_GROUPS=9999 run ok
check "a split that fails fails the run" 1 "$?"
check "a split that fails runs nothing" 0 "$(wc -l <"$work/calls" | tr -d ' ')"
GRAPHCODE_TEST_BUILD_ONLY=1 run ok
check "build-only passes" 0 "$?"
check "build-only runs no tests" 0 "$(grep -c test-without-building "$work/calls")"
for mode in build-fails group-fails rest-fails empty-group; do
  run "$mode"
  check "$mode fails the run" 1 "$?"
done
printf '#!/usr/bin/env bash\ncat >/dev/null\n' >"$work/bin/xcbeautify"
run crashes
check "a test process that died is named, though xcbeautify hides it" 4 \
  "$(grep -c 'Restarting after unexpected exit in SlowTests' "$work/out")"
check "so is the case that failed of a test with arguments" 4 \
  "$(grep -c 'recorded an issue with 1 argument isPost → true' "$work/out")"

mkdir "$work/tests"
suite() { # suite NAME TESTS [IMPORT]
  printf '%s\n@Suite\nstruct %s {\n' "${3:-import GraphcodeKit}" "$1"
  for ((index = 0; index < $2; index++)); do printf '  @Test func t%s() {}\n' "$index"; done
  printf '}\n'
}
suite SlowTests 1 >"$work/tests/Slow.swift"
suite MediumTests 1 >"$work/tests/Medium.swift"
suite QuickTests 3 >"$work/tests/Quick.swift"
suite ScreenTests 9 '@testable import graphcode' >"$work/tests/Screen.swift"
suite TimedScreenTests 1 '@testable import graphcode' >"$work/tests/TimedScreen.swift"
printf 'extension QuickTests {\n  @Test func more() {}\n}\nstruct Helper {}\n' >"$work/tests/More.swift"
printf '# comment\n50.0 SlowTests\n30 MediumTests\n25 TimedScreenTests\n99 GoneTests\n' >"$work/seconds"
split() { python3 "$here/../split-macos-tests.py" --tests "$work/tests" --seconds "$work/seconds" "$@"; }
check "puts the longest suites first, each in the emptiest group" \
  "SlowTests|MediumTests|" "$(split --groups 3 | tr '\n' '|')"
check "an app suite leaves the last group only when it is timed" \
  "SlowTests|MediumTests|TimedScreenTests|QuickTests|" "$(split --groups 5 | tr '\n' '|')"
printf '#if os(macOS)\n  @Suite\n  struct InsideTests {\n    struct Helper {}\n    @Test func one() {}\n  }\n#endif\n' \
  >"$work/tests/Inside.swift"
check "finds the suite of a file that is inside #if" \
  "SlowTests|MediumTests|TimedScreenTests|QuickTests|InsideTests|" "$(split --groups 6 | tr '\n' '|')"
rm "$work/tests/Inside.swift"
printf '90 ScreenTests stays\n' >>"$work/seconds"
check "a suite that stays is never in a named group" 0 "$(split --groups 4 | grep -c '\bScreenTests\b')"
check "and its time keeps others out of the last group" \
  "SlowTests QuickTests|MediumTests TimedScreenTests|" "$(split --groups 3 | tr '\n' '|')"
printf '9 QuickTests later\n' >"$work/unreadable"
check "a mark it does not know stops it" 1 "$(split --seconds "$work/unreadable" >/dev/null 2>&1; echo $?)"
check "stops when there are more groups than suites" 1 "$(split --groups 9 >/dev/null 2>&1; echo $?)"
printf 'Suite SlowTests passed after 7.25 seconds.\nSuite QuickTests passed after 0.5 seconds.\n' >"$work/run.log"
check "measures the slow suites of a run" "7.2 SlowTests" \
  "$(python3 "$here/../split-macos-tests.py" --measure "$work/run.log")"
printf 'Suite %s passed after 5.0 seconds.\n' ScreenTests TimedScreenTests QuickTests NewScreenTests >"$work/run.log"
suite NewScreenTests 1 '@testable import graphcode' >"$work/tests/NewScreen.swift"
check "a measured app suite stays until the file lets it go" \
  "5.0 NewScreenTests stays|5.0 QuickTests|5.0 ScreenTests stays|5.0 TimedScreenTests|" \
  "$(split --measure "$work/run.log" | tr '\n' '|')"

echo "run-macos-tests: $passed passed, $failed failed"
[[ $failed -eq 0 ]]
