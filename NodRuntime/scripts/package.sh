#!/bin/sh
# Builds graphcode-nod for the app bundle: one self-contained executable plus both engines'
# agent runtimes — the Claude Code the Agent SDK bundles and the Copilot runtime — in a
# folder the app copies to Contents/Helpers/nod/. Nothing is installed on the Mac.
#
#   scripts/package.sh [out-dir] [bun-target]     e.g. scripts/package.sh dist bun-darwin-arm64
#
# SIGN_IDENTITY set: signs graphcode-nod with the hardened runtime and
# packaging/entitlements.plist — a compiled Bun binary needs JIT entitlements under the
# hardened runtime. The engines' runtimes keep their vendors' signatures (check-vendors.sh).
set -eu
cd "$(dirname "$0")/.."
out=${1:-dist}
target=${2:-bun-darwin-$(uname -m | sed 's/x86_64/x64/')}
platform=$(echo "$target" | sed 's/^bun-//')

bun install --frozen-lockfile
mkdir -p "$out"
# package.json's build keeps Bun from reading .env and bunfig.toml in the folder Nod starts in: the project.
bun run build --minify --target="$target" --outfile "$out/graphcode-nod"

runtime="node_modules/@microsoft/copilot-sdk-$platform/prebuilds/$platform"
cp "$runtime/copilot-runtime" "$runtime/runtime.node" "$out/"
# The runtime starts its own ripgrep for grep and glob, from this place beside itself. The package
# can hold other processors' too.
rg="ripgrep/bin/$platform"
mkdir -p "$out/$rg"
cp "node_modules/@microsoft/copilot-sdk-$platform/$rg/rg" "$out/$rg/"
cp "node_modules/@anthropic-ai/claude-agent-sdk-$platform/claude" "$out/"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --entitlements packaging/entitlements.plist \
    --sign "$SIGN_IDENTITY" "$out/graphcode-nod"
fi
case $platform in
  darwin-*) sh scripts/check-vendors.sh "$out" ;;
esac
if [ "$platform" = "$(uname -s | tr A-Z a-z)-$(uname -m | sed 's/x86_64/x64/')" ]; then
  sh scripts/check-program.sh "$out/graphcode-nod"
  BUN_BE_BUN=1 "$out/graphcode-nod" scripts/check-search.ts "$out/graphcode-nod"
fi
ls -l "$out"
