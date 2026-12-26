#!/usr/bin/env bash
# Puts the Linux archives of both processors and one SHA256SUMS for them into one folder,
# ready to attach to a GitHub release. Host setup downloads exactly these three files.
#
# usage: collect-release-files.sh --from <folder> --out-dir <folder>
#   --from holds the workflow artifacts graphcode-linux-x86_64/ and graphcode-linux-arm64/,
#   as `gh run download <run> --dir <folder>` leaves them.
set -euo pipefail

from="" out_dir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) from="${2:-}"; shift 2 ;;
    --out-dir) out_dir="${2:-}"; shift 2 ;;
    *) echo "collect-release-files: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$from" || -z "$out_dir" ]]; then
  echo "usage: collect-release-files.sh --from <folder> --out-dir <folder>" >&2
  exit 2
fi
if [[ -e "$out_dir" && -n "$(ls -A "$out_dir")" ]]; then
  echo "collect-release-files: $out_dir is not empty" >&2
  exit 1
fi

if command -v sha256sum >/dev/null; then sha256=(sha256sum); else sha256=(shasum -a 256); fi

# Everything is checked before the first file is copied.
names=()
for arch in x86_64 arm64; do
  name="graphcode-linux-$arch.tar.gz"
  folder="$from/graphcode-linux-$arch"
  if [[ ! -f "$folder/$name" || ! -f "$folder/SHA256SUMS" ]]; then
    echo "collect-release-files: $folder needs $name and SHA256SUMS" >&2
    exit 1
  fi
  if [[ "$(cat "$folder/SHA256SUMS")" != "$(cd "$folder" && "${sha256[@]}" "$name")" ]]; then
    echo "collect-release-files: $name does not match its checksum" >&2
    exit 1
  fi
  names+=("$name")
done

mkdir -p "$out_dir"
for arch in x86_64 arm64; do
  cp "$from/graphcode-linux-$arch/graphcode-linux-$arch.tar.gz" "$out_dir/"
done
(cd "$out_dir" && "${sha256[@]}" "${names[@]}" >SHA256SUMS)
cat "$out_dir/SHA256SUMS"
