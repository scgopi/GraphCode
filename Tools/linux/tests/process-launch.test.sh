#!/usr/bin/env bash
# What graphcode starts on Linux goes through Process.runWithOpenSignals(): the plain run()
# hands the child a mask that blocks HUP, INT, TERM and CHLD. Code for Windows or a Mac only
# may use the plain one.
set -euo pipefail
cd "${1:-$(dirname "$0")/../../..}"

python3 - <<'PY'
import pathlib, re, sys

START = re.compile(
    r"try[?!]?\s+[A-Za-z_][\w.!?]*\.run\(\)|Process\.run\(|\.launch\(\)|\bposix_spawnp?\(")
ELSEWHERE = re.compile(r"^#(if|elseif) (os\((Windows|macOS)\)|canImport\(Darwin\))$")
HELPER = "GraphcodeKit/Sources/Domain/ChildSignals.swift"

found = []
for root in ("GraphcodeKit/Sources", "graphcoded/Sources", "graphcode-cli"):
    for path in sorted(pathlib.Path(root).rglob("*.swift")):
        if path.as_posix() == HELPER:
            continue
        conditions = []
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            text = line.strip()
            if text.startswith("#if"):
                conditions.append(text)
            elif text.startswith("#else"):
                conditions[-1] = text
            elif text.startswith("#endif"):
                conditions.pop()
            elif START.search(text) and not any(map(ELSEWHERE.match, conditions)):
                found.append(f"{path}:{number}: {text}")
if found:
    print("process-launch: start these with runWithOpenSignals():", *found, sep="\n", file=sys.stderr)
    sys.exit(1)
print("process-launch: ok")
PY
