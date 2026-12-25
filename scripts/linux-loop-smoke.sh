#!/usr/bin/env bash
# End-to-end smoke test: a real graphcoded (with RemoteDaemons ramped on) launches a goal
# loop in a real zmx session using a stub agent, exchanges Mailroom posts, and evaluates a
# shell predicate to resolution — with zmx absent from <support>/bin so ZmxLocator must
# resolve it via the login shell's PATH.
set -euo pipefail

graphcoded_bin=""
graphcode_bin=""
zmx_bin=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --graphcoded) graphcoded_bin="${2:-}"; shift 2 ;;
    --graphcode) graphcode_bin="${2:-}"; shift 2 ;;
    --zmx) zmx_bin="${2:-}"; shift 2 ;;
    *) echo "linux-loop-smoke: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$graphcoded_bin" || -z "$graphcode_bin" || -z "$zmx_bin" ]]; then
  echo "Usage: linux-loop-smoke.sh --graphcoded <path> --graphcode <path> --zmx <path>" >&2
  exit 2
fi

for bin in "$graphcoded_bin" "$graphcode_bin" "$zmx_bin"; do
  if [[ ! -x "$bin" ]]; then
    echo "linux-loop-smoke: missing executable: $bin" >&2
    exit 1
  fi
done

if ! command -v zsh >/dev/null 2>&1; then
  echo "linux-loop-smoke: zsh is required on PATH" >&2
  exit 1
fi
if ! command -v bash >/dev/null 2>&1; then
  echo "linux-loop-smoke: bash is required on PATH (needed by zmx run)" >&2
  exit 1
fi

# Short /tmp path keeps Unix socket paths well under sun_path limits.
root="$(mktemp -d /tmp/gclsmk.XXXXXX)"
support="$root/sup"
zmx_dir="$root/zmx"
fake_home="$root/home"
project="$root/proj"
state="$root/state"
zmx_bin_dir="$root/zmx-bin"
agent_bin_dir="$root/agent-bin"
cli_bin_dir="$root/cli-bin"

mkdir -p "$support" "$zmx_dir" "$fake_home" "$project" "$state" \
  "$zmx_bin_dir" "$agent_bin_dir" "$cli_bin_dir"

ln -sf "$(cd "$(dirname "$zmx_bin")" && pwd)/$(basename "$zmx_bin")" "$zmx_bin_dir/zmx"
ln -sf "$(cd "$(dirname "$graphcode_bin")" && pwd)/$(basename "$graphcode_bin")" "$cli_bin_dir/graphcode"

# Turn on RemoteDaemons ramp in the throwaway support dir, and ensure support/bin/zmx does NOT exist.
touch "$support/remote-daemons.on"
if [[ -e "$support/bin/zmx" ]]; then
  echo "linux-loop-smoke: support/bin/zmx must not exist so login-shell PATH fallback is exercised" >&2
  exit 1
fi

# Configure the login shell's .zshrc to put zmx, stub claude, and graphcode on PATH.
cat >"$fake_home/.zshrc" <<EOF
export PATH="$zmx_bin_dir:$agent_bin_dir:$cli_bin_dir:\$PATH"
export GRAPHCODE_SUPPORT_DIR="$support"
export ZMX_DIR="$zmx_dir"
EOF

# Stub agent pretending to be `claude`: verifies ZMX_SESSION, reads harness mail, posts a
# reply to the Mailroom, waits for the harness's handshake file, then satisfies the predicate.
cat >"$agent_bin_dir/claude" <<EOF
#!/usr/bin/env bash
set -euo pipefail
state="$state"
project="$project"
printf 'pid=%s\nsession=%s\npwd=%s\n' "\$\$" "\${ZMX_SESSION:-}" "\$PWD" >"\$state/agent-started.txt"
if [[ -z "\${ZMX_SESSION:-}" || "\$ZMX_SESSION" != graphcode-* ]]; then
  echo "stub-agent: invalid ZMX_SESSION=\${ZMX_SESSION:-unset}" >&2
  exit 2
fi
graphcode mail inbox "\$project" --full >"\$state/agent-inbox.txt" 2>&1
if ! grep -Fq "ping from smoke harness" "\$state/agent-inbox.txt"; then
  echo "stub-agent: expected harness mail in inbox" >&2
  exit 3
fi
graphcode mail post "\$project" --topic smoke-reply "ack from stub agent in \$ZMX_SESSION" >"\$state/agent-post.txt" 2>&1
for _ in \$(seq 1 120); do
  if [[ -f "\$state/allow-done" ]]; then
    break
  fi
  sleep 0.25
done
if [[ ! -f "\$state/allow-done" ]]; then
  echo "stub-agent: timed out waiting for allow-done" >&2
  exit 4
fi
printf 'predicate-ok\n' >"\$project/done.flag"
sleep 30
EOF
chmod 0755 "$agent_bin_dir/claude"

daemon_pid=""
session_name=""

dump_diagnostics() {
  echo "=== linux-loop-smoke diagnostics ===" >&2
  echo "--- daemon.out ---" >&2
  cat "$support/daemon.out" >&2 || true
  echo "--- graphcoded.log ---" >&2
  cat "$support/graphcoded.log" >&2 || true
  echo "--- dials.log ---" >&2
  cat "$support/dials.log" "$fake_home/.graphcode/dials.log" >&2 2>/dev/null || true
  echo "--- zmx logs ---" >&2
  head -n 50 "$zmx_dir"/logs/* >&2 2>/dev/null || true
  echo "--- agent-started.txt ---" >&2
  cat "$state/agent-started.txt" >&2 || true
  echo "--- agent-inbox.txt ---" >&2
  cat "$state/agent-inbox.txt" >&2 || true
  echo "--- agent-post.txt ---" >&2
  cat "$state/agent-post.txt" >&2 || true
  echo "--- zmx ls ---" >&2
  ZMX_DIR="$zmx_dir" "$zmx_bin" ls >&2 || true
  echo "--- graphcode status ---" >&2
  HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" "$graphcode_bin" status "$project" >&2 || true
}

cleanup() {
  local rc=$?
  if [[ "$rc" -ne 0 ]]; then
    dump_diagnostics
  fi
  if [[ -n "$session_name" ]]; then
    ZMX_DIR="$zmx_dir" "$zmx_bin" kill "$session_name" >/dev/null 2>&1 || true
  fi
  if [[ -n "$daemon_pid" ]]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$root"
}
trap cleanup EXIT INT TERM

# Start graphcoded with a minimal PATH (no zmx, no stub claude) so ZmxLocator and
# ProviderPath must resolve both via zsh -i -l using $fake_home/.zshrc.
env -i \
  HOME="$fake_home" \
  PATH="/usr/bin:/bin" \
  GRAPHCODE_SUPPORT_DIR="$support" \
  ZMX_DIR="$zmx_dir" \
  "$graphcoded_bin" >"$support/daemon.out" 2>&1 &
daemon_pid=$!

for _ in $(seq 1 40); do
  [[ -S "$support/graphcoded.sock" ]] && break
  sleep 0.25
done
if [[ ! -S "$support/graphcoded.sock" ]]; then
  echo "linux-loop-smoke: graphcoded never created socket" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   graphcoded listening"

# 1. Post initial mail from the harness before creating the loop.
env -u ZMX_SESSION HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" \
  "$graphcode_bin" mail post "$project" --topic smoke-in "ping from smoke harness"
echo "linux-loop-smoke: ok   posted initial mail"

# 2. Create a goal loop with a shell predicate, then set a 2-second poll interval.
create_out="$(
  env -u ZMX_SESSION HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" \
    "$graphcode_bin" node create "$project" \
      --title SmokeWorker \
      --type goal \
      --goal "exchange mail and create done.flag" \
      --predicate "test -f $project/done.flag"
)"
echo "linux-loop-smoke: ok   created node: $create_out"

node_id="$(printf '%s\n' "$create_out" | grep -oE '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -n 1)"
if [[ -z "$node_id" ]]; then
  echo "linux-loop-smoke: could not parse node ID from create output: $create_out" >&2
  exit 1
fi
session_name="graphcode-$node_id"

env -u ZMX_SESSION HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" \
  "$graphcode_bin" node update "$project" "$node_id" --poll 2 >/dev/null
echo "linux-loop-smoke: ok   set poll interval to 2s"

# 3. Wait for the stub agent to start inside real zmx and post its Mailroom reply.
for _ in $(seq 1 120); do
  if [[ -f "$state/agent-post.txt" ]]; then
    break
  fi
  sleep 0.25
done
if [[ ! -f "$state/agent-post.txt" ]]; then
  echo "linux-loop-smoke: stub agent never started or failed to post mail" >&2
  exit 1
fi

started_session="$(awk -F= '$1 == "session" { print $2 }' "$state/agent-started.txt")"
if [[ "$started_session" != "$session_name" ]]; then
  echo "linux-loop-smoke: expected ZMX_SESSION=$session_name, got $started_session" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   stub agent started in real zmx ($session_name)"

# 4. Verify zmx ls sees the live session right now (not ended).
zmx_listing="$(ZMX_DIR="$zmx_dir" "$zmx_bin" ls)"
if ! printf '%s\n' "$zmx_listing" | grep -Fq "name=$session_name" || printf '%s\n' "$zmx_listing" | grep -F "name=$session_name" | grep -Fq $'\tended='; then
  echo "linux-loop-smoke: expected live session $session_name in zmx ls, got:" >&2
  echo "$zmx_listing" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   zmx ls confirms live session"

# 5. Verify bidirectional Mailroom exchange.
mail_listing="$(HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" "$graphcode_bin" mail list "$project")"
if ! printf '%s\n' "$mail_listing" | grep -Fq "ack from stub agent in $session_name"; then
  echo "linux-loop-smoke: expected stub agent reply in Mailroom, got:" >&2
  echo "$mail_listing" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   Mailroom exchange verified"

# 6. Verify loop is still running before done.flag exists, then release stub agent to satisfy predicate.
status_before="$(HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" "$graphcode_bin" status "$project")"
if ! printf '%s\n' "$status_before" | grep -F "$node_id" | grep -Fq "running"; then
  echo "linux-loop-smoke: expected node $node_id to be running before predicate passes, got:" >&2
  echo "$status_before" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   node running while predicate is false"

touch "$state/allow-done"

# 7. Wait for ShellPredicateEvaluator to evaluate `test -f $project/done.flag` and resolve the loop.
resolved=0
for _ in $(seq 1 80); do
  status_now="$(HOME="$fake_home" GRAPHCODE_SUPPORT_DIR="$support" "$graphcode_bin" status "$project")"
  if printf '%s\n' "$status_now" | grep -F "$node_id" | grep -Fq "succeeded"; then
    resolved=1
    break
  fi
  sleep 0.5
done
if [[ "$resolved" -ne 1 ]]; then
  echo "linux-loop-smoke: node $node_id never transitioned to succeeded after predicate became true" >&2
  exit 1
fi
echo "linux-loop-smoke: ok   predicate evaluated and node transitioned to succeeded"

# 8. Confirm support/bin/zmx was never created (pure PATH fallback).
if [[ -e "$support/bin/zmx" ]]; then
  echo "linux-loop-smoke: unexpected $support/bin/zmx" >&2
  exit 1
fi
echo "linux-loop-smoke: PASS (real graphcoded + real zmx + stub agent + Mailroom + predicate)"
