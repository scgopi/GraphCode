#!/bin/sh
# Fails unless every program in a packaged Nod folder that is not ours still carries its
# vendor's Developer ID signature. macOS lets a program read a Keychain item by the team that
# signed it, so with our signature Copilot's runtime cannot read the sign-ins Copilot CLI
# keeps, and the person is asked for access to them.
#
#   scripts/check-vendors.sh path/to/nod
set -eu
folder=$1
github=VEKTX9H2N7
anthropic=Q6L2SF6YDW

fail() { echo "check-vendors: $1" >&2; exit 1; }

check() {
  file="$folder/$1"
  [ -f "$file" ] || fail "$1 is missing from $folder"
  codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$2\"" "$file" 2>/dev/null \
    || fail "$1 does not carry the signature of $3 (team $2), but: $(codesign -dvv "$file" 2>&1 | grep -E '^(TeamIdentifier|Signature)=|not signed' | paste -sd' ' -)"
}

check copilot-runtime "$github" GitHub
check runtime.node "$github" GitHub
check claude "$anthropic" Anthropic

for file in "$folder"/*; do
  case ${file##*/} in
    graphcode-nod | copilot-runtime | runtime.node | claude) ;;
    *) fail "${file##*/} is not known here: add it with its vendor's team, or as our own" ;;
  esac
done
echo "check-vendors: GitHub's and Anthropic's signatures are in place"
