#!/bin/sh
# Fails when a built graphcode-nod takes settings from the folder it starts in, which is the
# project's: Bun does so unless it is told not to when it builds.
#
#   scripts/check-program.sh path/to/graphcode-nod
set -eu
program=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
mkdir "$folder/support" "$folder/project"

# The sign-in of the person's own Codex is for tests. The first search shows that searching works.
grep -aq "nod-plan.sock" "$program" || { echo "check-program: cannot look into $program" >&2; exit 1; }
if grep -aq "where Nod does not look" "$program"; then
  echo "check-program: $program can use the sign-in of the person's own Codex" >&2
  exit 1
fi
cd "$folder/project"

# The app compares this with what a running chat says of itself.
"$program" --program | grep -Eqx '[0-9a-f]{16}' || { echo "check-program: $program does not say which Nod it is" >&2; exit 1; }

# Without a node this ends before anything starts, and says which part was missing.
start() {
  env -u NOD_NODE_ID GRAPHCODE_SUPPORT_DIR="$folder/support" "$program" --cwd . --loop-type none 2>&1 || true
}
plain=$(start)
case $plain in
  *"--node (or NOD_NODE_ID)"*) ;;
  *) echo "check-program: $program did not start as expected: $plain" >&2; exit 1 ;;
esac
for name in .env .env.local .env.production; do
  echo 'NOD_NODE_ID=from-the-folder' >"$name"
  [ "$(NODE_ENV=production start)" = "$plain" ] || { echo "check-program: $program reads $name" >&2; exit 1; }
  rm "$name"
done
echo 'preload = ["./absent.js"]' >bunfig.toml
[ "$(start)" = "$plain" ] || { echo "check-program: $program reads bunfig.toml" >&2; exit 1; }
