#!/usr/bin/env python3
"""Split the macOS test suites into groups that take about the same time.

    split-macos-tests.py --groups N [--tests DIR] [--seconds FILE]
        Print N - 1 lines, each the suites of one test process. The last process runs
        every suite that is not printed, so a suite this script misses still runs.
    split-macos-tests.py --measure LOG...
        Print a new macos-test-seconds.txt from the logs of a run.

Suites that import the app share its `UserDefaults` between processes, so they stay
together in the last process unless macos-test-seconds.txt names them. A line there that
ends in `stays` gives only the time: its suite stays as well. --measure writes that for
every suite of the app that the file does not let go yet.
"""

import argparse
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SUITE = re.compile(
    r"^(?:@\w+(?:\(.*\))? +)*(?:(?:final|private|fileprivate) +)*"
    r"(?:struct|class|actor|enum|extension) +(\w+)"
)
INDENTED = re.compile(r"^ +(?=[@a-z])")
TEST = re.compile(r"^\s+(?:@\w+ +)*@Test\b")
PASSED = re.compile(r"Suite (\w+) passed after ([\d.]+) seconds")
IMPORTS_APP = re.compile(r"^(?:@testable )?import graphcode$", re.MULTILINE)
SECONDS_PER_TEST = 0.15  # for a suite nobody has timed
SLOW = 2.0  # quicker suites are not worth a line in the file


def find_suites(tests):
    """Each top-level suite: how many tests it has, and whether it imports the app."""
    counts, uses_app = {}, set()
    for path in sorted(tests.rglob("*.swift")):
        source = path.read_text(encoding="utf-8")
        app = bool(IMPORTS_APP.search(source))
        suite = None
        for line in source.splitlines():
            # A whole file inside `#if` is indented, and its first type is a suite all the same.
            declared = SUITE.match(line if suite else INDENTED.sub("", line))
            if declared:
                suite = declared[1]
            elif suite and TEST.match(line):
                counts[suite] = counts.get(suite, 0) + 1
                if app:
                    uses_app.add(suite)
    return counts, uses_app


def read_seconds(path):
    """The time of each suite, and the suites that stay in the last process."""
    seconds, stays = {}, set()
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith("#"):
            value, suite, *mark = line.split()
            if mark not in ([], ["stays"]):
                sys.exit(f"split-macos-tests: cannot read the line: {line}")
            seconds[suite] = float(value)
            if mark:
                stays.add(suite)
    return seconds, stays


def split(counts, uses_app, seconds, stays, groups):
    def cost(suite):
        return seconds.get(suite, counts[suite] * SECONDS_PER_TEST)

    stays = {s for s in counts if s in stays or (s in uses_app and s not in seconds)}
    loads = [0.0] * (groups - 1) + [sum(map(cost, stays))]
    members = [[] for _ in range(groups)]
    # Longest first, each to the emptiest group.
    for suite in sorted(counts.keys() - stays, key=lambda suite: (-cost(suite), suite)):
        index = loads.index(min(loads))
        loads[index] += cost(suite)
        members[index].append(suite)
    return members[:-1]


def measure(logs):
    seconds = {}
    for log in logs:
        for suite, value in PASSED.findall(log.read_text(encoding="utf-8", errors="replace")):
            seconds[suite] = max(seconds.get(suite, 0.0), float(value))
    return sorted((s for s in seconds.items() if s[1] >= SLOW), key=lambda s: (-s[1], s[0]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--groups", type=int, default=2)
    parser.add_argument("--tests", type=Path, default=HERE.parents[1] / "graphcode" / "Tests")
    parser.add_argument("--seconds", type=Path, default=HERE / "macos-test-seconds.txt")
    parser.add_argument("--measure", type=Path, nargs="+", metavar="LOG")
    options = parser.parse_args()
    counts, uses_app = find_suites(options.tests)
    seconds, stays = read_seconds(options.seconds)
    if options.measure:
        for suite, value in measure(options.measure):
            held = suite in stays or (suite in uses_app and suite not in seconds)
            print(f"{value:.1f} {suite}{' stays' if held else ''}")
        return
    for members in split(counts, uses_app, seconds, stays, options.groups):
        if not members:
            sys.exit("split-macos-tests: more groups than suites to fill them")
        print(" ".join(members))


if __name__ == "__main__":
    main()
