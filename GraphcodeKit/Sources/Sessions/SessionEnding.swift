import Foundation

/// How a session that is gone came to its end, from the log its `zmx` holder keeps.
enum SessionEnding: Equatable {
  /// `zmx kill`, or the SIGTERM of an app that quits and of a computer that shuts down. Also
  /// the answer when there is no telling.
  case ordered
  /// The program failed, or was killed inside its session.
  case byItself
  case crashed

  static func of(_ id: UUID) async -> SessionEnding {
    let name = SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName
    let result = await ZmxSessionLauncher.SessionListing.shared.listing()
    let state = ZmxSessionLauncher.sessionTaskState(
      lsStatus: result?.status, lsOutput: result?.output ?? "", sessionName: name)
    switch state {
    case .alive, .unknown: return .ordered
    case .exited(let code): return ending(exitCode: code)
    case .absent:
      let mark = NodRuntimeLocator.stateDirectory(forNodeID: id)
        .appendingPathComponent(NodProtocol.runningFileName)
      return ending(
        log: tail(of: logFolder().appendingPathComponent("\(name).log")),
        running: try? String(contentsOf: mark, encoding: .utf8))
    }
  }

  static func ending(exitCode: Int?) -> SessionEnding {
    switch exitCode {
    case nil, 0, 129, 130, 143: .ordered
    case .some(let code) where code > 128: .crashed
    default: .byItself
    }
  }

  /// The holder writes "kill received" for every death, so that line tells nothing. Nor does it
  /// know how the program ended: Nod leaves its process number in `running` when it crashed.
  static func ending(log: String, running: String? = nil) -> SessionEnding {
    let lines = log.split(separator: "\n")
    guard let spawned = lines.lastIndex(where: { $0.contains("pty spawned") }) else {
      return .ordered
    }
    let life = lines[spawned...]
    if life.contains(where: { $0.contains("SIGTERM received") }) { return .ordered }
    if life.contains(where: { $0.contains("shell exited") }) {
      let program = lines[spawned].split(separator: " ").first { $0.hasPrefix("pid=") }
      return running.map { "pid=\($0)" } == program.map(String.init) && running != nil
        ? .byItself : .ordered
    }
    return life.contains { $0.contains("shutdown") || $0.contains("shutting down") }
      ? .ordered : .crashed
  }

  /// Where `zmx` itself looks (`logDir` in its main.zig).
  static func logFolder(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> URL {
    if let folder = environment["ZMX_DIR"] {
      return URL(fileURLWithPath: folder).appendingPathComponent("logs")
    }
    let state =
      environment["XDG_STATE_HOME"].map { URL(fileURLWithPath: $0) }
      ?? URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory())
      .appendingPathComponent(".local/state")
    return state.appendingPathComponent("zmx/logs")
  }

  private static func tail(of file: URL, bytes: UInt64 = 1 << 20) -> String {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
    return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
  }
}
