#!/bin/sh
# check-licenses.sh <graphcode.app>: fails when the app ships one of Nod's programs without the
# owner's licence text, or with another text than the one that came with it.
set -eu
notices=$1/Contents/Resources/Licenses.txt
cd "$(dirname "$0")/.."
failed=0
for text in Tools/linux/licenses/copilot.txt Tools/linux/licenses/bun.md \
  NodRuntime/node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/LICENSE.md; do
  if ! perl -0777 -e '
    my ($all, $text) = map { open my $f, "<", $_ or die "cannot read $_\n"; scalar <$f> } @ARGV;
    $text =~ s/\s+\z//;
    exit(length $text && index($all, $text) >= 0 ? 0 : 1)' "$notices" "$text"; then
    echo "$notices lacks $text: run Tools/generate-licenses.sh" >&2
    failed=1
  fi
done
exit $failed
