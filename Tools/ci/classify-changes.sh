#!/usr/bin/env bash
# Decide which expensive CI suites a change needs.
#
# Prints (and appends to $GITHUB_OUTPUT when set) one line per suite:
#   windows=true|false  macos=true|false  linux=true|false  native_a11y=true|false
#   windows_selftests=true|false  windows_release=true|false  handover=true|false
#
# `windows_selftests` and `windows_release` narrow a Windows run. `windows_selftests` covers the Zig shell's unit
# tests and the self-tests of the Windows scripts, which product Swift cannot affect.
# `windows_release` covers the checks that compile the release first; pull requests leave
# them to the run on main unless they change the pinned tools those checks also cache.
# `handover` narrows a Linux run: the handover between two daemons cannot be affected by the
# app or by its tests.
#
# Only pull_request events are narrowed. Every other event (push, merge_group,
# workflow_dispatch, schedule) gets full validation. Anything the classifier cannot
# account for — an unknown path, an empty change list, a diff it cannot compute —
# also gets full validation: it fails safe, never quiet.
#
# A pull request that changes nothing in Project.swift but the version of a release needs no
# suite for that file: everything else in it has passed on the pull request that brought it.
#
# Usage:
#   classify-changes.sh --event NAME --base SHA --head SHA   # diff base...head
#   classify-changes.sh --event NAME --stdin                 # newline-separated paths
#
# Tests: bash Tools/ci/tests/classify-changes.test.sh
set -uo pipefail

event=""
base=""
head=""
from_stdin=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --event) event="${2:-}"; shift 2 ;;
    --base) base="${2:-}"; shift 2 ;;
    --head) head="${2:-}"; shift 2 ;;
    --stdin) from_stdin=1; shift ;;
    *) echo "classify-changes: unknown argument: $1" >&2; exit 2 ;;
  esac
done

windows=false
macos=false
linux=false
native_a11y=false
windows_selftests=false
windows_release=false
handover=false

emit() {
  local line
  for line in "windows=$windows" "macos=$macos" "linux=$linux" "native_a11y=$native_a11y" \
    "windows_selftests=$windows_selftests" "windows_release=$windows_release" \
    "handover=$handover"; do
    echo "$line"
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
      echo "$line" >>"$GITHUB_OUTPUT"
    fi
  done
}

all() {
  windows=true
  macos=true
  linux=true
  native_a11y=true
  windows_selftests=true
  windows_release=true
  handover=true
}

if [[ "$event" != "pull_request" ]]; then
  echo "classify-changes: event '${event:-unset}' is not pull_request; running every suite." >&2
  all
  emit
  exit 0
fi

paths=()
if [[ $from_stdin -eq 1 ]]; then
  while IFS= read -r path || [[ -n "$path" ]]; do
    path="${path%$'\r'}"
    [[ -n "$path" ]] && paths+=("$path")
  done
else
  if [[ -z "$base" || -z "$head" ]]; then
    echo "classify-changes: --base and --head are required without --stdin; running every suite." >&2
    all
    emit
    exit 0
  fi
  if ! diff_output="$(git diff --no-renames --name-only "$base...$head" 2>&1)"; then
    echo "classify-changes: could not diff $base...$head; running every suite." >&2
    echo "$diff_output" >&2
    all
    emit
    exit 0
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] && paths+=("$path")
  done <<<"$diff_output"
fi

if [[ ${#paths[@]} -eq 0 ]]; then
  echo "classify-changes: no changed paths found; running every suite." >&2
  all
  emit
  exit 0
fi

# True only when each changed line of Project.swift is one of the two lines of the version, as a
# release writes them. With --stdin there is no diff to look at, so it is false.
only_version_changed() {
  [[ $from_stdin -eq 0 ]] || return 1
  local version='"CFBundleShortVersionString": "[0-9]+\.[0-9]+\.[0-9]+(-beta[0-9]+)?",'
  local build='"CFBundleVersion": "[0-9]+",'
  local patch changed
  patch="$(git diff --no-renames --no-ext-diff --no-color -U0 "$base...$head" -- Project.swift)" || return 1
  # A change of the file's mode, or of one side only, is not a new version.
  grep -qE '^(old|new|deleted) ' <<<"$patch" && return 1
  changed="$(sed -n '/^@@/,$p' <<<"$patch" | grep -E '^[-+]')"
  [[ -n "$changed" ]] || return 1
  grep -qvE "^[-+] *($version|$build)$" <<<"$changed" && return 1
  local key
  for key in CFBundleShortVersionString CFBundleVersion; do
    [[ "$(grep -c "^-.*\"$key\"" <<<"$changed")" == "$(grep -c "^+.*\"$key\"" <<<"$changed")" ]] || return 1
  done
}

# Package.swift lists what the Windows build compiles from GraphcodeKit: whole folders and
# single files under `sources:`, minus `exclude:`. Reading it here keeps the two in step.
manifest="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/Package.swift"
windows_kit_list() { # windows_kit_list sources|exclude
  sed 's|//.*||' "$manifest" 2>/dev/null | awk -v list="$1" '
    /^#if os\(Windows\)/ { on=1 }
    /^#else/ { exit }
    on && $0 ~ "^ *" list ": \\[" { inside=1 }
    inside { line=$0; while (match(line, /"[^"]+"/)) { print substr(line, RSTART+1, RLENGTH-2); line=substr(line, RSTART+RLENGTH) } }
    inside && /\]/ { exit }
  '
}
windows_kit_sources="$(windows_kit_list sources)"
windows_kit_excludes="$(windows_kit_list exclude)"

listed() { # listed PATH LIST: PATH is an entry of LIST, or inside a folder that is
  local entry
  while IFS= read -r entry; do
    [[ -n "$entry" && ( "$1" == "$entry" || "$1" == "$entry"/* ) ]] && return 0
  done <<<"$2"
  return 1
}

# True only for a GraphcodeKit source the Windows build certainly leaves out.
outside_windows_kit() {
  local source="${1#GraphcodeKit/Sources/}"
  [[ "$source" != "$1" && "$source" == *.swift && -n "$windows_kit_sources" ]] || return 1
  # The Windows checks also read some sources by name, as text.
  if grep -rqF --exclude-dir=.build -- "$(basename "$source")" \
    "$(dirname "$manifest")/Tools/windows" "$(dirname "$manifest")/windows-tests"; then
    return 1
  fi
  listed "$source" "$windows_kit_excludes" || ! listed "$source" "$windows_kit_sources"
}

# True only for product Swift that no Windows self-test reads by name. A failed search
# counts as a reader, so it fails safe.
outside_windows_selftests() {
  case "$1" in
    GraphcodeKit/*.swift | MailroomKit/*.swift | graphcoded/*.swift | graphcode-cli/*.swift | \
      windows-tests/*.swift) ;;
    *) return 1 ;;
  esac
  local root found
  root="$(dirname "$manifest")"
  grep -rqF -- "$(basename "$1")" "$root/Tools/windows/Tests" \
    "$root/Tools/windows/ValidationRunner" "$root/graphcode-windows/src" 2>/dev/null
  found=$?
  [[ $found -eq 1 ]]
}

for path in "${paths[@]}"; do
  matched=0

  if [[ "$path" == Project.swift ]] && only_version_changed; then
    echo "classify-changes: only the version changed in Project.swift; it needs no suite." >&2
    continue
  fi

  # Shared folders hold some sources that belong to one platform. Those run that
  # platform's suite, plus Linux, which lints every Swift file.
  case "$path" in
    GraphcodeKit/Sources/IPC/Windows*.swift | GraphcodeKit/Sources/Platform/Windows*.swift | \
      GraphcodeKit/Sources/Sessions/Windows*.swift | \
      graphcode-cli/Sources/Windows*.swift | graphcode-cli/WindowsCardTransferCore/*)
      windows=true; linux=true
      outside_windows_selftests "$path" || windows_selftests=true
      continue ;;
  esac
  if outside_windows_kit "$path"; then
    macos=true; linux=true; handover=true; continue
  fi

  # The classifier governs every gated suite, so a change to it re-runs them all.
  case "$path" in
    Tools/ci/*) all; matched=1 ;;
  esac

  # Run the native provider independently on PRs touching its implementation,
  # fixture, harness, or workflow; it needs only the hosted MSVC/Windows SDK.
  case "$path" in
    graphcode-windows/src/AccessibilityProvider.cpp | \
      graphcode-windows/src/AccessibilityProvider.h | \
      Tools/windows/Tests/AccessibilityProvider.Native.Tests.* | \
      .github/workflows/windows-hardening.yml)
      native_a11y=true; matched=1 ;;
  esac

  # Windows: the Zig shell, its validation/bootstrap/packaging tooling, the Windows
  # Swift tests, the investigation spikes validate.ps1 builds, and the shared Swift
  # products and pins the Windows build consumes.
  case "$path" in
    graphcode-windows/* | Tools/windows/* | Tools/tdd/* | windows-tests/* | \
      investigation/spikes/* | investigation/visual-baseline/* | \
      GraphcodeKit/* | MailroomKit/* | graphcoded/* | graphcode-cli/* | \
      Package.swift | Package.resolved | mise.toml | .gitattributes | \
      .github/workflows/windows-*.yml)
      windows=true; matched=1
      outside_windows_selftests "$path" || windows_selftests=true ;;
  esac
  case "$path" in
    graphcode-windows/provider-pins.json | Tools/windows/bootstrap.ps1) windows_release=true ;;
  esac

  # macOS shared Swift regression: the app, kit, daemon, CLI, the portable Swift
  # package, Tuist/SwiftPM/lint configuration, submodules, icon sources, and the
  # scripts that make and the portable setup run.
  case "$path" in
    graphcode/* | GraphcodeKit/* | MailroomKit/* | graphcoded/* | graphcode-cli/* | \
      investigation/spikes/swift-portable/* | \
      Package.swift | Package.resolved | Project.swift | Tuist.swift | Tuist/* | \
      Makefile | mise.toml | .swiftlint.yml | .swift-format | .gitattributes | \
      .gitmodules | ThirdParty/* | scripts/* | Tools/portable-prepare.py | \
      Tools/icon/* | Tools/zig-sdk-shim/* | \
      .github/actions/macos-third-party/* | .github/actions/macos-swift-cache/* | \
      .github/workflows/macos-shared-regression.yml | \
      .github/workflows/macos-cache-warmer.yml)
      macos=true; matched=1 ;;
    # UsageReportTests.swift compares these with what the app sends.
    Tools/usage-worker/src/report.js | Tools/usage-worker/test/report.json)
      macos=true; matched=1 ;;
  esac

  # Linux: everything `swift format` lints and `swift build` compiles, plus the CLI
  # smoke script, Linux artifact scripts, zmx submodule, and the workflow itself.
  case "$path" in
    graphcode/* | GraphcodeKit/* | MailroomKit/* | graphcoded/* | graphcode-cli/* | \
      Package.swift | Package.resolved | .swift-format | .gitattributes | \
      ThirdParty/zmx | scripts/* | Tools/linux/* | .github/workflows/linux.yml)
      linux=true; matched=1 ;;
  esac
  case "$path" in
    GraphcodeKit/* | MailroomKit/* | graphcoded/* | graphcode-cli/* | \
      Package.swift | Package.resolved | ThirdParty/zmx | scripts/* | \
      Tools/linux/* | .github/workflows/linux.yml)
      handover=true ;;
  esac

  [[ $matched -eq 1 ]] && continue

  # Paths no gated suite reads. The source screenshots are still privacy-scanned
  # by the ungated investigation job. DCO and TDD-evidence run on every PR.
  case "$path" in
    *.md | docs/* | screenshots/* | investigation/contracts/* | \
      investigation/macos-parity-evidence/evidence/* | \
      LICENSE | DCO | .env.example | .github/PULL_REQUEST_TEMPLATE.md | \
      .github/ISSUE_TEMPLATE/* | .github/workflows/dco.yml | \
      Tools/usage-worker/* | .github/workflows/usage-worker.yml | \
      .github/workflows/tdd-evidence.yml | .github/workflows/macos-runner-retry.yml)
      continue ;;
  esac

  echo "classify-changes: unclassified path '$path'; running every suite." >&2
  all
done

emit
