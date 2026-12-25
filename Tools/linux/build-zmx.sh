#!/usr/bin/env bash
# Builds ThirdParty/zmx as a static Linux musl binary using the pinned Zig toolchain.
set -euo pipefail

ZIG_VERSION="0.15.2"
ZIG_SHA256_X86_64="02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239"
ZIG_SHA256_AARCH64="958ed7d1e00d0ea76590d27666efbf7a932281b3d7ba0c6b01b0ff26498f667f"

arch=""
output=""
cache_dir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="${2:-}"; shift 2 ;;
    --output) output="${2:-}"; shift 2 ;;
    --cache-dir) cache_dir="${2:-}"; shift 2 ;;
    *) echo "build-zmx: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$arch" || -z "$output" ]]; then
  echo "Usage: build-zmx.sh --arch <x86_64|arm64> --output <path> [--cache-dir <dir>]" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mise_zig="$(sed -n 's/^zig[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$repo_root/mise.toml")"
if [[ "$mise_zig" != "$ZIG_VERSION" ]]; then
  echo "build-zmx: mise.toml pins zig $mise_zig, expected $ZIG_VERSION" >&2
  exit 1
fi

case "$arch" in
  x86_64) zig_target="x86_64-linux-musl" ;;
  arm64) zig_target="aarch64-linux-musl" ;;
  *) echo "build-zmx: unsupported --arch '$arch' (expected x86_64 or arm64)" >&2; exit 2 ;;
esac

host_machine="$(uname -m)"
case "$host_machine" in
  x86_64)
    zig_host="x86_64-linux"
    zig_sha256="$ZIG_SHA256_X86_64"
    ;;
  aarch64 | arm64)
    zig_host="aarch64-linux"
    zig_sha256="$ZIG_SHA256_AARCH64"
    ;;
  *)
    echo "build-zmx: unsupported host architecture '$host_machine'" >&2
    exit 1
    ;;
esac

zmx_dir="$repo_root/ThirdParty/zmx"
if [[ ! -f "$zmx_dir/build.zig" ]]; then
  echo "build-zmx: ThirdParty/zmx/build.zig missing (run git submodule update --init ThirdParty/zmx)" >&2
  exit 1
fi

if [[ -z "$cache_dir" ]]; then
  cache_dir="$(mktemp -d /tmp/gc-zmx-build.XXXXXX)"
  cleanup_cache=1
else
  mkdir -p "$cache_dir"
  cleanup_cache=0
fi

work_dir="$(mktemp -d /tmp/gc-zmx-prefix.XXXXXX)"
cleanup() {
  rm -rf "$work_dir"
  if [[ "$cleanup_cache" -eq 1 ]]; then
    rm -rf "$cache_dir"
  fi
}
trap cleanup EXIT

zig_dir="$cache_dir/zig-${zig_host}-${ZIG_VERSION}"
zig_bin="$zig_dir/zig"

if [[ ! -x "$zig_bin" ]]; then
  missing_pkgs=()
  command -v curl >/dev/null 2>&1 || missing_pkgs+=(curl ca-certificates)
  command -v xz >/dev/null 2>&1 || missing_pkgs+=(xz-utils)
  if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends "${missing_pkgs[@]}"
    else
      echo "build-zmx: missing required tools: ${missing_pkgs[*]}" >&2
      exit 1
    fi
  fi

  tarball="$cache_dir/zig-${zig_host}-${ZIG_VERSION}.tar.xz"
  url="https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_host}-${ZIG_VERSION}.tar.xz"
  if [[ ! -f "$tarball" ]]; then
    curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
      --output "${tarball}.part" "$url"
    mv "${tarball}.part" "$tarball"
  fi

  actual_sha="$(sha256sum "$tarball" | awk '{print $1}')"
  if [[ "$actual_sha" != "$zig_sha256" ]]; then
    rm -f "$tarball"
    echo "build-zmx: SHA-256 mismatch for $tarball (got $actual_sha, expected $zig_sha256)" >&2
    exit 1
  fi

  rm -rf "$zig_dir"
  tar -xJf "$tarball" -C "$cache_dir"
fi

"$zig_bin" version
(
  cd "$zmx_dir"
  "$zig_bin" build \
    -Dtarget="$zig_target" \
    -Doptimize=ReleaseFast \
    --prefix "$work_dir" \
    --global-cache-dir "$cache_dir/zig-global-cache"
)

if [[ ! -x "$work_dir/bin/zmx" ]]; then
  echo "build-zmx: expected binary at $work_dir/bin/zmx" >&2
  exit 1
fi

mkdir -p "$(dirname "$output")"
cp "$work_dir/bin/zmx" "$output"
chmod 0755 "$output"
echo "build-zmx: built $output ($zig_target, zig $ZIG_VERSION)"
