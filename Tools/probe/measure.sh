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
grep -aE "PROBE|recorded an issue|passed after|failed after" "$log" | cut -c1-400
