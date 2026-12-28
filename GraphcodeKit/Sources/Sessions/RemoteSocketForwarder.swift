import Foundation

/// Keeps one `ssh -N -R` alive per remote host, putting the local daemon's socket at
/// the *canonical* path on that host — `~/.graphcode/graphcoded.sock` — so the
/// delivered `graphcode` shim needs no configuration to find it: the same default dial
/// as a local CLI, just answered from across the wire.
///
/// A dedicated persistent connection rather than `-R` on the launch dial, because the
/// dial exits the moment `zmx run` returns and a remote forward lives exactly as long
/// as the connection carrying it. The loop's session outlives every ssh graphcode
/// makes; only a process whose whole job is to stay connected can keep the socket
/// there while the loop works.
///
/// The wrapping shell loop handles the two ways this dies in practice: a dropped
/// connection (retry after a beat, same posture as `SSHReconnectLoop`) and a stale
/// socket left by a crash — sshd refuses to bind over one and, unlike the client-side
/// `StreamLocalBindUnlink`, offers no client-controllable unlink, so each attempt
/// claims the path in a short pre-dial and fails fast (`ExitOnForwardFailure`) rather
/// than connecting uselessly. That pre-dial also answers where the socket may bind:
/// `-R` needs an absolute path and nothing local knows the remote home, so the same
/// round-trip prints `$HOME`.
///
/// **The remote socket is the lock.** The app and the daemon each run one of these per
/// host, and the actor below is per process, so neither knows about the other. The
/// pre-dial used to `rm -f` the socket unconditionally, which let a terminal opening in
/// the app delete the daemon's working endpoint and leave every remote CLI call failing
/// while both forwarders still looked alive. Now it removes the path only when a real
/// daemon request through it is refused (`claimCommand`); an answer, or a daemon too busy
/// to answer in time, makes this loop a standby that re-claims on `recheck` and takes
/// over when the other owner's endpoint dies.
///
/// A serving forward never probes or removes anything: it re-checks on the same cadence
/// that the socket it bound is still the one at the path (`checkCommand`, by inode), and
/// steps aside when it is gone or another owner's has replaced it. A stalled connection
/// is ssh's to notice (`ServerAliveInterval`), not this loop's.
///
/// A machine whose projects were handed over (`DelegatedProjects`) runs its own daemon,
/// which owns that path. Nothing here claims, binds, or removes it there.
///
/// Every dial runs in the background under a one-second `kill -0 $PPID` watch, so a
/// forwarder never outlives the process that spawned it — not even while blocked inside
/// a hung `ssh` or `gh`, which is how forwarders used to end up reparented to launchd,
/// fighting a restarted daemon's for the bind. Each change of state is a `dials.log`
/// line; repeats of the same state are not, since that log is shared with every launch
/// decision on this Mac and a down host would otherwise trim them all away.
public actor RemoteSocketForwarder {
  public static let shared = RemoteSocketForwarder(logHome: realHome)

  private var forwarders: [String: Process] = [:]
  /// Hosts whose last project was removed. Stopping the process is not enough on its own:
  /// an ensure already in flight, or a goal poller of a graph still in memory, would start
  /// the next one and take the host back from whichever workspace it was released to.
  private var released: Set<String> = []
  private static var realHome: URL { FileManager.default.homeDirectoryForCurrentUser }
  private let logHome: URL
  private let script: @Sendable (RemoteProjectLocation) -> String
  private let hostOwnsSocket: @Sendable (RemoteProjectLocation) -> Bool

  /// `logHome` is the home whose `dials.log` this writes to. It has no default, so that a
  /// test cannot write to the human's by leaving it out.
  init(
    logHome: URL,
    script: @escaping @Sendable (RemoteProjectLocation) -> String = {
      RemoteSocketForwarder.forwardScript(for: $0, localSocketPath: DaemonSocketPath.url.path)
    },
    hostOwnsSocket: @escaping @Sendable (RemoteProjectLocation) -> Bool = {
      DelegatedProjects().hostOwnsSocket($0)
    }
  ) {
    self.logHome = logHome
    self.script = script
    self.hostOwnsSocket = hostOwnsSocket
  }

  /// Starts the forwarder for this host unless one is already running — which is now a
  /// sufficient test, since a running one either serves a healthy endpoint or stands by
  /// to take one over. The remote shim's own error still says the daemon is unreachable;
  /// `dials.log` says why.
  public func ensureForwarding(to location: RemoteProjectLocation) {
    #if os(Windows)
      _ = location
      return
    #else
      let key = location.authority
      guard !released.contains(key) else { return }
      guard !hostOwnsSocket(location) else {
        if let existing = forwarders.removeValue(forKey: key), existing.isRunning {
          existing.terminate()
        }
        return
      }
      if let existing = forwarders[key], existing.isRunning { return }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", script(location)]
      if logHome != Self.realHome {
        process.environment = ProcessInfo.processInfo.environment
          .merging(["HOME": logHome.path]) { $1 }
      }
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      do {
        try process.runWithOpenSignals()
        forwarders[key] = process
      } catch {
        DialLog.record(session: "bridge", dial: Self.owner, event: "spawn-failed", home: logHome)
      }
    #endif
  }

  func isForwarding(to location: RemoteProjectLocation) -> Bool {
    forwarders[location.authority]?.isRunning == true
  }

  /// Stops this host's forwarder and keeps it stopped until `admit`, so another workspace's
  /// forwarder can take the remote socket over. The script's TERM trap ends the `ssh` it is
  /// running; a socket left on the host is refused by then, and the next claim clears it.
  public func release(_ location: RemoteProjectLocation) {
    let key = location.authority
    released.insert(key)
    guard let process = forwarders.removeValue(forKey: key), process.isRunning else { return }
    process.terminate()
    DialLog.record(session: "bridge", dial: Self.owner, event: "released", home: logHome)
  }

  /// Replaces a running forwarder, whose dials were fixed when it started, with one that
  /// dials as this process does now. The old one keeps its place until it has exited: a
  /// new one that found its endpoint still answering would stand by for minutes.
  public func restart(_ location: RemoteProjectLocation) async {
    guard let process = forwarders[location.authority], process.isRunning else { return }
    process.terminate()
    for _ in 0..<100 where process.isRunning {
      try? await Task.sleep(for: .milliseconds(100))
    }
    try? await Task.sleep(for: .seconds(1))
    ensureForwarding(to: location)
  }

  /// Lets a released host be forwarded to again — a project on it was opened. Starts
  /// nothing: the next `ensureForwarding` does.
  public func admit(_ location: RemoteProjectLocation) {
    released.remove(location.authority)
  }

  /// Which process a `dials.log` line came from — the app and the daemon both forward.
  static var owner: String {
    let name = ProcessInfo.processInfo.processName.filter {
      $0.isASCII && ($0.isLetter || $0.isNumber)
    }
    return name.isEmpty ? "unknown" : String(name.prefix(24))
  }

  /// ASCII and bounded in bytes, so a `dials.log` line stays inside the per-line budget
  /// `DialLog`'s trim depends on.
  static func logHost(_ authority: String) -> String {
    String(String.UnicodeScalarView(authority.unicodeScalars.filter(\.isASCII).prefix(64)))
  }

  /// Runs `script` under `/bin/sh` on the remote, whatever the login shell is: sshd hands
  /// the command to the user's shell, and fish or tcsh would reject `if`/`fi` and `2>&1`.
  static func posix(_ script: String) -> String {
    "exec /bin/sh -c " + RemoteProjectLocation.shellQuoted(script)
  }

  /// One framed `listRecentProjects` and the first byte back: an answer proves the whole
  /// path — sshd's listener, the connection carrying it, and the daemon behind it. Exits
  /// 0 when answered, 3 when nothing came back in time, and 1 when the path is refused,
  /// missing, or closed on — only that last is a stale socket. A busy daemon is somebody's
  /// working endpoint, so a timeout must never read as dead.
  static func liveProbe(timeout: Int) -> String {
    "import os,socket,struct,sys;"
      + "sys.excepthook=lambda t,v,b:os._exit(3 if issubclass(t,socket.timeout) else 1);"
      + "s=socket.socket(socket.AF_UNIX);s.settimeout(\(timeout));s.connect(sys.argv[1]);"
      + "m=b'{\"listRecentProjects\":{}}';s.sendall(struct.pack('>I',len(m))+m);"
      + "os._exit(0 if s.recv(1) else 1)"
  }

  /// Prints `live:$HOME` when another forward holds the canonical path, and otherwise
  /// clears it (with the Windows bridge's state, which would shadow it) and prints
  /// `free:$HOME`. Without python3 nothing can be proved either way, so an existing
  /// socket is left alone: the delivered shim needs python3 too, so such a host has no
  /// remote CLI to serve.
  static func claimCommand(probeTimeout: Int = 10) -> String {
    posix(
      "S=\(socketExpression); mkdir -p \"$HOME/.graphcode\" || exit 1;"
        + " if command -v python3 >/dev/null 2>&1; then python3 -c "
        + RemoteProjectLocation.shellQuoted(liveProbe(timeout: probeTimeout))
        + " \"$S\" >/dev/null 2>&1; P=$?; elif [ -S \"$S\" ]; then P=0; else P=1; fi;"
        + " if [ $P -ne 1 ]; then printf 'live:%s' \"$HOME\"; else rm -f \"$S\""
        + " \"$HOME/.graphcode/bridge-state.json\""
        + " \"$HOME/.graphcode/bridge-state-generation\""
        + " \"$HOME/.graphcode/bridge-state.json.lock\""
        + " && printf 'free:%s' \"$HOME\"; fi")
  }

  /// Prints `ino:` and the inode of the socket at the canonical path, or `ino:` alone when
  /// there is none — what a serving forward compares against the one it first saw.
  static var checkCommand: String {
    posix("S=\(socketExpression); [ -S \"$S\" ] && set -- $(ls -di \"$S\"); printf 'ino:%s' \"$1\"")
  }

  /// A shell test that is true once `location`'s machine is in the delegated list. The
  /// running loop asks it as well as `ensureForwarding`: the app's forwarders belong to
  /// another process than the daemon that hands a machine over.
  ///
  /// A file without the exact frame `DelegatedProjects` writes counts as damaged, which is
  /// true for every machine. Damage inside an entry is beyond a shell; the next
  /// `ensureForwarding` reads the list in full and ends the loop then.
  static func delegatedCheck(
    for location: RemoteProjectLocation, in list: DelegatedProjects = DelegatedProjects()
  ) -> String {
    let file = RemoteProjectLocation.shellQuoted(list.fileURL.path)
    let host = RemoteProjectLocation.shellQuoted("\"\(DelegatedProjects.host(of: location))\"")
    let frame = RemoteProjectLocation.shellQuoted(DelegatedProjects.framePattern)
    return "[ -e \(file) ] && { ! grep -q -e \(frame) \(file) 2>/dev/null"
      + " || grep -qF -e \(host) \(file) 2>/dev/null; }"
  }

  static let socketExpression = "\"$HOME/.graphcode/graphcoded.sock\""

  static func forwardScript(for location: RemoteProjectLocation, localSocketPath: String)
    -> String
  {
    let claim = location.sshCommandLine(remoteCommand: claimCommand())
    let check = location.sshCommandLine(remoteCommand: checkCommand)
    let forward = forwardCommandLine(for: location, localSocketPath: localSocketPath)
    let host = logHost(location.authority)
    let delegated = delegatedCheck(for: location)
    if location.isCodespace {
      return codespaceForwardScript(
        claim: claim, check: check, forward: forward, host: host, delegated: delegated)
    }
    return sshForwardScript(
      claim: claim, check: check, forward: forward, host: host, delegated: delegated)
  }

  static func sshForwardScript(
    claim: String, check: String, forward: String, host: String, recheck: Int = 60,
    delegated: String = "false"
  ) -> String {
    supervisor(
      claim: claim, check: check, forward: forward, host: host, recheck: recheck,
      delegated: delegated)
        + """
        while gc_up; do \
        if gc_watch gc_claim; then R=$(cat "$gc_tmp"); \
        case $R in \
        live:*) gc_note standby; gc_nap \(recheck); continue;; \
        free:*) H=${R#free:}; gc_serve;; \
        *) gc_note claim-unreadable;; \
        esac; \
        else gc_note claim-failed; fi; \
        gc_nap 5; \
        done; \
        gc_log "$(gc_given && echo delegated || echo parent-gone)"
        """
  }

  /// A codespace's loop backs off instead of redialing every five seconds, and gives up
  /// once the codespace has been down for `schedule.pauseAfter` — each attempt is two gh
  /// runs against the human's Codespaces rate limit (issue #480). `ensureForwarding`
  /// starts a fresh one on the next ensure, which `CodespaceDialBreaker` lets through only
  /// on its schedule. For the same quota, a standby or a serving forward re-checks the
  /// endpoint every five minutes rather than every one.
  ///
  /// Only a forward that stayed up past `upAfter` proves the codespace was reachable: a
  /// pre-dial can spend up to five minutes inside gh waiting for a codespace to start and
  /// still fail. A `live` answer proves it outright.
  static func codespaceForwardScript(
    claim: String, check: String = "true", forward: String, host: String = "test",
    schedule: CodespaceDialSchedule = .standard, upAfter: Int = 60, maxWait: Int = 60,
    recheck: Int = 300, delegated: String = "false"
  ) -> String {
    supervisor(
      claim: claim, check: check, forward: forward, host: host, recheck: recheck,
      delegated: delegated)
        + """
        gc_down=; gc_wait=5; \
        while gc_up; do \
        if gc_watch gc_claim; then R=$(cat "$gc_tmp"); \
        case $R in \
        live:*) gc_note standby; gc_down=; gc_wait=5; gc_nap \(recheck); continue;; \
        free:*) H=${R#free:}; gc_t=$(date +%s); gc_serve; \
        [ $(($(date +%s) - gc_t)) -ge \(upAfter) ] && { gc_down=; gc_wait=5; };; \
        *) gc_note claim-unreadable;; \
        esac; \
        else gc_note claim-failed; fi; \
        gc_now=$(date +%s); gc_down=${gc_down:-$gc_now}; \
        [ $((gc_now - gc_down)) -ge \(schedule.pauseAfter) ] && { gc_log paused; exit 0; }; \
        gc_nap $gc_wait; gc_wait=$((gc_wait * 2)); \
        [ $gc_wait -gt \(maxWait) ] && gc_wait=\(maxWait); \
        done; \
        gc_log "$(gc_given && echo delegated || echo parent-gone)"
        """
  }

  /// The functions both loops share.
  ///
  /// - `gc_up` also fails once the machine is delegated, so every wait and dial below ends
  ///   within a second of the handover: from then on the socket is its own daemon's.
  /// - `gc_watch` runs a dial in the background, into `$gc_tmp` rather than a command
  ///   substitution, and polls: a foreground `ssh` or `gh` that hangs would keep the shell
  ///   from reaching its next `kill -0 $PPID`, and a `$(…)` would hold off the TERM trap
  ///   until it returned.
  /// - `gc_stop` takes the dial's own children with it: a backgrounded function is a
  ///   subshell, and killing only that would orphan the `ssh` it is waiting on.
  /// - `gc_serve` takes the first inode it sees as its own — a bind that failed would have
  ///   ended the forward (`ExitOnForwardFailure`) — and checks every few seconds until it
  ///   has one, since gh can take a while to connect.
  /// - A forward that exits by itself within ten seconds failed to bind; `gc_note` keeps a host that
  ///   refuses every bind to one line.
  static func supervisor(
    claim: String, check: String, forward: String, host: String, recheck: Int,
    delegated: String = "false"
  ) -> String {
    """
    gc_host=\(RemoteProjectLocation.shellQuoted(host)); gc_f=; gc_q=; gc_was=; \
    gc_tmp=$(mktemp "${TMPDIR:-/tmp}/gcbridge.XXXXXX") || exit 1; \
    gc_given() { \(delegated); }; \
    gc_up() { kill -0 $PPID 2>/dev/null && ! gc_given; }; \
    gc_log() { gc_ev="$1 $gc_host ppid=$PPID"; \
    \(DialLog.fragment(session: "bridge", dial: owner, event: "forward", detailVariable: "gc_ev")); }; \
    gc_note() { [ "$1" = "$gc_was" ] || gc_log "$1"; gc_was=$1; }; \
    gc_stop() { [ -n "$1" ] || return 0; pkill -TERM -P $1 2>/dev/null; kill $1 2>/dev/null; }; \
    gc_nap() { gc_i=0; while [ $gc_i -lt $1 ] && gc_up; do sleep 1; gc_i=$((gc_i + 1)); done; }; \
    gc_claim() { \(claim); }; \
    gc_check() { \(check); }; \
    gc_bind() { \(forward); }; \
    gc_watch() { "$@" > "$gc_tmp" 2>/dev/null & gc_q=$!; \
    while kill -0 $gc_q 2>/dev/null; do gc_up || gc_stop $gc_q; sleep 1; done; \
    wait $gc_q; gc_rc=$?; gc_q=; return $gc_rc; }; \
    gc_serve() { gc_up || return 0; [ "$gc_was" = forward-failed ] || gc_note bind; \
    gc_t0=$(date +%s); gc_bind & gc_f=$!; gc_n=0; gc_ino=; gc_end=; gc_next=\(min(5, recheck)); \
    while kill -0 $gc_f 2>/dev/null; do gc_up || { gc_end=parent; break; }; sleep 1; gc_n=$((gc_n + 1)); \
    [ $gc_n -lt $gc_next ] && continue; gc_n=0; \
    gc_watch gc_check || continue; gc_seen=$(cat "$gc_tmp"); \
    case $gc_seen in ino:*) ;; *) continue;; esac; gc_seen=${gc_seen#ino:}; \
    if [ -z "$gc_ino" ]; then [ -n "$gc_seen" ] && { gc_ino=$gc_seen; gc_next=\(recheck); }; \
    elif [ -z "$gc_seen" ]; then gc_end=endpoint-lost; break; \
    elif [ "$gc_seen" != "$gc_ino" ]; then gc_end=endpoint-replaced; break; fi; done; \
    gc_stop $gc_f; wait $gc_f 2>/dev/null; gc_f=; \
    if [ -n "$gc_end" ]; then [ $gc_end = parent ] || gc_note $gc_end; \
    elif [ $(($(date +%s) - gc_t0)) -lt 10 ]; then gc_note forward-failed; \
    else gc_note forward-ended; fi; }; \
    trap 'rm -f "$gc_tmp"' EXIT; \
    trap 'gc_stop "$gc_f"; gc_stop "$gc_q"; exit 0' TERM HUP INT; \

    """
  }

  /// The `ssh -N -R` line itself, with the remote socket path assembled around the
  /// `$H` the pre-dial captured — which is why this is a shell line and not an argv.
  /// Public for the tests that pin the codespace/ssh split of the dial.
  public static func forwardCommandLine(
    for location: RemoteProjectLocation, localSocketPath: String
  )
    -> String
  {
    var argv: [String]
    if location.isCodespace {
      // gh names the destination itself; `-N` and the forward ride through as
      // ssh-flags, past the `--`.
      argv = CodespaceDialGuard.shared.guarded(
        [GhLocator.executablePath, "codespace", "ssh", "-c", location.host, "--"],
        host: location.host)
    } else {
      argv = [SSHExecutableResolver.executableURL()?.path ?? "ssh"]
    }
    argv += [
      "-N",
      "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
      "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
    ]
    if !location.isCodespace, let port = location.port { argv += ["-p", String(port)] }
    var quoted =
      argv.map(RemoteProjectLocation.shellQuoted) + [
        "-R",
        "\"$H\""
          + RemoteProjectLocation.shellQuoted("/.graphcode/graphcoded.sock:" + localSocketPath),
      ]
    if !location.isCodespace {
      quoted.append(RemoteProjectLocation.shellQuoted(location.sshDestination))
    }
    return quoted.joined(separator: " ")
  }
}
