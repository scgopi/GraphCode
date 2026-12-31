import Foundation

/// The part of host setup that runs on the host, under `/bin/sh`.
///
/// One script with verbs, sent whole with every call: nothing has to be on the host before
/// the first one, and an old copy is never run. It answers in `gc:key=value` lines
/// (`HostSetupAnswer`); whatever else is on stdout came from the host's own startup files.
///
/// A step that was cut off is finished or undone by running the verb again. `receive`
/// changes nothing outside `versions/`. `start` keeps the last version that was healthy and
/// goes back to it, or to the state before the first start.
enum HostSetupScript {
  static func command(_ arguments: [String]) -> String {
    "exec /bin/sh -c " + RemoteProjectLocation.shellQuoted(source) + " graphcode-host-setup "
      + arguments.map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
  }

  static let source = #"""
    # usage: check | receive ID BYTES SHA256 [update] | start ID [update [HEALTHY]] | restart | status | remove
    #        receive-nod ID BYTES SHA256 update
    #        owner PATH | own PATH mac|host NUMBER ATTEMPT | outbox | outbox-taken SHA256
    set -u
    umask 077
    LC_ALL=C; export LC_ALL
    unset GRAPHCODE_SUPPORT_DIR ZMX_SESSION CDPATH
    [ -n "${HOME:-}" ] && [ -d "$HOME" ] || { echo gc:error=no-home; exit 1; }
    # On macOS the daemon ignores HOME and would open the person's own workspace.
    [ "${1:-}" = check ] || [ -e /proc/self/exe ] || { echo gc:error=not-linux; exit 1; }
    G=$HOME/.graphcode; S=$G/host-setup; V=$G/versions
    unit=graphcoded.service; units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
    made_by='# Installed by GraphCode'

    say() { printf 'gc:%s=%s\n' "$1" "$(printf %s "$2" | tr '\r\n\t' '   ' | cut -c1-500)" 2>/dev/null; }
    fail() { say error "$1"; [ -z "${2:-}" ] || say detail "$2"; exit 1; }
    have() { command -v "$1" >/dev/null 2>&1; }
    now() { date +%s; }

    get() { sed -n "s/^$1=//p" "$S/state" 2>/dev/null | tail -n 1; }
    put() {
      mkdir -p "$S" || fail not-writable "$S"
      { grep -v "^$1=" "$S/state" 2>/dev/null; printf '%s=%s\n' "$1" "$2"; } >"$S/state.new" \
        && { sync "$S/state.new" 2>/dev/null || sync; } && mv -f "$S/state.new" "$S/state" \
        || fail not-writable "$S/state"
    }
    valid_id() {
      case $1 in ''|.*|*[!A-Za-z0-9.-]*) return 1;; esac
      [ ${#1} -le 80 ]
    }
    # Replaces a link in one step. A plain `mv` would put the new link inside the directory
    # the old one leads to.
    point() {
      ln -s "$2" "$1.new.$$" || return 1
      mv -fT "$1.new.$$" "$1" 2>/dev/null || mv -fh "$1.new.$$" "$1" 2>/dev/null
    }
    discard() { chmod -R u+w "${1:?}" 2>/dev/null; rm -rf "${1:?}"; }
    locked() {
      mkdir -p "$S" 2>/dev/null && : 2>/dev/null >>"$S/lock" || fail not-writable "$S"
      exec 9>>"$S/lock"
      flock -w 10 9 || fail busy
      # From here a dropped connection must not stop a step half way.
      trap '' HUP PIPE
    }

    # What the login shell sees that loops are launched through. zmx finds its sessions by
    # these, so the daemon has to run with the same ones.
    login() {
      timeout -k 2 20 zsh +m -l -i -c '
        for k in PATH ZMX_DIR XDG_RUNTIME_DIR TMPDIR; do
          (( ${(P)+k} )) && print -r -- "__GC__$k=${(P)k}"
        done
        print -r -- "__GC__zmx=$(whence -p -- zmx 2>/dev/null)"' </dev/null 2>/dev/null 9>&- \
        | sed -n 's/^.*__GC__//p'
    }
    seen() { printf '%s\n' "$login_seen" | sed -n "s/^$1=//p" | tail -n 1; }
    was_set() { printf '%s\n' "$login_seen" | grep -q "^$1="; }
    as_login() {
      (
        for k in ZMX_DIR XDG_RUNTIME_DIR TMPDIR; do
          if was_set $k; then export "$k=$(seen $k)"; else unset $k; fi
        done
        "$@" 9>&-
      )
    }
    zmx_works() { as_login timeout -k 2 20 "$1" ls >/dev/null 2>&1; }
    sessions() { # "name pid" for each session of the zmx at $1
      [ -n "$1" ] || return 0
      as_login timeout -k 2 20 "$1" ls 2>/dev/null | tr '\t' '\n' | awk '
        { sub(/^[^a-z]*/, "") }
        /^name=/ { name = substr($0, 6) }
        /^pid=/ { if (name != "") print name, substr($0, 5); name = "" }' | sort
    }
    our_zmx() { if [ -x "$G/bin/zmx" ]; then printf %s "$G/bin/zmx"; else seen zmx; fi; }

    exe_of() { readlink "/proc/$1/exe" 2>/dev/null || ps -o comm= -p "$1" 2>/dev/null; }
    is_ours() {
      # Without the folder nothing is ours. An empty prefix would match every graphcoded.
      vp=$(cd "$V" 2>/dev/null && pwd -P) && [ -n "$vp" ] || return 1
      case $(exe_of "$1") in "$vp"/*/graphcoded*) return 0;; esac
      return 1
    }
    daemon_pid() {
      dp=$(head -n 1 "$G/graphcoded.lock" 2>/dev/null)
      case $dp in ''|*[!0-9]*) return 1;; esac
      kill -0 "$dp" 2>/dev/null && is_ours "$dp" && printf %s "$dp"
    }
    foreign_daemon() {
      [ -d /proc/self ] || return 1
      for d in /proc/[0-9]*; do
        [ -O "$d" ] || continue
        case $(readlink "$d/exe" 2>/dev/null) in */graphcoded|*'/graphcoded (deleted)') ;; *) continue;; esac
        is_ours "${d#/proc/}" || { printf %s "${d#/proc/}"; return 0; }
      done
      return 1
    }

    has_systemd() {
      have systemctl || return 1
      [ -n "${XDG_RUNTIME_DIR:-}" ] || { XDG_RUNTIME_DIR=/run/user/$(id -u); export XDG_RUNTIME_DIR; }
      timeout 10 systemctl --user show-environment >/dev/null 2>&1
    }
    lingers() { [ "$(timeout 10 loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ]; }
    unit_is_ours() { grep -qF "$made_by" "$units/$unit" 2>/dev/null; }

    check() {
      say system "$(uname -s)"
      say machine "$(uname -m)"
      say glibc "$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc //p')"
      missing=
      for t in zsh flock sha256sum tar gzip timeout setsid awk readlink; do have $t || missing="$missing $t"; done
      say missing "${missing# }"
      case $missing in *zsh*|*timeout*) ;; *)
        login_seen=$(login); z=$(seen zmx); say zmx "$z"
        if [ -n "$z" ] && zmx_works "$z"; then say zmx_works yes; else say zmx_works no; fi
        say sessions "$(sessions "$(our_zmx)" | wc -l | tr -d ' ')";;
      esac
      say free_kb "$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 { print $4 }')"
      if [ -w "$HOME" ] && { [ ! -e "$G" ] || [ -w "$G" ]; }; then say writable yes; else say writable no; fi
      if has_systemd; then say systemd yes; else say systemd no; fi
      if lingers; then say linger yes; else say linger no; fi
      if fd=$(foreign_daemon); then say foreign_daemon "$fd"; fi
      if [ -e "$units/$unit" ] && ! unit_is_ours; then say foreign_unit yes; fi
      status
    }
    status() {
      for k in phase installed healthy previous service; do say $k "$(get $k)"; done
      if [ -e "$G/host-daemon.on" ]; then say marked yes; else say marked no; fi
      if dp=$(daemon_pid); then say daemon_pid "$dp"; fi
      nv=$V/$(get healthy)
      if [ -n "$(get healthy)" ] && [ -f "$nv/nod/SHA256SUMS" ]; then say nod "$(cat "$nv/nod/.archive" 2>/dev/null)"; fi
    }

    # With the word `update` a step never sets up a host. Asked before anything is written,
    # and again under the lock, which a removal may have held.
    may_go_on() {
      case $1 in '') return 0;; update) ;; *) fail bad-request;; esac
      set -- "$(get healthy)"
      valid_id "$1" && [ -d "$V/$1" ] && [ -e "$G/host-daemon.on" ] || fail nothing-to-update
    }

    verified() { [ -f "$1/SHA256SUMS" ] && (cd "$1" && sha256sum -c SHA256SUMS >/dev/null 2>&1); }

    receive() {
      id=$1; bytes=$2; sum=$3
      valid_id "$id" || fail bad-request id
      case $bytes in ''|*[!0-9]*) fail bad-request bytes;; esac
      may_go_on "$4"
      locked
      may_go_on "$4"
      mkdir -p "$V" || fail not-writable "$V"
      # Left by a run that was cut off: the lock says none is running now.
      for old in "$V"/.incoming.*; do [ ! -d "$old" ] || discard "$old"; done
      if [ -d "$V/$id" ]; then
        if verified "$V/$id"; then cat >/dev/null; put installed "$id"; say received already; return 0; fi
        [ "$(get healthy)" != "$id" ] || fail damaged-install "$id"
        discard "$V/$id"
      fi
      t=$V/.incoming.$$
      mkdir "$t" "$t/files" || fail not-writable "$V"
      give_up() { discard "$t"; fail "$@"; }
      head -c "$bytes" >"$t/archive" || give_up disk-full
      got=$(wc -c <"$t/archive" | tr -d ' ')
      [ "$got" = "$bytes" ] || give_up transfer-cut "$got of $bytes bytes"
      [ "$(sha256sum <"$t/archive" | cut -d' ' -f1)" = "$sum" ] || give_up transfer-damaged
      tar -xzf "$t/archive" -C "$t/files" --strip-components=1 --no-same-owner 2>/dev/null || give_up bad-archive
      for f in graphcoded graphcode zmx; do
        [ -f "$t/files/$f" ] && [ ! -L "$t/files/$f" ] || give_up bad-archive "$f"
        grep -q "^[0-9a-f]\{64\}  $f\$" "$t/files/SHA256SUMS" 2>/dev/null || give_up bad-archive SHA256SUMS
      done
      verified "$t/files" || give_up bad-archive SHA256SUMS
      chmod 555 "$t/files/graphcoded" "$t/files/graphcode" "$t/files/zmx"
      runs_privately "$t/files" || give_up does-not-run "$private_error"
      sync
      mv "$t/files" "$V/$id" || give_up not-writable "$V"
      discard "$t"
      put installed "$id"
      say received new
    }

    # Puts GraphCode Nod beside an installed version, so it is kept, gone back to and removed
    # with it. Never touches the daemon.
    receive_nod() {
      id=$1; bytes=$2; sum=$3
      valid_id "$id" || fail bad-request id
      case $bytes in ''|*[!0-9]*|??????????*) fail bad-request bytes;; esac
      case $sum in *[!0-9a-f]*) fail bad-request sum;; esac
      [ "$4" = update ] || fail bad-request
      may_go_on "$4"
      locked
      may_go_on "$4"
      [ -d "$V/$id" ] && [ -f "$V/$id/SHA256SUMS" ] || fail not-installed "$id"
      for old in "$V"/.incoming-nod.*; do [ ! -d "$old" ] || discard "$old"; done
      to=$V/$id/nod
      if [ "$(cat "$to/.archive" 2>/dev/null)" = "$sum" ] && verified "$to"; then
        cat >/dev/null; say received already; return 0
      fi
      free=$(df -Pk "$V" 2>/dev/null | awk 'NR==2 { print $4 }')
      [ "${free:-0}" -gt $((bytes / 1024 * 5)) ] || fail nod-disk-full "$((${free:-0} / 1024)) MB are free"
      t=$V/.incoming-nod.$$
      mkdir "$t" "$t/files" || fail not-writable "$V"
      give_up() { discard "$t"; fail "$@"; }
      head -c "$bytes" >"$t/archive" || give_up nod-disk-full
      got=$(wc -c <"$t/archive" | tr -d ' ')
      [ "$got" = "$bytes" ] || give_up transfer-cut "$got of $bytes bytes"
      [ "$(sha_of "$t/archive")" = "$sum" ] || give_up transfer-damaged
      # Exactly these plain files, looked at before anything is unpacked.
      listed=$(tar -tvzf "$t/archive" 2>/dev/null | awk '{ print substr($1, 1, 1), $NF }' \
        | sed 's,^\(.\) [^/]*/,\1 ,' | sort | tr '\n' ',')
      case $(uname -m) in x86_64|amd64) rg=ripgrep/bin/linux-x64;; *) rg=ripgrep/bin/linux-arm64;; esac
      [ "$listed" = "- LICENSE-bun.md,- LICENSE-copilot.txt,- SHA256SUMS,- copilot-runtime,- graphcode-nod,- $rg/rg,- runtime.node,d ,d ripgrep/,d ripgrep/bin/,d $rg/," ] || give_up bad-archive "$listed"
      tar -xzf "$t/archive" -C "$t/files" --strip-components=1 --no-same-owner 2>/dev/null || give_up bad-archive
      rm -f "$t/archive"
      for f in graphcode-nod copilot-runtime runtime.node "$rg/rg" LICENSE-copilot.txt LICENSE-bun.md; do
        grep -q "^[0-9a-f]\{64\}  $f\$" "$t/files/SHA256SUMS" || give_up bad-archive SHA256SUMS
      done
      verified "$t/files" || give_up bad-archive SHA256SUMS
      chmod 555 "$t/files/graphcode-nod" "$t/files/copilot-runtime" "$t/files/runtime.node" "$t/files/$rg/rg"
      out=$(timeout -k 2 30 "$t/files/graphcode-nod" --help 2>&1 </dev/null 9>&-) \
        || give_up nod-does-not-run "$(printf '%s\n' "$out" | tail -n 1)"
      printf '%s\n' "$sum" >"$t/files/.archive" || give_up nod-disk-full
      sync
      if [ -e "$to" ]; then mv "$to" "$t/old" || give_up not-writable "$to"; fi
      mv "$t/files" "$to" || give_up not-writable "$to"
      discard "$t"
      say received new
    }
    # A running Nod starts more of its programs later, from the folder it came from.
    nod_runs_from() {
      for d in /proc/[0-9]*; do
        case $(readlink "$d/exe" 2>/dev/null) in "$1"/nod/*) return 0;; esac
      done
      return 1
    }

    # Runs the new daemon beside everything, in a directory of its own: the real socket path
    # may be carrying other projects' traffic to a Mac.
    runs_privately() {
      d=$(mktemp -d /tmp/gcd.XXXXXX) || { private_error=mktemp; return 1; }
      : >"$d/remote-daemons.on"; mkdir "$d/z"
      env GRAPHCODE_SUPPORT_DIR="$d" ZMX_DIR="$d/z" "$1/graphcoded" >"$d/out" 2>&1 </dev/null 9>&- &
      child=$!; result=1; end=$(($(now) + 30))
      while [ "$(now)" -lt $end ]; do
        if env GRAPHCODE_SUPPORT_DIR="$d" timeout 10 "$1/graphcode" projects >/dev/null 2>&1; then result=0; break; fi
        kill -0 $child 2>/dev/null || break
        sleep 1
      done
      private_error=$(tail -n 1 "$d/out")
      kill $child 2>/dev/null; n=0
      while kill -0 $child 2>/dev/null && [ $n -lt 10 ]; do sleep 1; n=$((n + 1)); done
      kill -9 $child 2>/dev/null; wait $child 2>/dev/null
      if [ $result = 0 ] && ! env ZMX_DIR="$d/z" timeout 10 "$1/zmx" ls >/dev/null 2>&1; then
        private_error='zmx does not run'; result=1
      fi
      discard "$d"
      return $result
    }

    quote() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
    write_run() {
      for k in PATH ZMX_DIR XDG_RUNTIME_DIR TMPDIR; do
        if was_set $k; then printf '%s=%s; export %s\n' $k "$(quote "$(seen $k)")" $k; else echo "unset $k"; fi
      done >"$S/env.new" && mv -f "$S/env.new" "$S/env" || fail not-writable "$S"
      cat >"$S/run.new" <<'RUN' && mv -f "$S/run.new" "$S/run" || fail not-writable "$S"
    # Installed by GraphCode. Starts this account's graphcoded.
    G=$HOME/.graphcode; S=$G/host-setup
    unset GRAPHCODE_SUPPORT_DIR ZMX_SESSION
    . "$S/env"
    daemon() { printf '%s\n' "$G/$(readlink "$G/current")/graphcoded"; }
    # Each start empties the log. What the one before said stays readable meanwhile.
    keep_reason() { [ ! -s "$S/start.log" ] || mv -f "$S/start.log" "$S/start.last"; }
    [ "${1:-}" = --keep ] || { keep_reason; exec "$(daemon)" 2>"$S/start.log"; }
    # Without systemd nothing else brings it back after a crash. Asked to stop, it exits 0.
    exec 8>>"$S/keeper"
    flock -w 5 8 || exit 0
    # A removal takes this file away, and the stop file with it.
    until [ ! -e "$S/run" ] || [ -e "$S/stop" ] || { keep_reason; "$(daemon)" 2>"$S/start.log" 8>&-; }; do sleep 2; done
    RUN
    }
    write_unit() {
      mkdir -p "$units" && cat >"$units/$unit.new" <<UNIT && mv -f "$units/$unit.new" "$units/$unit" || return 1
    $made_by
    [Unit]
    Description=GraphCode daemon
    StartLimitIntervalSec=0

    [Service]
    ExecStart=/bin/sh %h/.graphcode/host-setup/run
    # The loops' sessions are started by the daemon and must outlive it.
    KillMode=process
    TimeoutStopSec=15
    IgnoreSIGPIPE=no
    OOMPolicy=continue
    TasksMax=infinity
    Restart=on-failure
    RestartSec=2

    [Install]
    WantedBy=default.target
    UNIT
      timeout 20 systemctl --user daemon-reload
    }
    drop_unit() {
      unit_is_ours || return 0
      timeout 20 systemctl --user disable $unit >/dev/null 2>&1
      rm -f "${units:?}/${unit:?}"
      timeout 20 systemctl --user daemon-reload >/dev/null 2>&1
      return 0
    }
    # A user's services end with their last login unless the account lingers, and every
    # session the daemon started would end with them. So systemd only with lingering.
    choose_service() {
      if has_systemd; then
        if ! lingers; then
          timeout 10 loginctl --no-ask-password enable-linger >/dev/null 2>&1 </dev/null
          if lingers; then put linger_by_us yes; fi
        fi
        if lingers && write_unit && timeout 20 systemctl --user enable $unit >/dev/null 2>&1; then
          put service systemd; return
        fi
        drop_unit
      fi
      put service detached
    }

    stop_daemon() {
      : >"$S/stop"
      if unit_is_ours && has_systemd; then timeout 40 systemctl --user stop $unit >/dev/null 2>&1; fi
      if dp=$(daemon_pid); then
        kill "$dp" 2>/dev/null; n=0
        while daemon_pid >/dev/null; do
          [ $n -lt 20 ] || { kill -9 "$dp" 2>/dev/null; sleep 1; break; }
          sleep 1; n=$((n + 1))
        done
      fi
      ! daemon_pid >/dev/null || return 1
      # The keep-alive of a killed daemon is still asleep. Let it see the stop file.
      (flock -w 5 8) 8>>"$S/keeper"
      return 0
    }
    run_version() {
      stop_daemon && point "$G/current" "versions/$1" || return 1
      rm -f "${S:?}/stop" "${S:?}/start.log" "${S:?}/start.last"
      if [ "$(get service)" = systemd ]; then
        timeout 40 systemctl --user reset-failed $unit >/dev/null 2>&1
        timeout 40 systemctl --user start $unit >/dev/null 2>&1
      else
        # What is ignored here would stay ignored in every session the daemon starts.
        (trap - HUP PIPE; exec setsid /bin/sh "$S/run" --keep) >/dev/null 2>&1 </dev/null 9>&- &
      fi
      end=$(($(now) + 30))
      while [ "$(now)" -lt $end ]; do
        if dp=$(daemon_pid); then
          case $(exe_of "$dp") in
            */versions/"$1"/graphcoded) timeout 10 "$V/$1/graphcode" projects >/dev/null 2>&1 && return 0;;
          esac
        fi
        sleep 1
      done
      return 1
    }

    # The last thing a daemon that did not start has said. The log comes last, being newer.
    start_reason() { cat "$S/start.last" "$S/start.log" 2>/dev/null | tail -n 1; }

    is_launcher() { grep -qF "$made_by" "$G/bin/graphcode" 2>/dev/null; }
    # A file, never a link: released Macs write their Python client through whatever is
    # there. They cannot open a read-only file.
    take_cli() {
      mkdir -p "$G/bin" "$S/replaced" || return 1
      if ! is_launcher; then
        for f in graphcode .shim-stamp; do
          rm -f "${S:?}/replaced/$f"
          [ ! -e "$G/bin/$f" ] || cp -p "$G/bin/$f" "$S/replaced/$f" || return 1
        done
      fi
      printf '%s\n' '#!/bin/sh' "$made_by" 'exec "$HOME/.graphcode/current/graphcode" "$@"' \
        >"$G/bin/.graphcode.new" && chmod 555 "$G/bin/.graphcode.new" \
        && mv -f "$G/bin/.graphcode.new" "$G/bin/graphcode"
    }
    give_cli_back() {
      is_launcher || return 0
      if [ -e "$S/replaced/graphcode" ]; then
        cp -p "$S/replaced/graphcode" "$G/bin/.graphcode.new" \
          && mv -f "$G/bin/.graphcode.new" "$G/bin/graphcode" || return 1
      else
        rm -f "${G:?}/bin/graphcode"
      fi
      rm -f "${G:?}/bin/.shim-stamp"
      [ ! -e "$S/replaced/.shim-stamp" ] || cp -p "$S/replaced/.shim-stamp" "$G/bin/.shim-stamp"
    }

    # The host's own zmx is used when it works: running sessions belong to it. Ours is only
    # put in place without one, and only replaced while it has no session.
    choose_zmx() {
      z=$(seen zmx)
      if [ "$(get zmx_by_us)" != yes ]; then
        [ ! -e "$G/bin/zmx" ] || return 0
        if [ -n "$z" ]; then zmx_works "$z" && return 0; fail zmx-broken "$z"; fi
      elif [ -e "$G/bin/zmx" ]; then
        cmp -s "$V/$1/zmx" "$G/bin/zmx" && return 0
        [ -z "$(sessions "$G/bin/zmx")" ] || return 0
      fi
      put zmx_by_us yes
      mkdir -p "$G/bin" && cp "$V/$1/zmx" "$G/bin/.zmx.new" && chmod 755 "$G/bin/.zmx.new" \
        && mv -f "$G/bin/.zmx.new" "$G/bin/zmx"
    }

    report_sessions() { # $1: what `sessions` said before
      after=$(sessions "$(our_zmx)")
      say sessions "$(printf '%s' "$after" | grep -c .)"
      say sessions_lost "$(printf '%s\n' "$1" | while read -r line; do
        [ -z "$line" ] || printf '%s\n' "$after" | grep -qxF "$line" || printf '%s ' "${line% *}"
      done)"
    }

    start() {
      id=$1; valid_id "$id" || fail bad-request id
      may_go_on "$2"
      locked
      may_go_on "$2"
      # Another Mac may have started a newer one since the caller looked.
      [ -z "$3" ] || [ "$(get healthy)" = "$3" ] || fail version-changed "$(get healthy)"
      verified "$V/$id" || fail not-installed "$id"
      if fd=$(foreign_daemon); then fail foreign-daemon "$fd"; fi
      [ ! -e "$units/$unit" ] || unit_is_ours || fail foreign-unit
      login_seen=$(login); was_set PATH || fail login-shell
      healthy=$(get healthy)
      put phase starting
      if [ ! -e "$G/remote-daemons.on" ]; then put flag_by_us yes; : >"$G/remote-daemons.on" || fail not-writable "$G"; fi
      choose_zmx "$id" || fail not-writable "$G/bin"
      write_run
      choose_service
      before=$(sessions "$(our_zmx)")
      printf '{"version":1}\n' >"$G/host-daemon.on.new" \
        && mv -f "$G/host-daemon.on.new" "$G/host-daemon.on" || fail not-writable "$G"
      if run_version "$id" && take_cli; then
        if [ -n "$healthy" ] && [ "$healthy" != "$id" ]; then put previous "$healthy"; fi
        put healthy "$id"; put phase running
        for old in "$V"/*; do
          case ${old##*/} in "$id"|"$(get previous)"|"$(get installed)") ;; *) [ ! -d "$old" ] || nod_runs_from "$(cd "$old" && pwd -P)" || discard "$old";; esac
        done
        report_sessions "$before"
        say service "$(get service)"; say running "$id"; say daemon_pid "$(daemon_pid)"
        return 0
      fi
      reason=$(start_reason)
      if [ -z "$healthy" ]; then
        if undo_start; then put phase installed; failure=did-not-start; else put phase down; failure=undo-failed; fi
        report_sessions "$before"
        fail $failure "$reason"
      fi
      if run_version "$healthy"; then
        put phase running
        report_sessions "$before"
        say running "$healthy"
        fail went-back "$reason"
      fi
      put phase down
      fail nothing-runs "$reason"
    }

    restart() {
      locked
      id=$(get healthy); [ -n "$id" ] || fail not-running
      login_seen=$(login); was_set PATH || fail login-shell
      before=$(sessions "$(our_zmx)")
      if ! run_version "$id"; then put phase down; fail nothing-runs "$(start_reason)"; fi
      put phase running
      report_sessions "$before"
      say running "$id"; say daemon_pid "$(daemon_pid)"
    }

    undo_start() {
      stop_daemon || return 1
      rm -f "${G:?}/host-daemon.on"
      drop_unit
      give_cli_back || return 1
      # Without lingering the user's service manager ends, and with it every session the
      # daemon started.
      if [ "$(get linger_by_us)" = yes ]; then
        if [ -z "$(sessions "$(our_zmx)")" ]; then
          timeout 10 loginctl --no-ask-password disable-linger >/dev/null 2>&1 </dev/null
        else say kept linger; fi
      fi
      if [ "$(get zmx_by_us)" = yes ]; then
        if [ -z "$(sessions "$G/bin/zmx")" ]; then rm -f "${G:?}/bin/zmx"; else say kept zmx; fi
      fi
      [ "$(get flag_by_us)" != yes ] || rm -f "${G:?}/remote-daemons.on"
      rm -f "${G:?}/current"
      for k in healthy previous service linger_by_us zmx_by_us flag_by_us; do put $k ''; done
    }

    # Anything but a record that says in so many words that the Mac owns the project, a
    # damaged one included, keeps the daemon here.
    owned_project() {
      for r in "$G"/ownership/*; do
        [ -e "$r" ] || continue
        grep -q '"owner":"mac"' "$r" 2>/dev/null || { printf %s "${r##*/}"; return 0; }
      done
      return 1
    }
    remove() {
      locked
      if r=$(owned_project); then fail still-owns "$r"; fi
      login_seen=$(login)
      put phase removing
      stop_daemon || fail could-not-stop
      undo_start || fail not-writable "$G"
      if [ -d "$V" ]; then discard "$V"; fi
      discard "$S"
      say removed yes
    }

    # Finds a project's record (ProjectOwnership). Sets file, number, owner and by; number is
    # 0 without one. Anything that is not exactly what `record` writes is damaged.
    record() { printf '{"by":"%s","number":%s,"owner":"%s","path":"%s"}\n' "$1" "$2" "$3" "$escaped"; }
    find_record() {
      real=$(readlink -f -- "$1" 2>/dev/null) && [ -d "$real" ] || fail no-project "$1"
      case $real in *[[:cntrl:]]*) fail no-project;; esac
      escaped=$(printf %s "$real" | sed 's/[\\"]/\\&/g')
      file=$G/ownership/$(printf %s "$real" | sha256sum | cut -d' ' -f1).json
      number=0; owner=none; by=
      [ -e "$file" ] || return 0
      by=$(sed -n 's/^{"by":"\([0-9A-F-]*\)",.*/\1/p' "$file")
      number=$(sed -n 's/^{"by":"[0-9A-F-]*","number":\([1-9][0-9]*\),.*/\1/p' "$file")
      owner=$(sed -n 's/^{"by":"[0-9A-F-]*","number":[0-9]*,"owner":"\([a-z]*\)",.*/\1/p' "$file")
      case $owner in mac|host) ;; *) fail damaged-record "$file";; esac
      [ "$(cat "$file")" = "$(record "$by" "$number" "$owner")" ] || fail damaged-record "$file"
    }
    say_record() {
      say number "$number"; say owner "$owner"; say path "$real"
      [ -z "$by" ] || say by "$by"
    }
    owner() { find_record "$1"; say_record; }
    # PATH OWNER NUMBER ATTEMPT. Returns 1 when this attempt has already done it.
    find_number() {
      case $2 in mac|host) ;; *) fail bad-request owner;; esac
      case $3 in ''|*[!0-9]*|??????????*) fail bad-request number;; esac
      case $4 in ''|*[!0-9A-F-]*) fail bad-request attempt;; esac
      locked
      find_record "$1"
      # The same attempt again, after its answer was lost.
      if [ "$by" = "$4" ] && [ "$owner" = "$2" ] && [ "$number" = $(($3 + 1)) ]; then return 1; fi
      if [ "$number" != "$3" ]; then say_record; fail owner-changed; fi
    }
    write_next() { # OWNER ATTEMPT
      mkdir -p "$G/ownership" || fail not-writable "$G/ownership"
      number=$((number + 1)); owner=$1; by=$2
      record "$by" "$number" "$owner" >"$G/ownership/.new" && { sync "$G/ownership/.new" 2>/dev/null || sync; } \
        && mv -f "$G/ownership/.new" "$file" || fail not-writable "$file"
      sync "$G/ownership" 2>/dev/null || sync
    }
    own() {
      if find_number "$@"; then
        if [ "$2" = host ]; then
          [ -e "$G/host-daemon.on" ] || fail not-running
          # One that has just died is brought back within seconds. A refusal would undo the
          # whole handover.
          n=0
          until daemon_pid >/dev/null; do
            [ $n -lt 20 ] || fail not-running
            sleep 1; n=$((n + 1))
          done
        fi
        write_next "$2" "$4"
      fi
      say_record
    }
    # Never changes the owner, so it needs neither the ramp nor a running daemon.
    raise() {
      if find_number "$@"; then
        if [ "$owner" != "$2" ]; then say_record; fail owner-changed; fi
        write_next "$2" "$4"
      fi
      say_record
    }
    # Only the first record of a project can go: a higher number is known to some Mac.
    unrecord() {
      [ "$2" = 1 ] || fail bad-request number
      case $3 in ''|*[!0-9A-F-]*) fail bad-request attempt;; esac
      locked
      find_record "$1"
      if [ "$number" = 0 ]; then say_record; return 0; fi
      if [ "$by" != "$3" ] || [ "$owner" != mac ] || [ "$number" != "$2" ]; then say_record; fail owner-changed; fi
      rm -f "$file" || fail not-writable "$file"
      sync "$G/ownership" 2>/dev/null || sync
      rmdir "$G/ownership" 2>/dev/null
      number=0; owner=none; by=
      say_record
    }

    # What the daemon had saved for the Mac (RelayOutbox). For after a removal: a daemon that
    # runs, or that something can bring back, sends it itself.
    find_outbox() {
      if [ -d "$S" ]; then locked; fi
      if daemon_pid >/dev/null || [ -e "$S/run" ] || [ -e "$G/host-daemon.on" ]; then
        fail daemon-runs
      fi
      # One with another folder does not send these, but which folder it has cannot be seen.
      if fd=$(foreign_daemon); then fail foreign-daemon "$fd"; fi
      file=$G/relay/outbox-$(printf 'the Mac' | sha256sum | cut -d' ' -f1).log
      [ -e "$file" ] || [ -L "$file" ] || return 1
      if [ -L "$file" ] || [ ! -f "$file" ]; then fail bad-outbox "$file"; fi
      size=$(stat -c %s "$file") || fail bad-outbox "$file"
      [ "$size" -le 33554432 ] || fail too-large "$size"
    }
    sha_of() { sha256sum <"$1" | cut -d' ' -f1; }
    outbox() {
      if ! find_outbox; then say outbox none; return 0; fi
      sha=$(sha_of "$file")
      printf gcdata:; base64 -w0 <"$file"; echo
      [ "$(sha_of "$file")" = "$sha" ] || fail changed
      say outbox "$sha"
    }
    outbox_taken() {
      case $1 in *[!0-9a-f]*) fail bad-request;; esac
      [ ${#1} = 64 ] || fail bad-request
      if ! find_outbox; then
        [ -f "$file.taken-$1" ] || fail no-outbox
        return 0
      fi
      [ "$(sha_of "$file")" = "$1" ] || fail changed
      mv "$file" "$file.taken-$1" || fail not-writable "$file"
      sync "$G/relay" 2>/dev/null || sync
    }

    case ${1:-} in
      outbox) [ $# = 1 ] || fail bad-request; outbox;;
      outbox-taken) [ $# = 2 ] || fail bad-request; outbox_taken "$2";;
      owner) [ $# = 2 ] || fail bad-request; owner "$2";;
      unrecord) [ $# = 4 ] || fail bad-request; unrecord "$2" "$3" "$4";;
      own) [ $# = 5 ] || fail bad-request; own "$2" "$3" "$4" "$5";;
      raise) [ $# = 5 ] || fail bad-request; raise "$2" "$3" "$4" "$5";;
      check|status|restart|remove) [ $# = 1 ] || fail bad-request; "$1";;
      receive) [ $# = 4 ] || [ $# = 5 ] || fail bad-request; receive "$2" "$3" "$4" "${5:-}";;
      receive-nod) [ $# = 5 ] || fail bad-request; receive_nod "$2" "$3" "$4" "$5";;
      start) [ $# -ge 2 ] && [ $# -le 4 ] || fail bad-request; start "$2" "${3:-}" "${4:-}";;
      *) fail bad-request;;
    esac
    say "done" yes
    """#
}
