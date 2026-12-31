#!/usr/bin/env bash
# Starts a packed graphcode-nod on a clean, older Linux: the program itself, a search in a chat
# with a stand-in for GitHub, then a chat without any sign-in, which reaches the Copilot runtime and must say that a sign-in is missing.
set -euo pipefail

arch="" artifact_dir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) arch="${2:-}"; shift 2 ;;
    --artifact-dir) artifact_dir="${2:-}"; shift 2 ;;
    *) echo "verify-nod: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$arch" || -z "$artifact_dir" ]]; then
  echo "usage: verify-nod.sh --arch <x86_64|arm64> --artifact-dir <dir>" >&2
  exit 2
fi

name="graphcode-nod-linux-$arch"
root="$(mktemp -d /tmp/gcnod.XXXXXX)"
trap 'rm -rf "$root"' EXIT
(cd "$artifact_dir" && sha256sum -c SHA256SUMS-nod)
tar -xzf "$artifact_dir/$name.tar.gz" -C "$root"
(cd "$root/$name" && sha256sum -c SHA256SUMS)
grep -q 'Copyright GitHub' "$root/$name/LICENSE-copilot.txt"
grep -q 'Andrew Gallant' "$root/$name/LICENSE-copilot.txt"
cmp "$(dirname "${BASH_SOURCE[0]}")/licenses/bun.md" "$root/$name/LICENSE-bun.md"

export HOME="$root/home" GRAPHCODE_SUPPORT_DIR="$root/home/.graphcode"
mkdir -p "$GRAPHCODE_SUPPORT_DIR"
"$root/$name/graphcode-nod" --help | grep -q '^graphcode-nod --node'
echo "verify-nod: ok   graphcode-nod --help"
sh "$(dirname "${BASH_SOURCE[0]}")/../../NodRuntime/scripts/check-program.sh" "$root/$name/graphcode-nod"
echo "verify-nod: ok   takes no settings from the folder it starts in"

BUN_BE_BUN=1 "$root/$name/graphcode-nod" "$(dirname "${BASH_SOURCE[0]}")/../../NodRuntime/scripts/check-search.ts" \
  "$root/$name/graphcode-nod"
echo "verify-nod: ok   Copilot searches with the ripgrep in the archive"

said="$(timeout 120 "$root/$name/graphcode-nod" --list-models --engine copilot 2>&1 || true)"
echo "verify-nod: without a sign-in: ${said:0:600}"
if ! grep -qiE 'sign|auth|log ?in' <<<"$said"; then
  echo "verify-nod: the Copilot runtime did not start" >&2
  exit 1
fi
echo "verify-nod: ok   the Copilot runtime starts ($(du -sh "$root/$name" | cut -f1) unpacked)"
