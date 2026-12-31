#!/usr/bin/env bash
# Puts the Linux files of both processors into one folder, ready to attach to a GitHub release:
# two archives with SHA256SUMS for every host, and two with SHA256SUMS-nod for hosts with
# GraphCode Nod. Host setup downloads exactly these six files.
#
# usage: collect-release-files.sh --from <folder> --out-dir <folder>
#   --from holds the workflow artifacts graphcode-linux-{x86_64,arm64}/ and
#   graphcode-nod-linux-{x86_64,arm64}/, as `gh run download <run> --dir <folder>` leaves them.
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
sums_of() { [[ "$1" == graphcode-nod-* ]] && echo SHA256SUMS-nod || echo SHA256SUMS; }
all=(graphcode-linux-{x86_64,arm64} graphcode-nod-linux-{x86_64,arm64})
for bundle in "${all[@]}"; do
  name="$bundle.tar.gz" folder="$from/$bundle" sums="$(sums_of "$bundle")"
  if [[ ! -f "$folder/$name" || ! -f "$folder/$sums" ]]; then
    echo "collect-release-files: $folder needs $name and $sums" >&2
    exit 1
  fi
  if [[ "$(cat "$folder/$sums")" != "$(cd "$folder" && "${sha256[@]}" "$name")" ]]; then
    echo "collect-release-files: $name does not match its checksum" >&2
    exit 1
  fi
done

mkdir -p "$out_dir"
for bundle in "${all[@]}"; do
  cp "$from/$bundle/$bundle.tar.gz" "$out_dir/"
  (cd "$out_dir" && "${sha256[@]}" "$bundle.tar.gz") >>"$out_dir/$(sums_of "$bundle")"
done
cat "$out_dir/SHA256SUMS" "$out_dir/SHA256SUMS-nod"
