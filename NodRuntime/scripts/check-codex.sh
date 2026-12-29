#!/bin/bash
# Whether a Codex release may be added to docs/nod-versions.json: the trial with the real
# program and a scripted model. No account, no cost, nothing installed.
#
#   scripts/check-codex.sh 0.181.0          downloads it from npm (about 130 MB) into a folder of its own
#   scripts/check-codex.sh /path/to/codex   uses that one
#
# It runs the engine of this checkout. Older betas read the same list, so run it from the
# oldest release that does as well. A new tool, switch or request is printed and fails:
# look at it, then record it with NOD_CODEX_RECORD=1.
set -euo pipefail
wanted=${1:?a version or a path}
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/check-codex.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [ -x "$wanted" ]; then
  program=$wanted
else
  [[ $wanted =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "check-codex: $wanted is not a release" >&2; exit 2; }
  about=$(curl -fsS "https://registry.npmjs.org/@openai%2fcodex/$wanted-darwin-arm64")
  read -r url sum < <(python3 -Ic 'import json, sys; dist = json.loads(sys.argv[1])["dist"]; print(dist["tarball"], dist["integrity"])' "$about")
  curl -fsS -o "$work/codex.tgz" "$url"
  [ "sha512-$(openssl dgst -sha512 -binary "$work/codex.tgz" | openssl base64 -A)" = "$sum" ] || { echo "check-codex: the download is damaged" >&2; exit 1; }
  mkdir "$work/program"
  tar -xzf "$work/codex.tgz" -C "$work/program"
  program=$(find "$work/program" -type f -name codex -perm -u+x | head -1)
  codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' "$program"
fi
said=$("$program" --version)
echo "check-codex: $said"
if [ ! -x "$wanted" ] && [[ $said != *" $wanted" ]]; then
  echo "check-codex: this is not $wanted" >&2
  exit 1
fi
NOD_CODEX=$program bun test test/codexSurface.test.ts test/codexProgram.test.ts
echo "check-codex: passed. $said may be added to docs/nod-versions.json."
