#!/usr/bin/env bash
# Verifies a Linux workflow artifact starts cleanly on an older Linux distribution
# without Swift installed, and reports the oldest glibc proven.
set -euo pipefail

parse_ldd_glibc_version() {
  printf '%s\n' "$1" | sed -n 's/.*[[:space:]]\([0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -n 1
}

has_missing_shared_libs() {
  grep -q '=> not found'
}

is_static_ldd_output() {
  grep -Eq 'not a dynamic executable|statically linked'
}

if [[ "${1:-}" == "--lib" ]]; then
  return 0 2>/dev/null || exit 0
fi

arch=""
artifact_dir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="${2:-}"; shift 2 ;;
    --artifact-dir) artifact_dir="${2:-}"; shift 2 ;;
    *) echo "verify-artifacts: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$arch" || -z "$artifact_dir" ]]; then
  echo "Usage: verify-artifacts.sh --arch <x86_64|arm64> --artifact-dir <dir>" >&2
  exit 2
fi

bundle_name="graphcode-linux-${arch}"
tarball="$artifact_dir/${bundle_name}.tar.gz"
if [[ ! -f "$tarball" ]]; then
  echo "verify-artifacts: missing tarball $tarball" >&2
  exit 1
fi

(
  cd "$artifact_dir"
  sha256sum -c SHA256SUMS
)

verify_root="$(mktemp -d /tmp/gcverify.XXXXXX)"
daemon_pid=""
cleanup() {
  if [[ -n "$daemon_pid" ]]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$verify_root"
}
trap cleanup EXIT INT TERM

tar -xzf "$tarball" -C "$verify_root"
bin_dir="$verify_root/$bundle_name"

(
  cd "$bin_dir"
  sha256sum -c SHA256SUMS
)

os_pretty="$(awk -F= '$1 == "PRETTY_NAME" { gsub(/^"|"$/, "", $2); print $2 }' /etc/os-release 2>/dev/null || echo "unknown")"
# Not piped to `head`: under pipefail, ldd dying of SIGPIPE would fail this script.
ldd_version="$(ldd --version 2>&1)"
ldd_header="${ldd_version%%$'\n'*}"
proven_glibc="$(parse_ldd_glibc_version "$ldd_header")"
if [[ -z "$proven_glibc" ]]; then
  echo "verify-artifacts: could not determine glibc version from: $ldd_header" >&2
  exit 1
fi

if command -v swift >/dev/null 2>&1; then
  echo "verify-artifacts: expected a clean distribution without Swift installed, found $(command -v swift)" >&2
  exit 1
fi

zmx_ldd="$(ldd "$bin_dir/zmx" 2>&1 || true)"
if ! printf '%s\n' "$zmx_ldd" | is_static_ldd_output; then
  echo "verify-artifacts: expected static zmx binary, got:" >&2
  echo "$zmx_ldd" >&2
  exit 1
fi

for name in graphcoded graphcode; do
  out="$(ldd "$bin_dir/$name" 2>&1)"
  if printf '%s\n' "$out" | has_missing_shared_libs; then
    echo "verify-artifacts: $name has unresolved shared libraries on $os_pretty (glibc $proven_glibc):" >&2
    echo "$out" >&2
    exit 1
  fi
  if printf '%s\n' "$out" | grep -q 'libswift'; then
    echo "verify-artifacts: $name unexpectedly links libswift:" >&2
    echo "$out" >&2
    exit 1
  fi
done

# 1. Start zmx standalone.
zmx_ver="$("$bin_dir/zmx" version)"
echo "verify-artifacts: ok   zmx version -> $zmx_ver"

# 2. Start graphcode standalone.
"$bin_dir/graphcode" >/dev/null
echo "verify-artifacts: ok   graphcode usage"

# 3. Start graphcoded against a throwaway support directory and exercise CLI verbs.
support="$verify_root/support"
project="$verify_root/project"
mkdir -p "$support" "$project"
export GRAPHCODE_SUPPORT_DIR="$support"

"$bin_dir/graphcoded" >"$support/daemon.out" 2>&1 &
daemon_pid=$!

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [[ -S "$support/graphcoded.sock" ]] && break
  sleep 0.25
done

if [[ ! -S "$support/graphcoded.sock" ]]; then
  echo "verify-artifacts: graphcoded never created $support/graphcoded.sock" >&2
  cat "$support/daemon.out" >&2 || true
  exit 1
fi

for cmd in \
  "status $project" \
  "mail post $project --topic verify older-distro-smoke" \
  "mail read $project 1" \
  "projects"; do
  # shellcheck disable=SC2086
  "$bin_dir/graphcode" $cmd >"$support/cmd.out" 2>&1
  echo "verify-artifacts: ok   graphcode $cmd"
done

kill "$daemon_pid" 2>/dev/null || true
wait "$daemon_pid" 2>/dev/null || true
daemon_pid=""

graphcoded_sym="$(awk -F= '$1 == "graphcoded_max_glibc" { print $2 }' "$bin_dir/COMPATIBILITY.txt")"
graphcode_sym="$(awk -F= '$1 == "graphcode_max_glibc" { print $2 }' "$bin_dir/COMPATIBILITY.txt")"

echo "verify-artifacts: PROVEN oldest glibc=$proven_glibc on $os_pretty ($arch); graphcoded max GLIBC=$graphcoded_sym; graphcode max GLIBC=$graphcode_sym; zmx=static musl"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  cat >>"$GITHUB_STEP_SUMMARY" <<EOF
### Linux artifact verification ($arch)

| Field | Value |
| --- | --- |
| Artifact | \`${bundle_name}.tar.gz\` |
| Distribution tested | ${os_pretty} (no Swift installed) |
| Oldest glibc proven | **glibc ${proven_glibc}** |
| \`graphcoded\` max GLIBC symbol | \`${graphcoded_sym}\` |
| \`graphcode\` max GLIBC symbol | \`${graphcode_sym}\` |
| \`zmx\` linkage | static musl (no glibc dependency) |
| Runtime checks | \`zmx version\`, \`graphcode\`, \`graphcoded\` socket + \`status\`/\`mail post\`/\`mail read\`/\`projects\` |
EOF
fi
