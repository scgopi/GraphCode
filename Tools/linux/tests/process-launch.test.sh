#!/usr/bin/env bash
# What graphcode starts on Linux goes through Process.runWithOpenSignals(): the plain run()
# hands the child a mask that blocks HUP, INT, TERM and CHLD. Code for Windows or a Mac only
# may use the plain one. A termination handler is set before the start: set later, it misses a
# child that has ended already. Nothing watches a descriptor through Dispatch, which can
# crash on Linux when the far end hangs up: DescriptorReader does.
set -euo pipefail
cd "${1:-$(dirname "$0")/../../..}"

python3 - <<'PY'
import pathlib, re, sys

START = re.compile(
    r"try[?!]?\s+[A-Za-z_][\w.!?]*\.run\(\)|Process\.run\(|\.launch\(\)|\bposix_spawnp?\(")
ELSEWHERE = re.compile(r"^#(if|elseif) (os\((Windows|macOS)\)|canImport\(Darwin\))$")
STARTED = re.compile(r"(\w+)\.runWithOpenSignals\(\)")
HANDLER = re.compile(r"(\w+)\.terminationHandler = (?!nil)")
WATCH = re.compile(
    r"\.(readability|writeability)Handler\b|\bmake(Read|Write)Source\(|\bDispatchIO\b"
    r"|InBackgroundAndNotify")
SCOPE = re.compile(r"\b(func \w+|init[?!]?|deinit)\s*[<({]")
HELPER = "GraphcodeKit/Sources/Domain/ChildSignals.swift"

found, late, watched = [], [], []
for root in ("GraphcodeKit/Sources", "graphcoded/Sources", "graphcode-cli"):
    for path in sorted(pathlib.Path(root).rglob("*.swift")):
        if path.as_posix() == HELPER:
            continue
        conditions, started = [], set()
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            text = line.strip()
            if SCOPE.search(text):
                started.clear()
            if handler := HANDLER.search(text):
                if handler[1] in started:
                    late.append(f"{path}:{number}: {text}")
            if start := STARTED.search(text):
                started.add(start[1])
            if text.startswith("#if"):
                conditions.append(text)
            elif text.startswith("#else"):
                conditions[-1] = text
            elif text.startswith("#endif"):
                conditions.pop()
            elif not any(map(ELSEWHERE.match, conditions)):
                if START.search(text):
                    found.append(f"{path}:{number}: {text}")
                if WATCH.search(text) and not text.startswith("//"):
                    watched.append(f"{path}:{number}: {text}")
if found:
    print("process-launch: start these with runWithOpenSignals():", *found, sep="\n", file=sys.stderr)
if late:
    print("process-launch: set these handlers before the start:", *late, sep="\n", file=sys.stderr)
if watched:
    print("process-launch: read these with DescriptorReader:", *watched, sep="\n", file=sys.stderr)
if found or late or watched:
    sys.exit(1)
print("process-launch: ok")
PY
