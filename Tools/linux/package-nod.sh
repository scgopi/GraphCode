#!/usr/bin/env bash
# Builds graphcode-nod for Linux and packs it with the Copilot runtime. Claude Code is left out:
# hosts offer GitHub Copilot only. Needs bun.
set -euo pipefail

tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$tools/package-artifacts.sh" --lib

arch="" out_dir="" max_glibc="2.35" max_bytes=200000000
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="${2:-}"; shift 2 ;;
    --out-dir) out_dir="${2:-}"; shift 2 ;;
    --max-glibc) max_glibc="${2:-}"; shift 2 ;;
    *) echo "package-nod: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$out_dir" ]]; then
  echo "usage: package-nod.sh --arch <x86_64|arm64> --out-dir <dir> [--max-glibc 2.35]" >&2
  exit 2
fi
case "$arch" in
  # Bun's usual x86_64 build needs AVX2, which older servers and some virtual machines lack.
  x86_64) platform=linux-x64 target=bun-linux-x64-baseline machine="X86-64" ;;
  arm64) platform=linux-arm64 target=bun-linux-arm64 machine="AArch64" ;;
  *) echo "package-nod: unsupported --arch '$arch'" >&2; exit 2 ;;
esac

name="graphcode-nod-linux-$arch"
stage="$(mktemp -d /tmp/gc-nod-stage.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/$name"

cd "$tools/../../NodRuntime"
bun install --frozen-lockfile --os linux --cpu "${platform#linux-}"
# package.json's build keeps Bun from reading .env and bunfig.toml in the folder Nod starts in: the project.
bun run build --minify --target="$target" --outfile "$stage/$name/graphcode-nod"
cp "node_modules/@microsoft/copilot-sdk-$platform/prebuilds/$platform/"{copilot-runtime,runtime.node} \
  "$stage/$name/"
# The runtime starts its own ripgrep for grep and glob, from this place beside itself. GitHub's
# package for arm64 holds the x64 one too.
rg="ripgrep/bin/$platform/rg"
mkdir -p "$stage/$name/${rg%/*}"
cp "node_modules/@microsoft/copilot-sdk-$platform/$rg" "$stage/$name/$rg"
cd - >/dev/null
# GitHub's terms ask for this beside every copy, and the npm package has none.
cp "$tools/licenses/copilot.txt" "$stage/$name/LICENSE-copilot.txt"
# graphcode-nod is a Bun program.
cp "$tools/licenses/bun.md" "$stage/$name/LICENSE-bun.md"

files=(graphcode-nod copilot-runtime runtime.node "$rg")
for file in "${files[@]}"; do
  if ! readelf -h "$stage/$name/$file" | grep 'Machine:' | grep -Fq "$machine"; then
    echo "package-nod: $file is not built for $arch" >&2
    exit 1
  fi
  needs="$(readelf --version-info "$stage/$name/$file" 2>/dev/null | max_glibc_from_stream)"
  echo "package-nod: $file needs glibc $needs, $(wc -c <"$stage/$name/$file") bytes"
  if [[ "$needs" != none ]] && ! version_le "$needs" "$max_glibc"; then
    echo "package-nod: $file needs a newer glibc than $max_glibc" >&2
    exit 1
  fi
done
chmod 0755 "${files[@]/#/$stage/$name/}"
chmod 0644 "$stage/$name/LICENSE-copilot.txt" "$stage/$name/LICENSE-bun.md"
(cd "$stage/$name" && sha256sum "${files[@]}" LICENSE-copilot.txt LICENSE-bun.md >SHA256SUMS)

mkdir -p "$out_dir"
tar -czf "$out_dir/$name.tar.gz" --owner=0 --group=0 -C "$stage" "$name"
bytes="$(wc -c <"$out_dir/$name.tar.gz")"
echo "package-nod: $name.tar.gz has $bytes bytes"
if ((bytes > max_bytes)); then
  echo "package-nod: larger than the agreed $max_bytes bytes" >&2
  exit 1
fi
(cd "$out_dir" && sha256sum "$name.tar.gz" >SHA256SUMS-nod)
