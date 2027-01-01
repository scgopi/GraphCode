import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// One event out of a running PTY-backed process: either a chunk of raw output, or a
/// terminal lifecycle transition. See docs/04-cli-backends.md.
public enum PTYSessionEvent: Sendable, Equatable {
  case output(String)
  case terminated(succeeded: Bool)
}

/// A CLI process attached to a real PTY — the shared primitive both the app's
/// interactive `CLISessionClient` and `graphcoded`'s headless time-based launches use
/// to spawn `claude`. Extracted from Phase 1's `CLISessionClient` so both sides launch
/// processes the exact same way instead of maintaining two copies of `openpty`
/// bookkeeping.
///
/// **Interim implementation** (unchanged from Phase 1's rationale): this spawns the
/// process directly via `Process`, not through `zmx` — so a session doesn't survive
/// its owning process (`graphcode.app` or `graphcoded`) restarting. `graphcoded` itself
/// *does* survive app restarts, which is what Phase 3 actually needs; true
/// session-survives-a-crash persistence is still the deferred zmx swap-in from
/// docs/07-roadmap.md.
public final class PTYProcessSession: @unchecked Sendable {
  public let id = UUID()
  public let events: AsyncStream<PTYSessionEvent>

  private let process: Process
  private let master: DescriptorReader
  private let eventContinuation: AsyncStream<PTYSessionEvent>.Continuation

  public enum SessionError: Error, Equatable, LocalizedError {
    case failedToOpenPTY
    case missingShell(String)

    public var errorDescription: String? {
      switch self {
      case .failedToOpenPTY:
        return "Failed to open a pseudo-terminal."
      case .missingShell(let message):
        return message
      }
    }
  }

  public convenience init(
    executable: String? = nil,
    arguments: [String] = ["-l", "-c", "exec claude"],
    workingDirectory: String? = nil,
    extraEnvironment: [String: String] = [:]
  ) throws {
    try self.init(
      executable: executable,
      arguments: arguments,
      workingDirectory: workingDirectory,
      extraEnvironment: extraEnvironment,
      beforeStartingReader: nil)
  }

  init(
    executable: String? = nil,
    arguments: [String] = ["-l", "-c", "exec claude"],
    workingDirectory: String? = nil,
    extraEnvironment: [String: String] = [:],
    beforeStartingReader: (() -> Void)?
  ) throws {
    let resolvedExecutable: String
    if let executable {
      resolvedExecutable = executable
    } else if RemoteDaemons.isServing {
      do {
        resolvedExecutable = try ZshLocator.requireExecutablePath()
      } catch {
        throw SessionError.missingShell(error.localizedDescription)
      }
    } else {
      resolvedExecutable = ZshLocator.defaultPath
    }

    var master: Int32 = 0
    var slave: Int32 = 0
    // Portable as-is: Glibc's module includes pty.h, and glibc ≥ 2.34 ships openpty
    // in libc proper, so no libutil link is needed on Linux. The POSIX pt* trio is
    // not an option — stdlib.h's feature-macro guards keep it out of Swift's Glibc.
    guard openpty(&master, &slave, nil, nil, nil) == 0 else {
      throw SessionError.failedToOpenPTY
    }
    _ = fcntl(master, F_SETFD, FD_CLOEXEC)
    if slave > 2 { _ = fcntl(slave, F_SETFD, FD_CLOEXEC) }

    // Keep the slave open until the master has been drained and closed: on macOS, the last
    // close of the slave waits ~600 ms in the kernel for a master read and then discards unread
    // output. Closing the master first avoids that wait even when unread bytes remain.
    let reader = DescriptorReader(owning: master, companion: slave)
    let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
    self.master = reader

    let process = Process()
    process.executableURL = URL(fileURLWithPath: resolvedExecutable)
    process.arguments = arguments
    if let workingDirectory {
      process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
    }
    process.standardInput = slaveHandle
    process.standardOutput = slaveHandle
    process.standardError = slaveHandle
    var environment = ProcessInfo.processInfo.environment
    // Belt and braces: the app and the daemon each scrub these at startup, but a
    // GraphcodeKit client that doesn't must still not leak them into a backend.
    for key in environment.keys where AgentEnvironment.isInheritedAgentIdentity(key) {
      environment.removeValue(forKey: key)
    }
    environment["TERM"] = "xterm-256color"
    // launchd supplies no locale. Set it before zmx starts its input-reading shell;
    // setting it in the typed backend command is too late to prevent Meta-key edits.
    if environment["LANG", default: ""].isEmpty {
      #if canImport(Darwin)
        environment["LANG"] = "en_US.UTF-8"
      #else
        environment["LANG"] = "C.UTF-8"
      #endif
    }
    for (key, value) in extraEnvironment {
      environment[key] = value
    }
    process.environment = environment
    self.process = process

    let (stream, continuation) = AsyncStream<PTYSessionEvent>.makeStream()
    self.events = stream
    self.eventContinuation = continuation

    // Foundation on Linux looks for the handler once, when the child ends, and a short child
    // ends before `run()` returns. So it is set first, and waits until the slave is closed and
    // the reader is in place.
    let isSetUp = DispatchSemaphore(value: 0)
    process.terminationHandler = { [weak reader] process in
      isSetUp.wait()
      guard let reader else { return }
      // A process that writes and exits at once usually beats the reader to the finish line,
      // and what is still in the PTY buffer belongs to the output: without it every fast
      // metric script (`echo 7; exit`) read as "printed no number". Never a wait for the end,
      // which a grandchild that inherited the slave could hold back forever.
      reader.finish()
      continuation.yield(.terminated(succeeded: process.terminationStatus == 0))
      continuation.finish()
    }

    do {
      try process.runWithOpenSignals()
    } catch {
      process.terminationHandler = nil
      reader.stop()
      continuation.finish()
      throw error
    }

    beforeStartingReader?()
    reader.start { data in
      if let text = String(data: data, encoding: .utf8) { continuation.yield(.output(text)) }
    }
    isSetUp.signal()
  }

  /// Leaves the termination handler alone: Foundation on Linux may be reading it on its own
  /// thread at this moment, and clearing it then crashes the process.
  deinit {
    master.stop()
    if process.isRunning { process.terminate() }
    eventContinuation.finish()
  }

  public func sendInput(_ text: String) {
    guard let data = text.data(using: .utf8) else { return }
    master.write(data)
  }

  public func terminate() {
    master.stop()
    if process.isRunning {
      process.terminate()
      let processID = process.processIdentifier
      DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak process] in
        guard process?.isRunning == true else { return }
        _ = kill(processID, SIGKILL)
      }
    }
  }

  /// Runs the process to completion headlessly (no live interaction) — what
  /// `graphcoded` uses for a time-based node's trigger, where there's no human present
  /// to read output or type input. Returns once `.terminated` arrives.
  public func waitUntilFinished() async -> Bool {
    await waitCollectingOutput().succeeded
  }

  /// Same, but keeps what the process printed. Needed for the `zmx` queries whose
  /// *answer* is on stdout rather than in the exit status — reading a session's presence
  /// label, for one.
  public func waitCollectingOutput() async -> (succeeded: Bool, output: String) {
    let (status, output) = await waitForExit()
    return (status == 0, output)
  }

  /// Same, with the exit status. `nil` when there is none: a signal ended the process, or
  /// the waiting task was cancelled.
  public func waitForExit() async -> (status: Int32?, output: String) {
    var hasEnded = false
    var output = ""
    for await event in events {
      switch event {
      case .output(let chunk):
        output += chunk
      case .terminated:
        hasEnded = true
      }
    }
    guard hasEnded, process.terminationReason == .exit else { return (nil, output) }
    return (process.terminationStatus, output)
  }
}
