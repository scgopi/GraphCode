#!/usr/bin/env bash
# Every process graphcode starts goes through Process.runWithOpenSignals(): on Linux the
# plain run() hands the child a mask that blocks HUP, INT, TERM and CHLD.
set -euo pipefail
cd "${1:-$(dirname "$0")/../../..}"

plain() {
  grep -rnE '(try[?!]?[[:space:]]+[A-Za-z_][A-Za-z0-9_.!?]*\.run\(\)|Process\.run\(|\.launch\(\)|posix_spawnp?\()' \
    GraphcodeKit/Sources graphcoded/Sources graphcode-cli --include='*.swift' \
    | grep -vE '^GraphcodeKit/Sources/Platform/ProcessRunner\.swift:[0-9]+:[[:space:]]+posix_spawn\($' || true
}

found="$(plain)"
if [[ -n "$found" ]]; then
  echo "process-launch: start these with runWithOpenSignals():" >&2
  printf '%s\n' "$found" >&2
  exit 1
fi
# ProcessRunner's own posix_spawn is Darwin's, where nothing has to be opened.
awk '/#elseif canImport\(Darwin\)/ { darwin = 1 } /^  #else$/ { darwin = 0 }
  /^ +posix_spawn\($/ { seen++; if (!darwin) bad = 1 } END { exit !(seen == 1 && !bad) }' \
  GraphcodeKit/Sources/Platform/ProcessRunner.swift || {
  echo "process-launch: ProcessRunner.swift spawns outside its Darwin part" >&2
  exit 1
}
echo "process-launch: ok"
