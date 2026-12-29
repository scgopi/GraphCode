import Foundation

/// Before a start: is the loop's session still alive although `zmx ls` does not show it?
///
/// zmx up to 0.7.0 can delete the socket of a living session. The session then runs on unseen,
/// and a start made because it "is gone" puts a second agent on the same task. A host may use
/// its own zmx, so this asks the process table, which needs nothing from zmx.
public enum LostSessionGuard {
  /// The row a lost session gets in a local listing. Any `err=` but a refusal reads as unknown.
  static let lostRow = "\terr=NoSocket\tstatus=unreachable\n"

  /// Put once before `look` and `recover`, which name the variable.
  static let definition = "gc_guard=" + RemoteProjectLocation.shellQuoted(script) + "; "

  /// Prints `clear`, `living` or `unsure`.
  static func look(zmxPath: String, sessionName: String) -> String {
    call("look", zmxPath: zmxPath, sessionName: sessionName)
  }

  /// Prints `clear` (nothing lives), `ended` (it lived without a socket and is gone now),
  /// `listed` (it was only slow) or `unsure`. Only the first two allow a start.
  static func recover(zmxPath: String, sessionName: String) -> String {
    call("recover", zmxPath: zmxPath, sessionName: sessionName)
  }

  private static func call(_ mode: String, zmxPath: String, sessionName: String) -> String {
    let quoted = RemoteProjectLocation.shellQuoted
    return "/bin/sh -c \"$gc_guard\" gc \(mode) \(quoted(sessionName)) \(quoted(zmxPath))"
  }

  /// A pane's turn before it creates a session: ends the shell with `exitCode` unless a start
  /// is allowed. For `listed` the attach that follows joins the session.
  public static func paneFragment(
    zmxPath: String, sessionName: String, dial: String, exitCode: Int32
  ) -> String {
    let log = { DialLog.fragment(session: sessionName, dial: dial, event: $0) }
    return definition
      + "gc_lost=$(\(recover(zmxPath: zmxPath, sessionName: sessionName))); "
      + "case \"$gc_lost\" in clear|listed) ;; ended) \(log("lost-ended"));; "
      + "*) \(log("skipped-unreachable")); "
      + #"printf '\033[1;33m── This loop still runs, but cannot be reached. Not starting a second one. ──\033[0m\r\n'; "#
      + "exit \(exitCode);; esac; "
  }

  static func listing(_ output: String, addingLost names: some Sequence<Substring>) -> String {
    let shown = Set(output.split(whereSeparator: \.isWhitespace))
    let lost = Set(names).filter { !shown.contains("name=\($0)") }.sorted()
    guard !lost.isEmpty else { return output }
    return output + (output.isEmpty || output.hasSuffix("\n") ? "" : "\n")
      + lost.map { "name=\($0)\(lostRow)" }.joined()
  }

  /// Without single quotes, so that it stays small through every shell it is quoted for.
  ///
  /// A daemon is told from a client, whose arguments are the same, by having no terminal. It is
  /// ended only when its socket is gone and it has this socket folder open, which every zmx
  /// daemon does: the same name in another folder is not ours to end.
  ///
  /// An agent can outlive its daemon, and then nothing names the loop any more. So what is
  /// about to end is written down first, with its start time, and counts until it is gone.
  ///
  /// `tdev` on macOS, whose `ps` is more than twice as slow with `tty`. Linux takes `tdev` too,
  /// but prints a dash for every process.
  static let script = #"""
    PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"; mode=$1; name=$2; zmx=$3
    kept="${HOME:-/nonexistent}/.graphcode/lost"
    say() { echo "$1"; exit 0; }
    processes() {
      t=tty; [ "$(uname)" != Darwin ] || t=tdev
      ps -A -ww -o pid= -o ppid= -o pgid= -o $t= -o ucomm= -o args= 2>/dev/null && return 0
      [ -r /proc/self/stat ] || return 1
      for f in /proc/[0-9]*/stat; do
        s=$(cat "$f" 2>/dev/null) || continue
        p=${f#/proc/}; p=${p%/stat}; c=${s#*\(}; c=${c%\)*}; set -- ${s##*\) }
        t="?"; [ "$5" = 0 ] || t=tty
        echo "$p $2 $3 $t $c $(tr "\000\n" "  " <"/proc/$p/cmdline" 2>/dev/null)"
      done
    }
    daemons() {
      printf "%s\n" "$all" | grep zmx | while read -r p pp g t c a; do
        case $c in *zmx*) ;; *) continue;; esac
        case $t in "?"|"??") ;; *) continue;; esac
        for verb in run attach; do
          pre=${a%%" $verb $name"*}; [ "$pre" != "$a" ] || continue
          case $pre in *" run "*|*" attach "*) continue;; *zmx*) ;; *) continue;; esac
          rest=${a#"$pre $verb "}; n=${rest%% *}
          if [ "$mode" = all ]; then echo "$n"; elif [ "$n" = "$name" ]; then echo "$p"; fi
        done
      done
    }
    look() { all=$(processes) && [ -n "$all" ] || return 1; found=$(daemons); }
    born() {
      if [ -r "/proc/$1/stat" ]; then
        s=$(cat "/proc/$1/stat" 2>/dev/null); set -- ${s##*\) }
        if [ "$1" = Z ]; then echo gone; else echo "${20}"; fi
      else
        set -- $(LC_ALL=C TZ=UTC0 ps -o stat= -o lstart= -p "$1" 2>/dev/null)
        case $1 in "") ;; Z*) echo gone;; *) shift; echo "$*";; esac
      fi
    }
    outlived() {
      [ -e "$kept/$1" ] || return 1
      [ -r "$kept/$1" ] || return 0
      while read -r p b; do
        now=$(born "$p"); [ "$now" != "$b" ] || return 0
        [ -n "$now" ] || ! kill -0 "$p" 2>/dev/null || return 0
      done <"$kept/$1"
      rm "$kept/$1" 2>/dev/null; return 1
    }
    none() { if outlived "$name"; then say "$1"; else say clear; fi; }
    pick() {
      printf "%s\n" "$all" | while read -r p pp g rest; do
        case $1 in p) of=$p;; pp) of=$pp;; g) of=$g;; esac
        case " $3 " in *" $of "*) if [ "$2" = g ]; then echo "$g"; else echo "$p"; fi;; esac
      done | tr "\n" " "
    }
    family() {
      near=$(pick pp p "$1"); near="$near$(pick pp p "$near")"
      pick g p "$(pick p g "$near")"
    }
    in_folder() {
      if [ -d "/proc/$1/fd" ]; then
        for l in "/proc/$1/fd"/*; do [ "$(readlink "$l" 2>/dev/null)" != "$dir" ] || return 0; done
        return 1
      fi
      lsof -a -p "$1" -d 0-255 -Fn 2>/dev/null | grep -q -x -F "n$dir"
    }

    look || say unsure
    if [ "$mode" = all ]; then
      for f in "$kept/$name"*; do n=${f##*/}; ! outlived "$n" || echo "$n"; done
      say "$found"
    fi
    [ -n "$found" ] || none living
    [ "$mode" != look ] || say living

    round=0
    while true; do
      rows=$("$zmx" ls 2>/dev/null) || say unsure
      rows=$(printf "%s\n" "$rows" | grep -E "(^|[[:space:]])name=$name([[:space:]]|\$)")
      if [ -n "$rows" ]; then
        printf "%s\n" "$rows" | grep -q "[[:space:]]err=" || say listed
      fi
      listed=$rows
      look || say unsure
      [ -n "$found" ] || none unsure
      [ "$round" -lt 5 ] || break
      round=$((round + 1)); sleep 1
    done
    [ -z "$listed" ] || say unsure

    dir=$("$zmx" version 2>/dev/null | sed -n "s/^socket_dir[[:space:]]*//p")
    [ -n "$dir" ] && dir=$(cd "$dir" 2>/dev/null && pwd -P) || say unsure
    [ ! -e "$dir/$name" ] || say unsure
    going=$found
    for d in $found; do
      in_folder "$d" || say unsure
      going="$going $(family "$d")"
    done
    mkdir -p "$kept" 2>/dev/null
    for p in $going; do
      b=$(born "$p")
      case $b in gone) continue;; "") ! kill -0 "$p" 2>/dev/null || say unsure; continue;; esac
      grep -q -x -F "$p $b" "$kept/$name" 2>/dev/null && continue
      echo "$p $b" 2>/dev/null >>"$kept/$name" || say unsure
    done
    kill -TERM $found 2>/dev/null
    round=0
    while outlived "$name"; do
      [ "$round" -lt 10 ] || say unsure
      round=$((round + 1)); sleep 1
    done
    say ended
    """#
}
