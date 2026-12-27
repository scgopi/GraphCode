import Darwin
import Foundation

@testable import GraphcodeKit

/// A host reached over real ssh without leaving this Mac: sshd run as this user on a port of
/// its own, with its own keys and a throwaway home, and an ssh that reads only its config.
/// `~/.ssh` and the real `~/.graphcode` are never read or written.
final class LoopbackSSH: @unchecked Sendable {
  static let isAvailable =
    FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd")
    && FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

  let directory: URL
  let location: RemoteProjectLocation
  let list: DelegatedProjects
  private let server = Process()

  var home: String { directory.path + "/h" }
  /// `location` names it through a symlink.
  var projectOnHost: String { home + "/app" }
  var hubSocket: String { home + "/.graphcode/hub.sock" }
  var hostSocket: String { home + "/.graphcode/graphcoded.sock" }
  var macSocket: String { directory.path + "/mac.sock" }
  var localSocket: String { directory.path + "/t/l.sock" }
  var ssh: String { directory.path + "/ssh" }

  init() throws {
    directory = URL(fileURLWithPath: "/tmp/gct-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let path = directory.path
    try FileManager.default.createDirectory(
      atPath: path + "/h/.graphcode", withIntermediateDirectories: true)
    // The host calls the project by the folder's real path, not by the one the Mac was given.
    try FileManager.default.createDirectory(
      atPath: path + "/h/app", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      atPath: path + "/h/link", withDestinationPath: path + "/h/app")
    let port = try Self.freePort()
    let host = directory.lastPathComponent
    location = RemoteProjectLocation(host: host, remotePath: directory.path + "/h/link")
    list = DelegatedProjects(directory: directory)
    try list.add(macName: location.projectPath)
    for key in ["host", "id"] {
      try Self.run(
        "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", "\(path)/\(key)"])
    }
    // The line number is the count of connections; `$PPID` is the sshd process of this one.
    try Self.script(
      "\(path)/session",
      """
      export HOME=\(path)/h
      echo $PPID >> \(path)/sessions
      exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"
      """)
    let key = try String(contentsOfFile: "\(path)/id.pub", encoding: .utf8)
    try "command=\"\(path)/session\" \(key)".write(
      toFile: "\(path)/authorized", atomically: true, encoding: .utf8)
    try """
    Port \(port)
    ListenAddress 127.0.0.1
    HostKey \(path)/host
    AuthorizedKeysFile \(path)/authorized
    UsePAM no
    StrictModes no
    PidFile none

    """.write(toFile: "\(path)/sshd_config", atomically: true, encoding: .utf8)
    try """
    Host \(host)
      HostName 127.0.0.1
      Port \(port)
      IdentityFile \(path)/id
      IdentitiesOnly yes
      StrictHostKeyChecking no
      UserKnownHostsFile /dev/null
      LogLevel ERROR

    """.write(toFile: "\(path)/ssh_config", atomically: true, encoding: .utf8)
    try Self.script(ssh, "exec /usr/bin/ssh -F \(path)/ssh_config \"$@\"")

    server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
    server.arguments = ["-D", "-f", "\(path)/sshd_config", "-E", "\(path)/sshd.log"]
    try server.run()
    for _ in 0..<100 {
      if (try? String(contentsOfFile: "\(path)/sshd.log", encoding: .utf8))?
        .contains("listening") == true
      {
        return
      }
      usleep(50_000)
    }
    throw POSIXError(.ETIMEDOUT)
  }

  func dial(hubID: UUID, ssh: String? = nil, daemonSocket: String? = nil) -> HostTunnelDial {
    HostTunnelDial(
      location: location, hubID: hubID, localSocket: localSocket,
      daemonSocket: daemonSocket ?? macSocket,
      ssh: ssh ?? self.ssh)
  }

  /// An ssh that gives a silent connection up after 3 seconds and not after 15. ssh takes the
  /// first value it is given for an option, and the dial's own comes later.
  func impatientSSH() throws -> String {
    let path = directory.path + "/ssh-impatient"
    try Self.script(
      path,
      "exec /usr/bin/ssh -F \(directory.path)/ssh_config -o ServerAliveInterval=1 \"$@\"")
    return path
  }

  /// Ends every connection, and lets no new one through until it is called with false.
  func cut(_ isCut: Bool) throws {
    let aside = ssh + ".aside"
    if !isCut { return try FileManager.default.moveItem(atPath: aside, toPath: ssh) }
    try FileManager.default.moveItem(atPath: ssh, toPath: aside)
    for client in clients() { kill(client, SIGKILL) }
  }

  /// The sshd process behind each connection so far, oldest first.
  var sessions: [pid_t] {
    ((try? String(contentsOfFile: directory.path + "/sessions", encoding: .utf8)) ?? "")
      .split(separator: "\n").compactMap { pid_t($0) }
  }

  /// This rig's ssh clients that are still running, whatever started them.
  func clients() -> [pid_t] {
    Self.processes(matching: "^/usr/bin/ssh -F \(directory.path)/ssh_config")
  }

  static func processes(matching pattern: String) -> [pid_t] {
    let output = (try? run("/usr/bin/pgrep", ["-f", pattern], allowFailure: true)) ?? ""
    return output.split(separator: "\n").compactMap { pid_t($0) }
  }

  func stop() {
    for session in sessions where kill(session, 0) == 0 {
      kill(session, SIGCONT)
      kill(session, SIGKILL)
    }
    if server.isRunning { kill(server.processIdentifier, SIGKILL) }
    try? FileManager.default.removeItem(at: directory)
  }

  static func inode(_ path: String) -> UInt64? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_ino : nil
  }

  static func script(_ path: String, _ body: String) throws {
    try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  @discardableResult
  static func run(
    _ executable: String, _ arguments: [String], allowFailure: Bool = false
  ) throws -> String {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard allowFailure || process.terminationStatus == 0 else { throw POSIXError(.EIO) }
    return String(decoding: data, as: UTF8.self)
  }

  private static func freePort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(descriptor, $0, size) == 0 && getsockname(descriptor, $0, &size) == 0
      }
    }
    guard named else { throw POSIXError(.EADDRNOTAVAIL) }
    return UInt16(bigEndian: address.sin_port)
  }
}

/// Greets whoever connects with its name, so a test can tell which end it reached.
final class GreetingListener: @unchecked Sendable {
  private let descriptor: Int32

  init(path: String, greeting: String) throws {
    descriptor = try Self.bound(path)
    guard listen(descriptor, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
    let listening = descriptor
    Thread.detachNewThread {
      while true {
        let client = accept(listening, nil, nil)
        guard client >= 0 else { return }
        var noSignal: Int32 = 1
        setsockopt(
          client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        _ = write(client, greeting, greeting.utf8.count)
        close(client)
      }
    }
  }

  func stop() { close(descriptor) }

  /// A socket file nobody listens on, as a crash leaves behind.
  static func leaveDeadSocket(at path: String) throws { close(try bound(path)) }

  /// What answers at `path`, or `nil` when nothing does within two seconds.
  static func greeting(at path: String) -> String? {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var limit = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(
      descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    guard withAddress(path, { connect(descriptor, $0, $1) }) == 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: 64)
    let count = read(descriptor, &bytes, bytes.count)
    return count > 0 ? String(decoding: bytes.prefix(count), as: UTF8.self) : nil
  }

  static func bound(_ path: String) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard withAddress(path, { bind(descriptor, $0, $1) }) == 0 else {
      close(descriptor)
      throw POSIXError(.EADDRINUSE)
    }
    return descriptor
  }

  private static func withAddress(
    _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
  ) -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.copyBytes(from: path.utf8.prefix(raw.count - 1))
    }
    return withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }
}

protocol HostTunnelTesting {}

extension HostTunnelTesting {
  static var quick: HostTunnel.Timing {
    HostTunnel.Timing(
      firstWait: .milliseconds(200), longestWait: .seconds(1), steadyAfter: .seconds(30),
      sshLimit: .seconds(20), codespaceLimit: .seconds(20), listCheck: .milliseconds(200),
      answerLimit: .seconds(2))
  }

  func start(_ tunnel: HostTunnel) async {
    await tunnel.start()
  }

  func isUp(_ tunnel: HostTunnel) async -> Bool {
    if case .up = await tunnel.state { return true }
    return false
  }

  func isDown(_ tunnel: HostTunnel, _ problem: HostTunnel.Problem) async -> Bool {
    if case .down(_, problem) = await tunnel.state { return true }
    return false
  }

  func settles(
    _ seconds: Int = 45, _ condition: () async throws -> Bool
  ) async rethrows -> Bool {
    for _ in 0..<(seconds * 10) {
      if try await condition() { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }
}
