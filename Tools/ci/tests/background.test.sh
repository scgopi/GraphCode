#!/usr/bin/env bash
# Tests for Tools/ci/background.sh.
set -uo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/background.sh"
RUNNER_TEMP="$(mktemp -d)"
export RUNNER_TEMP
trap 'rm -rf "$RUNNER_TEMP"' EXIT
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

SECONDS=0
bash "$script" start slow bash -c 'echo out; echo err >&2; sleep 2; echo end'
check "start returns at once" yes "$([[ $SECONDS -lt 2 ]] && echo yes || echo no)"
out="$(bash "$script" finish slow)"
check "finish passes when the command did" 0 "$?"
check "finish waits and prints all the output" "out err end" "$(head -3 <<<"$out" | xargs)"

bash "$script" start bad bash -c 'echo why; exit 7'
out="$(bash "$script" finish bad)"
check "finish exits as the command did" 7 "$?"
check "a failure shows its output" 1 "$(grep -c '^why$' <<<"$out")"
check "a failure is annotated" 1 "$(grep -c '^::error title=bad::' <<<"$out")"

bash "$script" finish absent >/dev/null
check "finish fails for a command never started" 1 "$?"
bash "$script" start nothing 2>/dev/null
check "start needs a command" 2 "$?"

bash "$script" start killed bash -c 'sleep 30'
pkill -KILL -P "$(<"$RUNNER_TEMP/background-killed/pid")"
bash "$script" finish killed >/dev/null
check "finish fails when the command was killed" 137 "$?"
bash "$script" start gone bash -c 'sleep 2'
kill -KILL "$(<"$RUNNER_TEMP/background-gone/pid")"
bash "$script" finish gone >/dev/null
check "finish fails when nothing is left to report" 1 "$?"

echo "background: $passed passed, $failed failed"
[[ $failed -eq 0 ]]
