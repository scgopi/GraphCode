#!/usr/bin/env bash
# End-to-end smoke test for graphcoded + zmx + stub agent + Mailroom + shell predicate +
# daemon restart survival (same session and process IDs), exercised with RemoteDaemons
# both OFF and ON.
set -euo pipefail

graphcoded_bin=""
graphcode_bin=""
zmx_bin=""
mode="all"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --graphcoded) graphcoded_bin="${2:-}"; shift 2 ;;
    --graphcode) graphcode_bin="${2:-}"; shift 2 ;;
    --zmx) zmx_bin="${2:-}"; shift 2 ;;
    --mode) mode="${2:-}"; shift 2 ;;
    *) echo "linux-loop-smoke: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$graphcoded_bin" || -z "$graphcode_bin" || -z "$zmx_bin" ]]; then
  echo "Usage: linux-loop-smoke.sh --graphcoded <path> --graphcode <path> --zmx <path> [--mode all|flag-off|flag-on]" >&2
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

abs_path() {
  printf '%s/%s' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")"
}

graphcoded_abs="$(abs_path "$graphcoded_bin")"
graphcode_abs="$(abs_path "$graphcode_bin")"
zmx_abs="$(abs_path "$zmx_bin")"

active_root=""
active_daemon_pid=""
active_zmx_dir=""
active_session_name=""

dump_diagnostics() {
  local root="$1"
  echo "=== linux-loop-smoke diagnostics ($root) ===" >&2
  echo "--- daemon.out ---" >&2
  cat "$root/sup/daemon.out" >&2 2>/dev/null || true
  echo "--- graphcoded.log ---" >&2
  cat "$root/sup/graphcoded.log" >&2 2>/dev/null || true
  echo "--- dials.log ---" >&2
  cat "$root/sup/dials.log" "$root/home/.graphcode/dials.log" >&2 2>/dev/null || true
  echo "--- zmx logs ---" >&2
  head -n 50 "$root/zmx"/logs/* >&2 2>/dev/null || true
  echo "--- agent-started.txt ---" >&2
  cat "$root/state/agent-started.txt" >&2 2>/dev/null || true
  echo "--- agent-inbox.txt ---" >&2
  cat "$root/state/agent-inbox.txt" >&2 2>/dev/null || true
  echo "--- agent-post.txt ---" >&2
  cat "$root/state/agent-post.txt" >&2 2>/dev/null || true
  echo "--- zmx ls ---" >&2
  ZMX_DIR="$root/zmx" "$zmx_abs" ls >&2 2>/dev/null || true
  echo "--- graphcode status ---" >&2
  env -u ZMX_SESSION HOME="$root/home" GRAPHCODE_SUPPORT_DIR="$root/sup" \
    "$graphcode_abs" status "$root/proj" >&2 2>/dev/null || true
}

cleanup_active() {
  if [[ -n "$active_session_name" && -n "$active_zmx_dir" ]]; then
    ZMX_DIR="$active_zmx_dir" "$zmx_abs" kill "$active_session_name" >/dev/null 2>&1 || true
  fi
  if [[ -n "$active_daemon_pid" ]]; then
    kill "$active_daemon_pid" 2>/dev/null || true
    wait "$active_daemon_pid" 2>/dev/null || true
  fi
  if [[ -n "$active_root" && -d "$active_root" ]]; then
    rm -rf "$active_root"
  fi
  active_root=""
  active_daemon_pid=""
  active_zmx_dir=""
  active_session_name=""
}

on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 && -n "$active_root" ]]; then
    dump_diagnostics "$active_root"
  fi
  cleanup_active
}
trap on_exit EXIT INT TERM

start_daemon() {
  local root="$1"
  env -i \
    HOME="$root/home" \
    PATH="/usr/bin:/bin" \
    GRAPHCODE_SUPPORT_DIR="$root/sup" \
    ZMX_DIR="$root/zmx" \
    "$graphcoded_abs" >>"$root/sup/daemon.out" 2>&1 &
  active_daemon_pid=$!

  for _ in $(seq 1 40); do
    [[ -S "$root/sup/graphcoded.sock" ]] && return 0
    sleep 0.25
  done
  echo "linux-loop-smoke: graphcoded never created socket at $root/sup/graphcoded.sock" >&2
  return 1
}

stop_daemon() {
  local pid="$active_daemon_pid"
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  active_daemon_pid=""
}

setup_sandbox() {
  local root="$1"
  local flag_on="$2"
  local install_support_zmx="$3"

  mkdir -p "$root/sup" "$root/zmx" "$root/home" "$root/proj" "$root/state" \
    "$root/zmx-bin" "$root/agent-bin" "$root/cli-bin"

  ln -sf "$zmx_abs" "$root/zmx-bin/zmx"
  ln -sf "$graphcode_abs" "$root/cli-bin/graphcode"

  if [[ "$install_support_zmx" == "yes" ]]; then
    mkdir -p "$root/sup/bin"
    ln -sf "$zmx_abs" "$root/sup/bin/zmx"
  fi
  if [[ "$flag_on" == "yes" ]]; then
    touch "$root/sup/remote-daemons.on"
  fi

  cat >"$root/home/.zshrc" <<EOF
export PATH="$root/zmx-bin:$root/agent-bin:$root/cli-bin:\$PATH"
export GRAPHCODE_SUPPORT_DIR="$root/sup"
export ZMX_DIR="$root/zmx"
EOF

  cat >"$root/agent-bin/claude" <<EOF
#!/usr/bin/env bash
set -euo pipefail
state="$root/state"
project="$root/proj"
printf 'pid=%s\nsession=%s\npwd=%s\n' "\$\$" "\${ZMX_SESSION:-}" "\$PWD" >"\$state/agent-started.txt"
grep '^Sig' /proc/self/status >"\$state/agent-signals.txt"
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
for _ in \$(seq 1 160); do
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
  chmod 0755 "$root/agent-bin/claude"
}

# HUP, INT, PIPE, TERM and CHLD must be neither blocked nor ignored in what the daemon starts.
check_open_signals() {
  local label="$1" who="$2" file="$3" name value
  for name in SigBlk SigIgn; do
    value="$(awk -v name="$name:" '$1 == name { print $2 }' "$file")"
    if [[ -z "$value" || $((16#$value & 0x15003)) -ne 0 ]]; then
      echo "linux-loop-smoke: [$label] $who was started with $name=${value:-unknown}" >&2
      exit 1
    fi
  done
  echo "linux-loop-smoke: ok   [$label] $who gets HUP, INT, PIPE, TERM and CHLD"
}

zmx_session_pid() {
  local zmx_dir="$1"
  local session_name="$2"
  ZMX_DIR="$zmx_dir" "$zmx_abs" ls 2>/dev/null \
    | awk -v target="name=$session_name" '
      {
        matched = 0
        pid = ""
        for (i = 1; i <= NF; i++) {
          if ($i == target) matched = 1
          if (substr($i, 1, 4) == "pid=") pid = substr($i, 5)
          if (substr($i, 1, 6) == "ended=") matched = 0
        }
        if (matched && pid != "") { print pid; exit }
      }'
}

run_flag_off_no_support_zmx_control() {
  echo "=== [flag=off control] PATH fallback stays disabled when support/bin/zmx is absent ==="
  active_root="$(mktemp -d /tmp/gcsmk0.XXXXXX)"
  active_zmx_dir="$active_root/zmx"
  setup_sandbox "$active_root" "no" "no"

  start_daemon "$active_root"
  create_out="$(
    env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
      "$graphcode_abs" node create "$active_root/proj" \
        --title FlagOffNoZmx \
        --type goal \
        --goal "must not use PATH zmx with flag off"
  )"
  node_id="$(printf '%s\n' "$create_out" | grep -oE '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -n 1)"
  active_session_name="graphcode-$node_id"

  sleep 2
  if [[ -f "$active_root/state/agent-started.txt" ]]; then
    echo "linux-loop-smoke: [flag=off control] stub agent unexpectedly launched via PATH zmx" >&2
    exit 1
  fi
  if [[ -n "$(zmx_session_pid "$active_root/zmx" "$active_session_name")" ]]; then
    echo "linux-loop-smoke: [flag=off control] zmx session unexpectedly created via PATH zmx" >&2
    exit 1
  fi
  echo "linux-loop-smoke: ok   [flag=off control] PATH zmx ignored when remote-daemons.on is absent"
  cleanup_active
}

run_full_lifecycle_case() {
  local label="$1"
  local flag_on="$2"
  local install_support_zmx="$3"

  echo "=== [$label] launch + mail + daemon restart PID survival + predicate ==="
  active_root="$(mktemp -d /tmp/gcsmk1.XXXXXX)"
  active_zmx_dir="$active_root/zmx"
  setup_sandbox "$active_root" "$flag_on" "$install_support_zmx"

  start_daemon "$active_root"
  local daemon_pid_1="$active_daemon_pid"
  echo "linux-loop-smoke: ok   [$label] graphcoded listening (pid=$daemon_pid_1)"

  env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
    "$graphcode_abs" mail post "$active_root/proj" --topic smoke-in "ping from smoke harness" >/dev/null
  echo "linux-loop-smoke: ok   [$label] posted initial mail"

  local create_out
  create_out="$(
    env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
      "$graphcode_abs" node create "$active_root/proj" \
        --title SmokeWorker \
        --type goal \
        --goal "exchange mail and create done.flag" \
        --predicate "grep '^Sig' /proc/self/status >$active_root/state/predicate-signals.txt; test -f $active_root/proj/done.flag"
  )"
  local node_id
  node_id="$(printf '%s\n' "$create_out" | grep -oE '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -n 1)"
  if [[ -z "$node_id" ]]; then
    echo "linux-loop-smoke: [$label] could not parse node ID from: $create_out" >&2
    exit 1
  fi
  active_session_name="graphcode-$node_id"

  env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
    "$graphcode_abs" node update "$active_root/proj" "$node_id" --poll 2 >/dev/null
  echo "linux-loop-smoke: ok   [$label] created node $node_id (poll=2s)"

  for _ in $(seq 1 120); do
    [[ -f "$active_root/state/agent-post.txt" ]] && break
    sleep 0.25
  done
  if [[ ! -f "$active_root/state/agent-post.txt" ]]; then
    echo "linux-loop-smoke: [$label] stub agent never started or failed to post mail" >&2
    exit 1
  fi

  check_open_signals "$label" "the agent" "$active_root/state/agent-signals.txt"

  local started_session agent_pid_before zmx_pid_before
  started_session="$(awk -F= '$1 == "session" { print $2 }' "$active_root/state/agent-started.txt")"
  agent_pid_before="$(awk -F= '$1 == "pid" { print $2 }' "$active_root/state/agent-started.txt")"
  if [[ "$started_session" != "$active_session_name" || -z "$agent_pid_before" ]]; then
    echo "linux-loop-smoke: [$label] invalid agent-started.txt (session=$started_session pid=$agent_pid_before)" >&2
    exit 1
  fi
  zmx_pid_before="$(zmx_session_pid "$active_root/zmx" "$active_session_name")"
  if [[ -z "$zmx_pid_before" ]]; then
    echo "linux-loop-smoke: [$label] expected live session $active_session_name in zmx ls" >&2
    exit 1
  fi
  kill -0 "$agent_pid_before"
  kill -0 "$zmx_pid_before"
  echo "linux-loop-smoke: ok   [$label] live session $active_session_name (zmx_pid=$zmx_pid_before agent_pid=$agent_pid_before)"

  local mail_listing
  mail_listing="$(
    env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
      "$graphcode_abs" mail list "$active_root/proj"
  )"
  if ! printf '%s\n' "$mail_listing" | grep -Fq "ack from stub agent in $active_session_name"; then
    echo "linux-loop-smoke: [$label] expected stub agent reply in Mailroom" >&2
    exit 1
  fi
  echo "linux-loop-smoke: ok   [$label] Mailroom exchange verified"

  local status_before
  status_before="$(
    env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
      "$graphcode_abs" status "$active_root/proj"
  )"
  if ! printf '%s\n' "$status_before" | grep -F "$node_id" | grep -Fq "running"; then
    echo "linux-loop-smoke: [$label] expected node running before predicate passes" >&2
    exit 1
  fi

  # Restart graphcoded and verify the session + stub agent survive with the exact same PIDs.
  stop_daemon
  start_daemon "$active_root"
  local daemon_pid_2="$active_daemon_pid"
  if [[ "$daemon_pid_2" == "$daemon_pid_1" ]]; then
    echo "linux-loop-smoke: [$label] expected new daemon PID after restart" >&2
    exit 1
  fi

  local status_after_restart
  status_after_restart="$(
    env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
      "$graphcode_abs" status "$active_root/proj"
  )"
  if ! printf '%s\n' "$status_after_restart" | grep -F "$node_id" | grep -Fq "running"; then
    echo "linux-loop-smoke: [$label] node not running after daemon restart" >&2
    exit 1
  fi

  # Give the restarted daemon's load-time ensure a beat to settle, then confirm no duplicate launch.
  sleep 2
  local zmx_pid_after agent_pid_after
  zmx_pid_after="$(zmx_session_pid "$active_root/zmx" "$active_session_name")"
  agent_pid_after="$(awk -F= '$1 == "pid" { print $2 }' "$active_root/state/agent-started.txt")"
  if [[ "$zmx_pid_after" != "$zmx_pid_before" ]]; then
    echo "linux-loop-smoke: [$label] zmx session PID changed across daemon restart ($zmx_pid_before -> ${zmx_pid_after:-gone})" >&2
    exit 1
  fi
  if [[ "$agent_pid_after" != "$agent_pid_before" ]]; then
    echo "linux-loop-smoke: [$label] stub agent PID changed across daemon restart ($agent_pid_before -> ${agent_pid_after:-gone})" >&2
    exit 1
  fi
  kill -0 "$zmx_pid_after"
  kill -0 "$agent_pid_after"
  echo "linux-loop-smoke: ok   [$label] session survived daemon restart ($daemon_pid_1 -> $daemon_pid_2) with same PIDs (zmx_pid=$zmx_pid_after agent_pid=$agent_pid_after)"

  # Release the surviving stub agent to satisfy the predicate, and confirm the restarted daemon resolves the loop.
  touch "$active_root/state/allow-done"
  local resolved=0
  for _ in $(seq 1 80); do
    local status_now
    status_now="$(
      env -u ZMX_SESSION HOME="$active_root/home" GRAPHCODE_SUPPORT_DIR="$active_root/sup" \
        "$graphcode_abs" status "$active_root/proj"
    )"
    if printf '%s\n' "$status_now" | grep -F "$node_id" | grep -Fq "succeeded"; then
      resolved=1
      break
    fi
    sleep 0.5
  done
  if [[ "$resolved" -ne 1 ]]; then
    echo "linux-loop-smoke: [$label] node $node_id never transitioned to succeeded after predicate became true" >&2
    exit 1
  fi
  echo "linux-loop-smoke: ok   [$label] restarted daemon evaluated predicate -> succeeded"
  check_open_signals "$label" "the predicate" "$active_root/state/predicate-signals.txt"

  if [[ "$install_support_zmx" == "no" && -e "$active_root/sup/bin/zmx" ]]; then
    echo "linux-loop-smoke: [$label] unexpected $active_root/sup/bin/zmx" >&2
    exit 1
  fi

  cleanup_active
}

echo "linux-loop-smoke: using zsh at $(command -v zsh)"
case "$mode" in
  all)
    run_flag_off_no_support_zmx_control
    run_full_lifecycle_case "flag=off legacy support/bin/zmx" "no" "yes"
    run_full_lifecycle_case "flag=on login-shell PATH zmx" "yes" "no"
    ;;
  flag-off)
    run_flag_off_no_support_zmx_control
    run_full_lifecycle_case "flag=off legacy support/bin/zmx" "no" "yes"
    ;;
  flag-on)
    run_full_lifecycle_case "flag=on login-shell PATH zmx" "yes" "no"
    ;;
  *)
    echo "linux-loop-smoke: unknown --mode '$mode' (expected all, flag-off, or flag-on)" >&2
    exit 2
    ;;
esac

echo "linux-loop-smoke: PASS ($mode)"
