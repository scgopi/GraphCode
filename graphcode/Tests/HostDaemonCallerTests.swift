import Foundation
import Testing

@testable import GraphcodeKit

/// The process of one call and the host's daemon, over a real socket.
@Suite(.timeLimit(.minutes(1)))
struct HostDaemonCallerTests: HostLinkTesting {
  private struct Host {
    let support = URL(fileURLWithPath: "/tmp/gch-\(UUID().uuidString.prefix(6))")
    let project: String
    var socket: URL { support.appendingPathComponent("d.sock") }

    init() throws {
      let folder = support.appendingPathComponent("app")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      project = ProjectRegistry.canonicalize(folder.path)
      try Data().write(to: RemoteDaemons.hostMark(in: support))
      ProjectPersistence(baseDirectory: support).saveGraph(
        LoopGraph(project: ProjectRef(path: project, name: "app")))
      let path = try #require(ProjectOwnership.realPath(project))
      let directory = ProjectOwnership.directory(in: support)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(
        (#"{"by":"0F0F0F0F-0000-4000-8000-000000000001","number":2,"owner":"host","path":"\#(path)"}"#
          + "\n").utf8
      ).write(to: directory.appendingPathComponent(ProjectOwnership.fileName(forRealPath: path)))
    }

    func daemon(dropping: Int = 0) throws -> HostDaemon {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: { _, _ in }, restoreRebootedSessions: nil,
        terminateSession: { _, _ in }, restartSession: nil, evaluatePredicate: { _ in false },
        checkPredicate: nil, deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil,
        readUsage: nil, readGoalVerdict: nil, readActivity: nil, readSummary: nil,
        readSessionTitle: nil, readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil,
        sessionLiveness: nil, composeBoard: nil,
        startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      return try HostDaemon(
        at: socket.path, registry: registry, isServing: true, dropping: dropping)
    }

    func remove() { try? FileManager.default.removeItem(at: support) }
  }

  private final class Started: @unchecked Sendable { var daemon: HostDaemon? }

  private func call(_ name: HandoverCall.Name, _ step: Int, _ host: Host) throws -> Data {
    try HandoverCall(
      name: name, id: UUID(), position: .init(round: 0, step: step), project: host.project,
      limit: 60
    ).encoded()
  }

  private func answer(
    _ name: HandoverCall.Name, _ host: Host, isDown: Bool = false,
    restart: @escaping @Sendable (Duration) async -> String?
  ) async throws -> HandoverAnswer {
    let input = try call(name, 1, host)
    return try await Task.detached {
      let runner = HandoverCallRunner(
        supportDirectory: host.support,
        daemon: HostDaemonCaller(
          socket: host.socket, isDown: { _ in isDown }, restart: restart), expire: {})
      return try #require(HandoverAnswer.read(runner.answer(input, started: Date()))).answer
    }.value
  }

  @Test
  func theDaemonDoesWhatACallAsks() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      let host = try Host()
      defer { host.remove() }
      let daemon = try host.daemon()
      defer { daemon.stop() }
      let restart: @Sendable (Duration) async -> String? = { _ in
        Issue.record("a running daemon was restarted")
        return nil
      }
      #expect(try await answer(.start, host, restart: restart) == HandoverAnswer())
      #expect(
        ProjectPersistence(baseDirectory: host.support).loadOpenProjects() == [host.project])
      let refused = try await answer(.letGo, host, restart: restart)
      #expect(refused.reason?.contains("still owns") == true)
    }
  }

  @Test
  func aDaemonThatIsDownIsStartedOnceAndAskedAgain() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      let host = try Host()
      defer { host.remove() }
      let restarts = Counter()
      let started = Started()
      let first = try await answer(.freeze, host) { limit in
        restarts.add()
        #expect(limit < .seconds(30))
        started.daemon = try? host.daemon()
        return nil
      }
      #expect(first == HandoverAnswer())
      #expect(HandoverFreezes(supportDirectory: host.support).isFrozen(host.project))
      started.daemon?.stop()
      let second = try await answer(.thaw, host) { _ in
        restarts.add()
        return "no space left"
      }
      #expect(second.reason?.contains("no space left") == true)
      #expect(restarts.value == 2)
    }
  }

  @Test
  func aDaemonThatDropsOneConnectionIsAskedAgainAndNotReplaced() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      let host = try Host()
      defer { host.remove() }
      let daemon = try host.daemon(dropping: 1)
      defer { daemon.stop() }
      let answered = try await answer(.start, host, isDown: true) { _ in
        Issue.record("a daemon that lives was restarted")
        return nil
      }
      #expect(answered == HandoverAnswer())
      #expect(daemon.connections.value == 2)
    }
  }

  @Test
  func aDaemonThatDropsEveryConnectionIsReplacedOnlyWhenItIsDown() async throws {
    let host = try Host()
    defer { host.remove() }
    let daemon = try host.daemon(dropping: .max)
    defer { daemon.stop() }
    let restarts = Counter()
    let restart: @Sendable (Duration) async -> String? = { _ in
      restarts.add()
      return "no space left"
    }
    let alive = try await answer(.start, host, restart: restart)
    #expect(alive.refusal == .busy)
    #expect(alive.reason?.contains("runs, but") == true)
    #expect(restarts.value == 0)
    #expect(try await answer(.start, host, isDown: true, restart: restart).refusal == .failed)
    #expect(restarts.value == 1)
  }

  @Test
  func aDaemonThatCannotBeStartedIsNamedInWords() async throws {
    let host = try Host()
    defer { host.remove() }
    let restarts = Counter()
    let failed = try await answer(.start, host) { _ in
      restarts.add()
      return "no space left"
    }
    #expect(failed.refusal == .failed)
    #expect(failed.reason == "GraphCode's daemon on the host is not running: no space left.")
    let again = try await answer(.start, host) { _ in
      restarts.add()
      return nil
    }
    #expect(again.reason?.contains("stopped again") == true)
    #expect(restarts.value == 2)
  }
}
