import Foundation

/// A project whose working tree lives on another machine, reached over SSH — the
/// docs/09-remote-repositories.md Phase B model.
///
/// **The project path *is* the identity.** A remote project's path is the URI
/// `ssh://user@host[:port]/absolute/path`, following the precedent the global graph set
/// (`graphcode://global`): the daemon keys graphs by path string, the app keys sidebar
/// rows by it, and a URI that embeds the host can never collide with a local folder or
/// with the same folder on a different machine. Everything that treats a project path as
/// a *directory* branches on `parse` returning non-nil.
///
/// **The daemon stays local.** Every remote effect is "run a command over ssh": the
/// session is a `zmx` session on the remote host, started and attached through
/// `sshInvocation`. What that buys — and what it costs (no edge firing while the Mac
/// sleeps) — is docs/09's trade, made deliberately.
public struct RemoteProjectLocation: Equatable, Sendable {
  public var user: String?
  public var host: String
  public var port: Int?
  /// Absolute path of the repository on the remote machine.
  public var remotePath: String
  /// A GitHub Codespace rather than a host ssh can dial directly: `host` holds the
  /// codespace *name*, user and port are meaningless (GitHub's tunnel decides both),
  /// and every invocation goes through `gh codespace ssh`, which owns auth, key
  /// setup, and starting a stopped codespace. Everything above the dial — sessions,
  /// reconnects, presence — is byte-identical to any other remote host.
  public var isCodespace: Bool

  public init(
    user: String? = nil, host: String, port: Int? = nil, remotePath: String,
    isCodespace: Bool = false
  ) {
    self.user = user
    self.host = host
    self.port = port
    self.remotePath = remotePath
    self.isCodespace = isCodespace
  }

  /// The reserved scheme. A path with this prefix is a remote project everywhere a
  /// project path travels.
  public static let scheme = "ssh"

  /// The Codespace variant's scheme: `codespace://<name>/absolute/path` — same
  /// "the path is the identity" rule, with the codespace name where a hostname
  /// would be, so the same folder in a codespace and on a server never collide.
  public static let codespaceScheme = "codespace"

  /// Parses a project path, returning `nil` for anything that isn't a remote one —
  /// which is the branch every existing call site takes for ordinary folders.
  public static func parse(projectPath: String) -> RemoteProjectLocation? {
    if projectPath.hasPrefix("\(codespaceScheme)://") {
      guard let components = URLComponents(string: projectPath),
        components.scheme == codespaceScheme,
        let name = components.host.map(unbracketedHost), SafeArgument.isSafeSSHComponent(name),
        components.user == nil, components.port == nil,
        !components.path.isEmpty, components.path.hasPrefix("/")
      else { return nil }
      return RemoteProjectLocation(host: name, remotePath: components.path, isCodespace: true)
    }
    guard projectPath.hasPrefix("\(scheme)://"),
      let components = URLComponents(string: projectPath),
      components.scheme == scheme,
      let host = components.host.map(unbracketedHost), SafeArgument.isSafeSSHComponent(host),
      components.user.map(SafeArgument.isSafeSSHComponent) ?? true,
      !components.path.isEmpty, components.path.hasPrefix("/")
    else { return nil }
    return RemoteProjectLocation(
      user: components.user, host: host, port: components.port, remotePath: components.path)
  }

  /// The path string this location travels as — `parse`'s inverse.
  public var projectPath: String {
    let encodedPath =
      remotePath.addingPercentEncoding(withAllowedCharacters: Self.remotePathAllowed)
      ?? remotePath
    if isCodespace {
      return "\(Self.codespaceScheme)://\(host)\(encodedPath)"
    }
    return "\(Self.scheme)://\(authority)\(encodedPath)"
  }

  private static let remotePathAllowed: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~/")
    return allowed
  }()

  private static func unbracketedHost(_ host: String) -> String {
    guard host.hasPrefix("["), host.hasSuffix("]") else { return host }
    return String(host.dropFirst().dropLast())
  }

  /// An absolute remote path reduced to the one spelling git will print for it, so two
  /// spellings of one directory can be compared as strings.
  ///
  /// Purely textual, and deliberately so: `URL.resolvingSymlinksInPath` — what the local
  /// twin in `GitClient` uses — would resolve a *server's* path against this Mac's
  /// filesystem. Symlinks on the far side can only be resolved by asking the far side.
  public static func normalizedPath(_ path: String) -> String {
    var segments: [String] = []
    for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
      switch segment {
      case ".": continue
      case "..": if !segments.isEmpty { segments.removeLast() }
      default: segments.append(String(segment))
      }
    }
    return "/" + segments.joined(separator: "/")
  }

  /// `user@host` / `user@host:port` — what `ssh` is pointed at (port rides separately
  /// as `-p`, but the authority string carries it for identity and display).
  public var authority: String {
    let userPart = user.map { "\($0)@" } ?? ""
    let hostPart = host.contains(":") ? "[\(host)]" : host
    let portPart = port.map { ":\($0)" } ?? ""
    return "\(userPart)\(hostPart)\(portPart)"
  }

  /// What ssh itself is told to connect to — the authority without the port.
  public var sshDestination: String {
    let userPart = user.map { "\($0)@" } ?? ""
    let hostPart = host.contains(":") ? "[\(host)]" : host
    return "\(userPart)\(hostPart)"
  }

  /// The sidebar title: the repository folder's name, with the host to tell it apart
  /// from a local checkout of the same project.
  public var displayName: String {
    let leaf = remotePath.split(separator: "/").last.map(String.init) ?? remotePath
    return "\(leaf) @ \(host)"
  }

  /// POSIX single-quote escaping — the one quoting rule that survives every layer here.
  /// ssh joins its command arguments with spaces and hands the result to the remote
  /// login shell, so every remote command is built as one string with each embedded
  /// value quoted by this; nesting works because a quoted string is itself safe to
  /// quote again.
  public static func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// The local argv that runs `remoteCommand` on this host.
  ///
  /// `BatchMode=yes` because nothing launched by the app or daemon has a tty to answer
  /// a password prompt — key auth or fail fast, the same rule the clone form applies.
  /// `interactive` adds `-t`: a terminal surface needs the remote side to have a tty
  /// (zmx attaches a full-screen session), where a launch/query must *not* take one.
  ///
  /// `ServerAlive*` on every connection: without keepalives a dead link (a Codespace
  /// idle-stopping, a network change) is only discovered at the OS TCP timeout, which
  /// reads as a frozen terminal. 5s × 3 bounds detection at ~15s, and an interactive
  /// surface's exit-255 is what the reconnect loop (`SSHReconnectLoop`) retries on.
  ///
  /// `ControlMaster=auto` multiplexes every invocation to one host over one connection.
  /// Without it each presence/usage/activity read, send, and ensure is its own TCP dial
  /// and key exchange — N loops × several reads per poll tick — and that handshake storm
  /// is where the sporadic "ssh failed, retrying" noise on healthy networks came from.
  /// A mux channel over a live master cannot fail in transport the way a fresh dial can.
  /// `ControlPersist` keeps the master up between ticks; a dead master is redialed by
  /// whichever command comes next. A missing socket directory is a hard failure, not a
  /// warning: OpenSSH 10.3 exits 255 with `unix_listener: cannot bind to path` and sends
  /// nothing (measured on the loopback rig), so every spawn site calls
  /// `prepareControlSocketDirectory()` before dialing.
  ///
  /// A Codespace reuses one connection the same way once its ssh user is known, with gh
  /// as the `ProxyCommand` (`multiplexedCodespaceInvocation`). Until then it dials
  /// through `gh codespace ssh -c <name> -- <ssh-flags> <command>` — everything after
  /// `--` reaches gh's underlying ssh untouched, so the keepalive posture carries over,
  /// but `ControlMaster` does not: gh opens a fresh tunnel on a random local port per
  /// run, so its socket would never match again.
  public func sshInvocation(remoteCommand: String, interactive: Bool = false) -> [String] {
    sshInvocation(
      remoteCommand: remoteCommand, interactive: interactive,
      codespaceUser: multiplexedCodespaceUser)
  }

  func sshInvocation(
    remoteCommand: String, interactive: Bool, codespaceUser: String?
  ) -> [String] {
    if isCodespace, let codespaceUser {
      return multiplexedCodespaceInvocation(
        user: codespaceUser, remoteCommand: remoteCommand, interactive: interactive)
    }
    if isCodespace {
      var invocation = [GhLocator.executablePath, "codespace", "ssh", "-c", host, "--"]
      if interactive { invocation.append("-t") }
      invocation += [
        "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
      ]
      invocation.append(remoteCommand)
      invocation = CodespaceDialGuard.shared.guarded(invocation, host: host)
      return invocation
    }
    let controlPath = Self.controlSocketPath(forDestination: "\(Self.scheme)://\(authority)")
    var invocation = [SSHExecutableResolver.executableURL()?.path ?? "ssh"]
    if interactive { invocation.append("-t") }
    invocation += [
      "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
      "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
      "-o", "ControlMaster=auto", "-o", "ControlPath=\(controlPath)",
      "-o", "ControlPersist=43200",
    ]
    if let port { invocation += ["-p", String(port)] }
    invocation += [sshDestination, "--", remoteCommand]
    return invocation
  }

  /// Where the multiplexing sockets live: under `~/.graphcode`, whose short path is
  /// exactly why `SupportDirectory` moved there — `sun_path` is 104 bytes on Darwin and
  /// `controlSocketPath` spends 40 of them.
  public static var controlSocketDirectory: URL {
    SupportDirectory.url.appendingPathComponent("ssh", isDirectory: true)
  }

  /// One master's socket, named for the destination graphcode dials rather than
  /// OpenSSH's `%C`. `%C` hashes the *resolved* `HostName`, so two `~/.ssh/config`
  /// aliases sharing one (`127.0.0.1` behind different `ProxyCommand`s) shared a socket,
  /// and the first alias's master carried every dial meant for the other machine.
  ///
  /// The alias alone would lose what `%C` did get right: an edited `HostName`, `User` or
  /// `ProxyCommand` left the path unchanged, so a `ControlPersist` master kept carrying
  /// dials to the old machine for up to 12h. The name therefore leads with a fingerprint
  /// of the ssh config, and `closeStaleControlMasters` retires every socket that doesn't
  /// carry the current one. The whole name is `%C`'s 40 hex characters, so the
  /// `sun_path` budget is unchanged.
  static func controlSocketPath(
    forDestination destination: String, configFingerprint: String = sshConfigFingerprint
  ) -> String {
    let name = GraphcodeSHA256.hex(Data(destination.utf8))
      .prefix(controlSocketNameLength - configFingerprint.count)
    return "\(controlSocketDirectory.path)/\(configFingerprint)\(name)"
  }

  static let controlSocketNameLength = 40

  /// Covers the two files ssh reads by default, not what they `Include`: an edit made
  /// only in an included file still needs the master to idle out or be killed.
  static var sshConfigFingerprint: String {
    let home = FileManager.default.homeDirectoryForCurrentUser
    var bytes = Data()
    for url in [
      home.appendingPathComponent(".ssh/config"), URL(fileURLWithPath: "/etc/ssh/ssh_config"),
    ] {
      bytes.append((try? Data(contentsOf: url)) ?? Data())
      bytes.append(0)
    }
    return String(GraphcodeSHA256.hex(bytes).prefix(8))
  }

  /// Best-effort, called by the spawn sites rather than baked into `sshInvocation` so
  /// building an argv stays a pure function. A failure costs multiplexing, not the
  /// connection.
  public static func prepareControlSocketDirectory() {
    try? FileManager.default.createDirectory(
      at: controlSocketDirectory, withIntermediateDirectories: true)
    closeStaleControlMasters()
  }

  private static let staleSweepLock = NSLock()
  nonisolated(unsafe) private static var sweptConfigFingerprints: Set<String> = []

  /// Once per process and ssh config: asks each master whose socket was named under an
  /// older config — or by `%C`, before sockets were named per destination — to retire,
  /// rather than leave it (and a codespace's gh tunnel behind it) running for the rest
  /// of its `ControlPersist`. Fire-and-forget, so a dial never waits on the sweep.
  static func closeStaleControlMasters(configFingerprint: String = sshConfigFingerprint) {
    #if !os(Windows)
      let isFirstSweep = staleSweepLock.withLock {
        sweptConfigFingerprints.insert(configFingerprint).inserted
      }
      guard isFirstSweep,
        let ssh = SSHExecutableResolver.executableURL()
      else { return }
      let stale = staleControlSockets(
        in: controlSocketDirectory, configFingerprint: configFingerprint)
      for socket in stale {
        let process = Process()
        process.executableURL = ssh
        process.arguments = staleControlMasterArguments(socket: socket)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.runWithOpenSignals()
      }
    #endif
  }

  /// `-O stop`, not `-O exit`: the sweep runs for every destination on any edit to the
  /// config, and `exit` would cut every remote terminal still on an old master. `stop`
  /// (measured on OpenSSH 10.5p1) unlinks the socket so no new dial lands there, lets
  /// the sessions already on it finish, then exits — at once, if it was idle.
  static func staleControlMasterArguments(socket: String) -> [String] {
    [
      "-o", "ControlPath=\(socket.replacingOccurrences(of: "%", with: "%%"))",
      "-O", "stop", "graphcode-stale-master",
    ]
  }

  /// Only names shaped like ours: ssh's own `<socket>.<random>` temporaries, mid-bind,
  /// are not 40 characters and are never touched.
  static func staleControlSockets(in directory: URL, configFingerprint: String) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { name in
      name.count == controlSocketNameLength
        && name.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        && !name.hasPrefix(configFingerprint)
    }
    .sorted()
    .map { directory.appendingPathComponent($0).path }
  }

  /// The `sshInvocation` argv as one `/bin/sh`-safe string — every token single-quoted —
  /// for the one caller that embeds an ssh dial *inside* a local shell script rather
  /// than exec'ing it directly: the surface reconnect loop, which needs the dial as a
  /// line it can re-run.
  public func sshCommandLine(remoteCommand: String, interactive: Bool = false) -> String {
    sshInvocation(remoteCommand: remoteCommand, interactive: interactive)
      .map(Self.shellQuoted).joined(separator: " ")
  }

  /// Wraps a remote command so it resolves `PATH` the way a human's terminal would —
  /// the remote twin of `ZmxSessionLauncher.loginShellInvocation`, and `-i` is
  /// load-bearing for the same reason: the remote `~/.zshrc` is what knows where `zmx`
  /// and the agent live, and zsh reads it only when interactive.
  public func remoteLoginShellCommand(_ script: String) -> String {
    "exec zsh -l -i -c \(Self.shellQuoted(script))"
  }
}
