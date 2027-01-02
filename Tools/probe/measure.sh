#!/usr/bin/env bash
# measure.sh ROUND NAME TEST
mkdir -p "$RUNNER_TEMP/out"
log="$RUNNER_TEMP/out/$1-$2.log"
echo "PROBE ROUND $1 $2, load $(sysctl -n vm.loadavg), swap $(sysctl -n vm.swapusage)"
start=$SECONDS
perl -e 'alarm 1200; exec @ARGV' xcodebuild test-without-building \
  -xctestrun "$RUNNER_TEMP/products/$2"/*.xctestrun \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  "-only-testing:graphcodeTests/$3" >"$log" 2>&1
echo "PROBE END $1 $2 exit $? after $((SECONDS - start)) s"
ran=$(sed -nE 's/.*Test run with ([0-9]+) tests?.*/\1/p' "$log" | sort -n | tail -1)
[[ ${ran:-0} -gt 0 ]] || { echo "PROBE no test ran"; exit 1; }
grep -aE "PROBE|recorded an issue|passed after|failed after" "$log" | cut -c1-400
