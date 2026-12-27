#!/usr/bin/env bash
# Run a command beside the later steps of a CI job, so a slow check can use the time the
# job spends on downloads.
#
#   background.sh start NAME COMMAND...   start it and return
#   background.sh finish NAME             wait for it, print its output, exit as it did
#
# Every start needs a finish in the same job: only finish reports a failure.
#
# Tests: bash Tools/ci/tests/background.test.sh
set -uo pipefail

action="${1:?start or finish}"
name="${2:?name}"
shift 2
state="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/background-$name"

case "$action" in
  start)
    [[ $# -gt 0 ]] || { echo "background: $name has no command" >&2; exit 2; }
    rm -rf "$state"
    mkdir -p "$state" || exit 1
    (
      trap '' HUP
      started=$SECONDS
      "$@"
      status=$?
      echo "$((SECONDS - started))" >"$state/seconds"
      echo "$status" >"$state/status.new"
      mv "$state/status.new" "$state/status"
    ) >"$state/log" 2>&1 </dev/null &
    echo "$!" >"$state/pid"
    ;;
  finish)
    [[ -f "$state/pid" ]] || { echo "::error title=$name::It was never started"; exit 1; }
    pid="$(<"$state/pid")"
    while [[ ! -f "$state/status" ]]; do
      if ! kill -0 "$pid" 2>/dev/null && [[ ! -f "$state/status" ]]; then
        cat "$state/log"
        echo "::error title=$name::It stopped without a result"
        exit 1
      fi
      sleep 0.5
    done
    cat "$state/log"
    status="$(<"$state/status")"
    echo "== $name took $(<"$state/seconds") s (exit $status)"
    [[ $status -eq 0 ]] || echo "::error title=$name::It failed (exit $status)"
    exit "$status"
    ;;
  *)
    echo "background: expected start or finish, got $action" >&2
    exit 2
    ;;
esac
