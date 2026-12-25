#!/usr/bin/env bash
# Build the macOS test bundle once, then run its suites in several test processes at
# the same time.
#
# Most of the test time is a few suites that run real shell loops and sleep through
# their schedules, so running them beside the rest costs little CPU. Each group below
# runs in its own process with parallel testing off, as `make test` runs all of them:
# suites that share process-wide state are still never run beside each other in one
# process.
#
# The last group is everything the named groups leave out, so a new or renamed suite
# always runs. The names only balance the time; an outdated one costs speed, not coverage.
#
# GRAPHCODE_TEST_BUILD_ONLY=1 stops after the build. GRAPHCODE_COMPILATION_CACHE names a
# directory for Xcode's compilation cache.
#
# Usage: run-macos-tests.sh WORKSPACE SCHEME DESTINATION
# Tests: bash Tools/ci/tests/run-macos-tests.test.sh
set -uo pipefail

workspace="${1:?workspace}"
scheme="${2:?scheme}"
destination="${3:?destination}"

bundle="graphcodeTests"
derived="${GRAPHCODE_TEST_DERIVED_DATA:-$PWD/.build/xcode}"
logs="${GRAPHCODE_TEST_LOGS:-$PWD/.build/test-logs}"

groups=(
  "CodespaceDialScheduleTests StartOverPromptTests BroadcastMessageTests RemoteHostReleaseTests"
  "ZmxUnknownLivenessTests CodespaceSelectionTests RemoteCLIShimTests RemoteRestartTests"
)

rm -rf "$logs"
mkdir -p "$logs"

settings=()
if [[ -n "${GRAPHCODE_COMPILATION_CACHE:-}" ]]; then
  settings+=(
    COMPILATION_CACHE_ENABLE_CACHING=YES
    "COMPILATION_CACHE_CAS_PATH=$GRAPHCODE_COMPILATION_CACHE"
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=NO
  )
fi

xcodebuild -workspace "$workspace" -scheme "$scheme" -destination "$destination" \
  -derivedDataPath "$derived" ${settings[@]+"${settings[@]}"} \
  build-for-testing | xcbeautify || exit 1
[[ -n "${GRAPHCODE_TEST_BUILD_ONLY:-}" ]] && exit 0

test_runs=("$derived"/Build/Products/*.xctestrun)
if [[ ${#test_runs[@]} -ne 1 || ! -f "${test_runs[0]}" ]]; then
  echo "run-macos-tests: expected one .xctestrun file, found: ${test_runs[*]}" >&2
  exit 1
fi

run_group() { # run_group NAME FILTER...
  local name="$1"
  shift
  xcodebuild test-without-building -xctestrun "${test_runs[0]}" \
    -destination "$destination" \
    -resultBundlePath "$logs/$name.xcresult" \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 \
    -maximum-test-execution-time-allowance 180 \
    "$@" >"$logs/$name.log" 2>&1
}

names=()
pids=()
skipped=()
for index in "${!groups[@]}"; do
  only=()
  for suite in ${groups[$index]}; do
    only+=("-only-testing:$bundle/$suite")
    skipped+=("-skip-testing:$bundle/$suite")
  done
  names+=("group-$((index + 1))")
  run_group "group-$((index + 1))" "${only[@]}" &
  pids+=("$!")
done
names+=("rest")
run_group "rest" "${skipped[@]}" &
pids+=("$!")

failed=0
for index in "${!names[@]}"; do
  name="${names[$index]}"
  wait "${pids[$index]}"
  status=$?
  echo "== $name (exit $status)"
  xcbeautify <"$logs/$name.log"
  # A filter that matches nothing still exits 0, so require that tests ran.
  ran="$(sed -nE 's/.*Test run with ([0-9]+) tests?.*/\1/p' "$logs/$name.log" | sort -n | tail -1)"
  echo "== $name ran ${ran:-0} tests"
  if [[ $status -ne 0 || "${ran:-0}" -eq 0 ]]; then
    echo "::error title=macOS tests::$name failed (exit $status, ${ran:-0} tests ran)"
    failed=1
  fi
done
exit "$failed"
