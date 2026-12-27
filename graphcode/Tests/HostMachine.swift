import Foundation

@testable import GraphcodeKit

/// Stands for ssh to a Linux host: does on the rig's throwaway home what `HostSetupScript` does
/// there, and answers `handover-call` with the code that runs on a host. The link between the
/// daemons still goes over the rig's real ssh.
final class HostMachine: ProcessRunner, @unchecked Sendable {
  let support: URL
  private let project: String
  private let startDaemon: @Sendable () throws -> HostDaemon
  private let lock = NSRecursiveLock()
  private var state: [String: String] = [:]
  private var running: HostDaemon?
  private var log: [String] = []
  private var offline = false
  private var held: String?
  private var refusals: [String: [String]] = [:]
  private let gate = DispatchSemaphore(value: 0)

  init(_ rig: LoopbackSSH, startDaemon: @escaping @Sendable () throws -> HostDaemon) {
    support = URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
    project = ProjectOwnership.realPath(rig.projectOnHost) ?? rig.projectOnHost
    self.startDaemon = startDaemon
  }

  var daemon: HostDaemon? { lock.withLock { running } }
  func runs(_ daemon: HostDaemon) { lock.withLock { running = daemon } }
  var healthy: String? { lock.withLock { state["healthy"] } }
  var steps: [String] { lock.withLock { log } }
  func setOffline(_ isOffline: Bool) { lock.withLock { offline = isOffline } }
  /// The next call of this name waits before its work until `letOn`.
  func hold(_ name: String) { lock.withLock { held = name } }
  func letOn() { gate.signal() }

  /// The next calls of this setup step fail with these codes, one each.
  func refuse(_ step: String, _ codes: String...) { lock.withLock { refusals[step] = codes } }

  private func note(_ name: String) {
    let waits = lock.withLock {
      log.append(name)
      defer { if held == name { held = nil } }
      return held == name
    }
    if waits { gate.wait() }
  }

  func put(_ key: String, _ value: String?) { lock.withLock { state[key] = value } }

  func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
    let command = request.arguments.last ?? ""
    let input = request.standardInput ?? Data()
    // A thread of its own: on a host each call is a process, and it blocks.
    return try await onThread { [self] in
      if lock.withLock({ offline }) {
        return ProcessResult(
          exitCode: 255, standardOutput: Data(), standardError: Data("no route to host".utf8))
      }
      guard command.contains("handover-call") else {
        let step = command.components(separatedBy: " graphcode-host-setup ").last ?? ""
        return try setup(
          step.split(separator: " ").map { $0.replacingOccurrences(of: "'", with: "") })
      }
      let isThere = lock.withLock {
        state[command.contains("s/^installed=") ? "installed" : "healthy"] != nil
      }
      guard isThere else { return Self.result("", HandoverOnHost.absentCode) }
      let name = (try? JSONDecoder().decode(HandoverCall.self, from: input.prefix { $0 != 10 }))?
        .name.rawValue
      note("call \(name ?? "?")")
      let runner = HandoverCallRunner(
        supportDirectory: support,
        daemon: HostDaemonCaller(
          socket: support.appendingPathComponent("graphcoded.sock"), isDown: { _ in false },
          restart: { _ in "the test does not restart it" }), expire: {})
      return ProcessResult(
        exitCode: 0, standardOutput: runner.answer(input, started: Date()), standardError: Data())
    }
  }

  private func onThread(
    _ body: @escaping @Sendable () throws -> ProcessResult
  ) async throws -> ProcessResult {
    try await withCheckedThrowingContinuation { continuation in
      Thread.detachNewThread { continuation.resume(with: Result(catching: body)) }
    }
  }

  private static func result(_ text: String, _ code: Int32 = 0) -> ProcessResult {
    ProcessResult(exitCode: code, standardOutput: Data(text.utf8), standardError: Data())
  }

  private func setup(_ words: [String]) throws -> ProcessResult {
    note(words[0])
    return try lock.withLock {
      if let code = refusals[words[0]]?.first {
        refusals[words[0]]?.removeFirst()
        return refused(code)
      }
      switch words[0] {
      case "check":
        return said(
          [
            "system": "Linux", "machine": "aarch64", "glibc": "2.39", "free_kb": "9000000",
            "writable": "yes", "systemd": "yes", "linger": "yes",
          ].merging(status) { $1 })
      case "status": return said(status)
      case "receive":
        state["installed"] = words[1]
        return said(["received": "new"])
      case "start":
        if words.count > 3, words[3] != state["healthy"] { return refused("version-changed") }
        try Data().write(to: RemoteDaemons.hostMark(in: support))
        running?.stop()
        running = try startDaemon()
        state["healthy"] = words[1]
        state["service"] = "systemd"
        return said(status)
      case "remove":
        if try owner()?.owner == .host { return refused("still-owns") }
        running?.stop()
        running = nil
        state = [:]
        // It may be there without ever having been started.
        try? FileManager.default.removeItem(at: RemoteDaemons.hostMark(in: support))
        return said(["removed": "yes"])
      case "owner": return said(try record())
      case "own", "raise":
        guard let number = Int(words[3]) else { return refused("bad-request") }
        let now = try owner()
        if now?.attempt?.uuidString != words[4] || now?.number != number + 1 {
          guard now?.number ?? 0 == number, words[0] == "own" || now?.owner.rawValue == words[2]
          else { return refused("owner-changed", try record()) }
          try write(words[2], number + 1, words[4])
        }
        return said(try record())
      case "outbox", "outbox-taken":
        if running != nil { return refused("daemon-runs") }
        return try LeftOutbox(support).answer(words)
      case "unrecord":
        try FileManager.default.removeItem(at: file)
        return said(try record())
      default: return refused("bad-request")
      }
    }
  }

  private var status: [String: String] {
    running == nil ? state : state.merging(["daemon_pid": "1", "marked": "yes"]) { $1 }
  }

  private func said(_ values: [String: String]) -> ProcessResult {
    Self.result(
      values.merging(["done": "yes"]) { $1 }.map { "gc:\($0)=\($1)\n" }.sorted().joined())
  }

  private func refused(_ code: String, _ values: [String: String] = [:]) -> ProcessResult {
    Self.result(
      values.merging(["error": code]) { $1 }.map { "gc:\($0)=\($1)\n" }.sorted().joined(), 1)
  }

  // MARK: - The record

  private var file: URL {
    ProjectOwnership.directory(in: support)
      .appendingPathComponent(ProjectOwnership.fileName(forRealPath: project))
  }

  func owner() throws -> ProjectOwnership? {
    guard var record = try ProjectOwnership.read(path: project, in: support) else { return nil }
    let text = try String(contentsOf: file, encoding: .utf8)
    record.attempt = UUID(uuidString: String(text.dropFirst(7).prefix(36)))
    return record
  }

  func startOwnership(secondsAgo: TimeInterval) throws {
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: file.path)
  }

  private func record() throws -> [String: String] {
    guard let record = try owner() else {
      return ["number": "0", "owner": "none", "path": project]
    }
    return [
      "number": String(record.number), "owner": record.owner.rawValue, "path": project,
      "by": record.attempt?.uuidString ?? "",
    ]
  }

  private func write(_ owner: String, _ number: Int, _ attempt: String) throws {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let line =
      #"{"by":"\#(attempt)","number":\#(number),"owner":"\#(owner)","path":"\#(project)"}"#
    try Data((line + "\n").utf8).write(to: file, options: .atomic)
  }
}
