import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

#if !os(Windows)
  /// Asks this machine's running daemon, and starts it once when it does not run: a daemon that
  /// crashed must not make a project impossible to take back.
  struct HostDaemonCaller: HandoverCallRunner.Daemon {
    /// The rest is for the script, which waits for the daemon to be healthy.
    static let leastAfterRestart: TimeInterval = 5

    var socket = DaemonSocketPath.url
    /// Whether no process of our daemon is there. Unknown counts as no.
    var isDown: @Sendable (_ limit: Duration) async -> Bool = {
      guard let answer = await HostSetupScript.runHere(["status"], limit: $0), answer.isDone
      else { return false }
      return answer["daemon_pid"] == nil
    }
    var restart: @Sendable (_ limit: Duration) async -> String? = {
      guard let answer = await HostSetupScript.runHere(["restart"], limit: $0) else {
        return "it could not be started in time"
      }
      return answer.isDone ? nil : (answer["detail"] ?? answer["error"] ?? "it did not start")
    }

    func freeze(_ project: String, limit: TimeInterval) throws { try ask(.freeze, project, limit) }
    func thaw(_ project: String, limit: TimeInterval) throws { try ask(.thaw, project, limit) }
    func start(_ project: String, limit: TimeInterval) throws { try ask(.start, project, limit) }
    func letGo(_ project: String, limit: TimeInterval) throws { try ask(.letGo, project, limit) }
    func delivered(_ project: String, limit: TimeInterval) throws {
      try ask(.delivered, project, limit)
    }

    private enum Outcome: Sendable {
      case done
      case refused(String)
      /// Nobody accepts.
      case notRunning
      /// It accepted, and closed the connection without an answer.
      case dropped
      case silent
    }

    private final class Answer: @unchecked Sendable {
      var outcome = Outcome.silent
    }

    /// Blocks: the process this runs in exists for this one call.
    private func ask(
      _ action: HostHandoverCommand.Action, _ project: String, _ limit: TimeInterval
    ) throws {
      let answer = Answer()
      let isDone = DispatchSemaphore(value: 0)
      Task.detached {
        answer.outcome = await askAndRestart(action, project, .now + .seconds(limit))
        isDone.signal()
      }
      isDone.wait()
      switch answer.outcome {
      case .done: return
      case .refused(let reason): throw HandoverFailure.refused(reason)
      case .dropped:
        throw HandoverFailure.unreachable(
          "GraphCode's daemon on the host runs, but it closed the connection twice.")
      case .notRunning, .silent:
        throw HandoverFailure.unreachable("GraphCode's daemon on the host did not answer in time.")
      }
    }

    private func askAndRestart(
      _ action: HostHandoverCommand.Action, _ project: String,
      _ deadline: ContinuousClock.Instant
    ) async -> Outcome {
      var first = await askOnce(action, project, deadline)
      if case .dropped = first {
        // One lost connection says little about a daemon that other projects work with.
        try? await Task.sleep(for: .milliseconds(500))
        first = await askOnce(action, project, deadline)
      }
      switch first {
      case .notRunning: break
      case .dropped:
        guard await isDown(min(ContinuousClock.now.duration(to: deadline), .seconds(20))) else {
          return .dropped
        }
      case .done, .refused, .silent: return first
      }
      let left = ContinuousClock.now.duration(to: deadline) - .seconds(Self.leastAfterRestart)
      guard left > .zero else { return .silent }
      if let reason = await restart(left) {
        return .refused("GraphCode's daemon on the host is not running: \(reason).")
      }
      let second = await askOnce(action, project, deadline)
      switch second {
      case .notRunning, .dropped: break
      case .done, .refused, .silent: return second
      }
      return .refused("GraphCode's daemon on the host stopped again after it was started.")
    }

    private func askOnce(
      _ action: HostHandoverCommand.Action, _ project: String,
      _ deadline: ContinuousClock.Instant
    ) async -> Outcome {
      guard let connection = try? HostLinkConnection(socket: socket) else { return .notRunning }
      defer { connection.close() }
      let id = UUID()
      let answer = await withDeadline(max(deadline - .now, .zero)) { () -> Outcome in
        guard
          let hello = (try? await HostLinkWire.greet(connection, clientID: UUID())) ?? nil
        else { return .dropped }
        if let objection = HostLinkWire.objection(to: hello, from: "the host") {
          return .refused(objection)
        }
        let left = deadline - .now
        guard
          let frame = try? JSONEncoder().encode(
            DaemonWireEnvelope.request(
              id: id,
              command: .hostHandover(
                HostHandoverCommand(
                  action: action, projectPath: project, limit: left.inSeconds))))
        else { return .silent }
        connection.send(frame) { sent in if !sent { connection.close() } }
        while let data = try? await connection.receive() {
          guard let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data),
            let answer = HostLinkWire.answer(in: envelope, from: "the host"), answer.id == id
          else { continue }
          switch answer.result {
          case .success: return .done
          case .failure(HostLink.LinkError.refused(let reason)),
            .failure(HostLink.LinkError.refusedForGood(let reason)):
            return .refused(reason)
          case .failure(let error): return .refused("\(error)")
          }
        }
        // It died with the request. All of them can be repeated.
        return .dropped
      }
      return answer ?? .silent
    }
  }

  extension HandoverCallRunner {
    /// The whole of `graphcode handover-call`. Everything arrives on stdin: a command line can be
    /// read by anybody on the machine.
    public static func answerStandardInput() -> Never {
      let started = Date()
      ChildSignals.ignoreHere(SIGPIPE)
      // A connection that drops must not stop a step half way.
      ChildSignals.ignoreHere(SIGHUP)
      var input = Data()
      while input.count <= HandoverCall.mostHeaderBytes + HandoverCall.mostBodyBytes {
        guard let more = try? FileHandle.standardInput.read(upToCount: 1 << 20), !more.isEmpty
        else { break }
        input.append(more)
      }
      let runner = HandoverCallRunner(
        supportDirectory: SupportDirectory.url, daemon: HostDaemonCaller(),
        expire: { _exit(124) })
      try? FileHandle.standardOutput.write(contentsOf: runner.answer(input, started: started))
      exit(0)
    }
  }
#endif
