import Foundation

/// What one `HostTunnel` runs: two dials, and the scripts at the far end of them.
///
/// The first dial learns the host's home directory, which `-L` and `-R` need spelled out,
/// and clears a `hub.sock` this Mac left behind: sshd will not bind over one. The second
/// carries both forwards and stays up. ssh asks for its forwards before it starts the
/// command, so the command running at all is the proof that both are bound.
///
/// `hub.sock` is removed only when it is this Mac's own. `hub.owner` beside it holds
/// `<hub id> <inode>`, written once the socket is bound, or `<hub id> pending` while a bind
/// is under way. A socket the record does not cover may be another Mac's and is left alone,
/// even when nothing answers on it.
struct HostTunnelDial: Sendable {
  static let marker = "graphcode-tunnel:"
  static let pong = "pong"

  enum Preparation: Equatable {
    case free(home: String)
    /// By the hub with this id, when the host has it on record.
    case taken(by: UUID?)
  }

  let location: RemoteProjectLocation
  let hubID: UUID
  /// The Mac's end of `-L`, and the Mac daemon's own socket at the end of `-R`.
  let localSocket: String
  let daemonSocket: String
  var ssh = SSHExecutableResolver.executableURL()?.path ?? "ssh"
  var gh = GhLocator.executablePath

  func prepareInvocation() -> [String] {
    invocation(flags: [], remoteCommand: Self.prepareCommand(hubID: hubID))
  }

  /// `nil` when a path cannot be written as a forward: ssh splits the pair at a colon and
  /// expands `$`, `%` and `\` in each half.
  func forwardInvocation(home: String) -> [String]? {
    let remote = home + "/.graphcode"
    guard [localSocket, daemonSocket, remote].allSatisfy(Self.isForwardablePath) else {
      return nil
    }
    let escaped = { (path: String) in path.replacingOccurrences(of: "%", with: "%%") }
    return invocation(
      flags: [
        "-o", "ExitOnForwardFailure=yes",
        "-L", "\(escaped(localSocket)):\(escaped(remote))/graphcoded.sock",
        "-R", "\(escaped(remote))/hub.sock:\(escaped(daemonSocket))",
      ],
      remoteCommand: Self.holdCommand(hubID: hubID))
  }

  static func isForwardablePath(_ path: String) -> Bool {
    path.hasPrefix("/")
      && !path.unicodeScalars.contains {
        ":$\\".unicodeScalars.contains($0) || CharacterSet.controlCharacters.contains($0)
      }
  }

  /// Answers `none` when no `RemoteSocketForwarder` loop for `location` is running as this
  /// user, whichever process or version of graphcode started it. It is recognised by how its
  /// script begins; the host goes in as an argument, so this shell never matches itself.
  static func forwarderCheck(for location: RemoteProjectLocation) -> [String] {
    let host = RemoteProjectLocation.shellQuoted(
      RemoteSocketForwarder.logHost(location.authority))
    let script = """
      P=$(ps -axww -o command=) || exit 1; case $P in *"gc_host=$1; gc_f=;"*) W=some;; \
      *) W=none;; esac; printf '\n\(marker)%s\n' "$W"
      """
    return ["/bin/sh", "-c", script, "sh", host]
  }

  /// Never multiplexed: a shared master would outlive the daemon, and forwards handed to
  /// one stay bound after the ssh that asked for them has gone.
  private func invocation(flags: [String], remoteCommand: String) -> [String] {
    let options =
      [
        "-T", "-a", "-x", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
        "-o", "ControlMaster=no", "-o", "ControlPath=none",
      ] + flags
    guard !location.isCodespace else {
      // A guard of its own, always closed: `CodespaceDialGuard.shared` stands open once a
      // window has shown the project, and this dial must not start the codespace even then.
      let running = CodespaceDialGuard()
      running.insert(location.host)
      return running.guarded(
        [gh, "codespace", "ssh", "-c", location.host, "--"] + options + [remoteCommand],
        host: location.host, gh: gh)
    }
    let port = location.port.map { ["-p", String($0)] } ?? []
    return [ssh] + options + port + [location.sshDestination, "--", remoteCommand]
  }

  // MARK: - The host's side

  static func prepareCommand(hubID: UUID) -> String {
    RemoteSocketForwarder.posix(
      """
      \(paths(hubID)); umask 077; mkdir -p "$D" || exit 1; \
      if [ -e "$S" ] || [ -h "$S" ]; then \
      W=; N=; [ -f "$O" ] && read -r W N < "$O"; \
      if [ -S "$S" ] && [ "$W" = "$ID" ] && { [ "$N" = pending ] || [ "$N" = "$(gc_ino)" ]; }; \
      then rm -f "$S" || exit 1; \
      else [ "$N" = "$(gc_ino)" ] || W=; \
      printf '\\n\(marker)taken:%s\\n' "$W"; exit 0; fi; fi; \
      gc_own pending || exit 1; printf '\\n\(marker)free:%s\\n' "$HOME"
      """)
  }

  /// Says the forwards are up, answers each line it is sent, and waits for its stdin to end, which is how it learns that
  /// the connection has gone, and takes its own socket away. It prints nothing after that:
  /// writing to the lost connection would end it before the cleanup.
  static func holdCommand(hubID: UUID) -> String {
    RemoteSocketForwarder.posix(
      """
      trap '' HUP PIPE; \(paths(hubID)); umask 077; I=$(gc_ino); [ -n "$I" ] || exit 1; \
      gc_own "$I" || exit 1; printf '\\n\(marker)ready\\n'; \
      while read -r L; do printf '\\n\(marker)\(pong)\\n'; done; \
      [ "$(gc_ino)" = "$I" ] && rm -f "$S"; exit 0
      """)
  }

  private static func paths(_ hubID: UUID) -> String {
    """
    D="$HOME/.graphcode"; S="$D/hub.sock"; O="$D/hub.owner"; ID=\(hubID.uuidString); \
    gc_ino() { set -- $(ls -di "$S" 2>/dev/null); printf %s "$1"; }; \
    gc_own() { printf '%s %s\\n' "$ID" "$1" > "$O.$$" && mv -f "$O.$$" "$O"; }
    """
  }

  static func preparation(from verdict: String) -> Preparation? {
    if verdict == "taken" { return .taken(by: nil) }
    if verdict.hasPrefix("taken:") {
      return .taken(by: UUID(uuidString: String(verdict.dropFirst("taken:".count))))
    }
    guard verdict.hasPrefix("free:") else { return nil }
    let home = String(verdict.dropFirst("free:".count))
    guard home != "/", isForwardablePath(home) else { return nil }
    return .free(home: home)
  }
}
