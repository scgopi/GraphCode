#!/usr/bin/env bash
# build.sh NAME COMMIT: builds the patched version and keeps its products in products/NAME.
set -euo pipefail
name=$1; commit=$2; probe="$RUNNER_TEMP/probe"
git checkout -qf --detach "$commit"
python3 "$probe/add.py" "$probe/count.swift.txt"
if [[ $name == beta3-noentry ]]; then
  python3 - <<'P'
p='graphcode/Sources/Features/App/Sidebar/TitleRowMenuEntry.swift'; s=open(p).read()
a='    fileprivate func install() {\n'
assert s.count(a)==1
open(p,'w').write(s.replace(a,a+'      if entry != nil { return }\n'))
P
fi
if [[ $name == beta3-freed ]]; then python3 "$probe/free.py"; fi
git diff --stat
rm -f .build/xcode/Build/Products/*.xctestrun
mise exec -- tuist install
mise exec -- make test-ci-build -o build-ghostty
mkdir -p "$RUNNER_TEMP/products"
cp -Rc .build/xcode/Build/Products "$RUNNER_TEMP/products/$name"
