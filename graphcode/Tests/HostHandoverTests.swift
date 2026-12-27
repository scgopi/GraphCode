import Foundation
import Testing

@testable import GraphcodeKit

/// The host's running daemon during a handover: what `HandoverCallRunner` asks of it, and what
/// it does by itself.
@Suite(.timeLimit(.minutes(1)))
struct HostHandoverTests: HostLinkTesting {
  struct Host {
    let root = URL(fileURLWithPath: "/tmp/gc-host-\(UUID().uuidString.prefix(8))")
    let project: String
    let node = LoopNode(title: "Runs", loopType: .goalBased, state: .running)
    let launches = Counter()
    private(set) var support: URL
    var freezes: HandoverFreezes { HandoverFreezes(supportDirectory: support) }
    var persistence: ProjectPersistence { ProjectPersistence(baseDirectory: support) }

    init() throws {
      let folder = root.appendingPathComponent("app")
      support = root.appendingPathComponent("s")
      for directory in [support, folder] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      try Data().write(to: RemoteDaemons.hostMark(in: support))
      project = ProjectRegistry.canonicalize(folder.path)
      persistence.saveGraph(
        LoopGraph(project: ProjectRef(path: project, name: "app"), nodes: [node]))
    }

    func own(_ owner: String, _ number: Int) throws {
      let path = try #require(ProjectOwnership.realPath(project))
      let directory = ProjectOwnership.directory(in: support)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(
        (#"{"by":"0F0F0F0F-0000-4000-8000-000000000001","number":\#(number),"#
          + #""owner":"\#(owner)","path":"\#(path)"}"# + "\n").utf8
      ).write(to: directory.appendingPathComponent(ProjectOwnership.fileName(forRealPath: path)))
    }

    var number: Int? { try? ProjectOwnership.read(path: project, in: support)?.number }

    func registry() async -> ProjectRegistry {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: { _, _ in launches.add() },
        restoreRebootedSessions: nil, terminateSession: { _, _ in launches.add() },
        restartSession: nil, evaluatePredicate: { _ in false }, checkPredicate: nil,
        deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil, readUsage: nil,
        readGoalVerdict: nil, readActivity: nil, readSummary: nil, readSessionTitle: nil,
        readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil, sessionLiveness: nil,
        composeBoard: nil, startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      await registry.setRecoveryHooks(recover: { _, _, _ in .settled }, observe: { _ in [:] })
      return registry
    }

    /// The disk as a daemon that is killed now leaves it. In a test that daemon lives on, and
    /// what it still writes must not land on top of what the next one does: it finds its
    /// directory gone.
    func killed() throws -> Host {
      var next = self
      next.support = root.appendingPathComponent("s-\(UUID().uuidString.prefix(8))")
      try FileManager.default.moveItem(at: support, to: next.support)
      return next
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private func serving(_ body: (Host) async throws -> Void) async throws {
    let host = try Host()
    defer { host.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) { try await body(host) }
  }

  private func client(
    _ registry: ProjectRegistry, _ mode: DaemonProtocolMode = .v2(version: 2)
  ) async -> UUID {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window, mode: mode)
    return window.id
  }

  private func ask(
    _ registry: ProjectRegistry, _ action: HostHandoverCommand.Action, _ host: Host, _ id: UUID
  ) async -> ProjectRegistryCommandResult? {
    await registry.apply(
      .hostHandover(.init(action: action, projectPath: host.project, limit: 5)), connectionID: id)
  }

  @Test
  func aProjectIsStartedFrozenAndThawed() async throws {
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      let id = await client(registry)
      for _ in 0..<2 { #expect(await ask(registry, .start, host, id)?.succeeded == true) }
      #expect(host.persistence.loadOpenProjects() == [host.project])
      #expect(await settles { host.launches.value == 1 })

      #expect(await ask(registry, .freeze, host, id)?.succeeded == true)
      let held = await registry.apply(create(UUID(), in: host.project), connectionID: id)
      #expect(held?.succeeded == false)
      #expect(await ask(registry, .thaw, host, id)?.succeeded == true)
      _ = await registry.apply(.openProject(path: host.project), connectionID: id)
      let late = await registry.apply(create(UUID(), in: host.project), connectionID: id)
      #expect(late?.succeeded == true)
    }
  }

  @Test
  func onlyAHostTakesThemAndOnlyOverTheNewProtocol() async throws {
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      let old = await client(registry, .v1)
      #expect(
        await ask(registry, .start, host, old)?.error
          == DaemonWireProtocol.unrecognizedCommandMessage)
      try FileManager.default.removeItem(at: RemoteDaemons.hostMark(in: host.support))
      let new = await client(registry)
      #expect(
        await ask(registry, .freeze, host, new)?.error
          == DaemonWireProtocol.unrecognizedCommandMessage)
      #expect(host.persistence.loadOpenProjects().isEmpty)
    }
  }

  @Test
  func aProjectOfTheMacIsNotStartedAndOneOfTheHostNotLetGo() async throws {
    try await serving { host in
      let registry = await host.registry()
      let id = await client(registry)
      #expect(await ask(registry, .start, host, id)?.succeeded == false)
      try host.own("mac", 1)
      #expect(await ask(registry, .start, host, id)?.succeeded == false)
      #expect(host.persistence.loadOpenProjects().isEmpty)
      try host.own("host", 2)
      #expect(await ask(registry, .start, host, id)?.succeeded == true)
      #expect(await ask(registry, .letGo, host, id)?.succeeded == false)
      #expect(host.persistence.loadOpenProjects() == [host.project])
    }
  }

  /// What the host held is on its own disk for the Mac before the project is forgotten.
  @Test
  func lettingGoForgetsTheProjectAndLosesNoMessage() async throws {
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      let id = await client(registry)
      let name = "ssh://box/srv/app"
      let other = ProjectNamePair(macName: "ssh://box/srv/other", hostName: "/srv/other")
      _ = await registry.apply(
        .nameProjects([ProjectNamePair(macName: name, hostName: host.project), other]),
        connectionID: id)
      _ = await ask(registry, .start, host, id)
      _ = await registry.apply(.openProject(path: host.project), connectionID: id)
      #expect(await ask(registry, .freeze, host, id)?.succeeded == true)
      let sent = await registry.apply(
        .graphCommand(
          projectPath: host.project,
          command: .messageNode(host.node.id, text: "held", from: nil, followUp: nil)),
        connectionID: id)
      #expect(sent?.error == nil)

      try host.own("mac", 3)
      for _ in 0..<2 { #expect(await ask(registry, .letGo, host, id)?.succeeded == true) }
      let outbox = try RelayOutbox(
        host: HubRelay.peer, directory: host.support.appendingPathComponent("relay"))
      let waiting = await outbox.waiting
      #expect(waiting.map(\.projectPath) == [name])
      if case .messageNode(let node, let text, _, _)? = waiting.first?.command {
        #expect(node == host.node.id && text == "held")
      } else {
        Issue.record("the message is not waiting for the Mac")
      }
      #expect(host.persistence.loadOpenProjects().isEmpty)
      #expect(host.persistence.loadRecentProjects().isEmpty)
      #expect(HubNames(directory: host.support).names.pairs == [other])
      let refused = await registry.apply(.openProject(path: host.project), connectionID: id)
      #expect(refused?.succeeded == false)
      #expect(host.persistence.loadGraph(path: host.project)?.nodes.map(\.id) == [host.node.id])
    }
  }

  @Test
  func theMacIsGivenUpOnlyAfterItsTimeAndOnlyIfItHasNotWon() async throws {
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      let id = await client(registry)
      _ = await ask(registry, .start, host, id)
      let raised = Counter()
      let wins = Counter()
      await registry.setRaiseNumber { _, number in
        raised.add()
        guard number == 2, wins.value > 0 else { return false }
        return (try? host.own("host", 3)) != nil
      }
      let attempt = UUID()
      try host.freezes.freeze(host.project, attempt: attempt)
      _ = await ask(registry, .freeze, host, id)
      let start = ContinuousClock.now
      let limit = HandoverThawClock.limit
      await registry.followHandovers(now: start)
      await registry.followHandovers(now: start + limit - .seconds(1))
      #expect(raised.value == 0)
      _ = try host.freezes.renew(host.project, attempt: attempt)
      await registry.followHandovers(now: start + limit)
      #expect(raised.value == 0)

      await registry.followHandovers(now: start + limit * 2)
      #expect(raised.value == 1)
      #expect(host.freezes.isFrozen(host.project))
      wins.add()
      await registry.followHandovers(now: start + limit * 3)
      #expect(host.number == 3)
      #expect(!host.freezes.isFrozen(host.project))
      _ = await registry.apply(.openProject(path: host.project), connectionID: id)
      #expect(
        await settles {
          await registry.apply(create(UUID(), in: host.project), connectionID: id)?.succeeded
            == true
        })
    }
  }

  /// A call that is under way is a sign of life, and the clock may not wait for its lock.
  @Test
  func theClockLeavesTheProjectAloneDuringACallAndAfterTheMacHasWon() async throws {
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      let raised = Counter()
      await registry.setRaiseNumber { _, _ in
        raised.add()
        return true
      }
      try host.freezes.freeze(host.project, attempt: UUID())
      let start = ContinuousClock.now
      await registry.followHandovers(now: start)
      let isHolding = DispatchSemaphore(value: 0)
      let marks = HandoverMarks(supportDirectory: host.support)
      let call = Task.detached {
        try marks.perform(
          UUID(), at: .init(round: 0, step: 0), started: Date(), limit: 60, expire: {}
        ) {
          isHolding.signal()
          Thread.sleep(forTimeInterval: 1)
        }
      }
      await Task.detached { isHolding.wait() }.value
      await registry.followHandovers(now: start + HandoverThawClock.limit)
      #expect(raised.value == 0)
      try await call.value
      try host.own("mac", 3)
      await registry.followHandovers(now: start + HandoverThawClock.limit * 2)
      #expect(raised.value == 0)
      #expect(host.freezes.isFrozen(host.project))
    }
  }

  /// The Mac died right after the owner changed. Nobody else would open the project.
  @Test
  func aHostOpensWhatItOwnsByItself() async throws {
    try await serving { host in
      let registry = await host.registry()
      await registry.recoverSessions()
      #expect(host.launches.value == 0)
      try host.own("mac", 1)
      await registry.recoverSessions()
      #expect(host.launches.value == 0)
      try host.own("host", 2)
      try host.freezes.freeze(host.project, attempt: UUID())
      await registry.recoverSessions()
      #expect(host.launches.value == 0)
    }
    try await serving { host in
      try host.own("host", 2)
      let registry = await host.registry()
      await registry.recoverSessions()
      #expect(await settles { host.launches.value == 1 })
      #expect(host.persistence.loadOpenProjects() == [host.project])
      // One that a person closed there stays closed.
      host.persistence.saveOpenProjects([])
      await host.registry().recoverSessions()
      #expect(host.launches.value == 1)
    }
  }

  @Test
  func noEmptyProjectIsStartedForAGraphThatCannotBeRead() async throws {
    try await serving { host in
      try host.own("host", 2)
      let projects = host.support.appendingPathComponent("projects")
      for name in try FileManager.default.contentsOfDirectory(atPath: projects.path) {
        try FileManager.default.removeItem(at: projects.appendingPathComponent(name))
      }
      let registry = await host.registry()
      await registry.recoverSessions()
      #expect(host.persistence.loadOpenProjects().isEmpty)
      let id = await client(registry)
      #expect(await ask(registry, .start, host, id)?.succeeded == false)
    }
  }
}
