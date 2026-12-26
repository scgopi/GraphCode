import Foundation
import Testing

@testable import GraphcodeKit

/// A daemon that keeps a project still while it changes its owner. The same code runs on the
/// Mac and on the host, so most of these run as both.
@Suite(.timeLimit(.minutes(1)))
struct HandoverDaemonTests: HostLinkTesting {
  private let waits = LoopNode(title: "Waits", loopType: .turnBased, checkDescription: "?")
  private let runs = LoopNode(title: "Runs", loopType: .goalBased, state: .running)

  private actor Typed {
    private(set) var texts: [String] = []
    private var isBlocked: Bool
    init(blocked: Bool = false) { isBlocked = blocked }
    func unblock() { isBlocked = false }
    func block() { isBlocked = true }
    func deliver(_ text: String) async -> Bool {
      while isBlocked { try? await Task.sleep(for: .milliseconds(10)) }
      texts.append(text)
      return true
    }
  }

  private struct Machine {
    let isHost: Bool
    let root = URL(fileURLWithPath: "/tmp/gc-still-\(UUID().uuidString.prefix(8))")
    let project: String
    let launches = Counter()
    let typed: Typed
    let recovery = Typed()
    var support: URL { root.appendingPathComponent("support") }

    init(isHost: Bool, _ nodes: [LoopNode], typed: Typed = Typed()) throws {
      self.isHost = isHost
      self.typed = typed
      let folder = root.appendingPathComponent("app")
      let support = root.appendingPathComponent("support")
      for directory in [support, folder] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      if isHost { try Data().write(to: RemoteDaemons.hostMark(in: support)) }
      project = isHost ? ProjectRegistry.canonicalize(folder.path) : "ssh://box/srv/app"
      let persistence = ProjectPersistence(baseDirectory: support)
      persistence.saveGraph(
        LoopGraph(
          project: ProjectRef(path: project, name: "app"),
          nodes: .init(uniqueElements: nodes)))
      persistence.recordOpened(ProjectRef(path: project, name: "app"))
      persistence.saveOpenProjects([project])
    }

    /// Each one is a daemon that has just started.
    func registry() async -> ProjectRegistry {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: { _, _ in launches.add() },
        restoreRebootedSessions: nil, terminateSession: { _, _ in launches.add() },
        restartSession: nil, evaluatePredicate: { _ in false }, checkPredicate: nil,
        deliverMessage: { _, text, _ in await typed.deliver(text) }, awaitRenameWindow: nil,
        captureScript: nil, readUsage: nil, readGoalVerdict: nil, readActivity: nil,
        readSummary: nil, readSessionTitle: nil, readCurrentSessionTitle: nil, readPresence: nil,
        sessionAlive: nil, sessionLiveness: nil, composeBoard: nil,
        startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      await registry.setRecoveryHooks(
        recover: { _, _, _ in
          launches.add()
          _ = await recovery.deliver("")
          return .settled
        }, observe: { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, .gone) }) })
      return registry
    }

    /// What says on the disk that the project is held.
    func holdOnDisk() throws {
      if isHost {
        try HandoverFreezes(supportDirectory: support).freeze(project, attempt: UUID())
      } else {
        var record = HandoverRecord(direction: .toHost, macName: project)
        record.step = .copy
        try HandoverRecords(directory: support).save(record)
      }
    }

    func releaseOnDisk() {
      let handover = support.appendingPathComponent("handover")
      for name in (try? FileManager.default.contentsOfDirectory(atPath: handover.path)) ?? []
      where name.hasSuffix(".json") || name.hasSuffix(".freeze") {
        try? FileManager.default.removeItem(at: handover.appendingPathComponent(name))
      }
    }

    /// Before this machine was last started.
    func sessionsRan(_ nodes: LoopNode...) throws {
      var ledger = SessionLedger()
      ledger.adopt(boot: "before")
      ledger.observe(Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, .alive) }))
      ledger.save(to: support.appendingPathComponent("session-ledger.json"))
    }

    private func graphFile() throws -> URL {
      let projects = support.appendingPathComponent("projects")
      let name = try FileManager.default.contentsOfDirectory(atPath: projects.path)
        .first { $0.hasSuffix(".json") && !$0.contains("mailroom") }
      return projects.appendingPathComponent(try #require(name))
    }

    /// Returns what puts the graph back.
    func damageGraph() throws -> () throws -> Void {
      let file = try graphFile()
      let data = try Data(contentsOf: file)
      try Data("{".utf8).write(to: file)
      return { try data.write(to: file) }
    }

    /// Changes each time the graph is written.
    func graphFileNumber() throws -> Int? {
      let file = try graphFile()
      return try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
    }

    var saved: LoopGraph? {
      ProjectPersistence(baseDirectory: support).loadGraph(path: project)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private func serving(
    isHost: Bool, _ nodes: [LoopNode], typed: Typed = Typed(),
    _ body: (Machine) async throws -> Void
  ) async throws {
    let machine = try Machine(isHost: isHost, nodes, typed: typed)
    defer { machine.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) { try await body(machine) }
  }

  private func window(
    _ registry: ProjectRegistry, _ mode: DaemonProtocolMode = .v2(version: 2)
  ) async -> Window {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window, mode: mode)
    return window
  }

  private func message(_ text: String, in project: String) -> DaemonCommand {
    .graphCommand(
      projectPath: project, command: .messageNode(waits.id, text: text, from: nil, followUp: nil))
  }

  private func texts(_ machine: Machine) async -> [String] {
    await machine.typed.texts.map { $0.replacingOccurrences(of: "[graphcode] ", with: "") }
  }

  @Test(arguments: [true, false])
  func aHeldProjectChangesNothingAndLosesNoMessage(isHost: Bool) async throws {
    try await serving(isHost: isHost, [waits, runs]) { machine in
      let registry = await machine.registry()
      let window = await window(registry)
      let opened = await registry.apply(
        .openProject(path: machine.project), connectionID: window.id)
      #expect(opened?.succeeded == true)
      let watcher = await self.window(registry, .v1)
      await registry.handle(.openProject(path: machine.project), connectionID: watcher.id)
      try await registry.freeze(machine.project, because: "It moves.", within: .seconds(5))
      try await Task.sleep(for: .milliseconds(50))
      let launches = machine.launches.value

      let sent = await registry.apply(message("held", in: machine.project), connectionID: window.id)
      #expect(sent?.error == nil)
      guard case .graphChanged(let shown) = sent?.response else {
        Issue.record("no answer to a message that was saved")
        return
      }
      #expect(shown.waitsForHost != nil)
      for command: DaemonCommand in [
        create(UUID(), in: machine.project),
        .graphCommand(projectPath: machine.project, command: .deleteNode(waits.id)),
        .deleteProjectGraph(path: machine.project), .forgetProject(path: machine.project),
        .closeProject(path: machine.project),
      ] {
        let answer = await registry.apply(command, connectionID: window.id)
        #expect(answer?.error?.contains("It moves.") == true, "\(command.kindName)")
      }
      let relayed = await registry.apply(
        .relayedCommand(
          RelayedCommand(
            origin: "third", projectPath: machine.project,
            command: .mailroomPost(text: "x", topic: nil, from: nil))),
        connectionID: window.id)
      #expect(relayed?.succeeded == false)
      #expect(relayed?.errorCode == .requestFailed)

      try machine.sessionsRan(waits, runs)
      await registry.adoptLedger(boot: "now")
      await registry.recoverSessions()
      await registry.sweepRemoteSessions()
      await registry.loadOpenSSHProjects { _ in }
      let again = await registry.apply(.openProject(path: machine.project), connectionID: window.id)
      guard case .graphChanged(let graph) = again?.response else {
        Issue.record("a held project cannot be looked at: \(again?.error ?? "")")
        return
      }
      #expect(Set(graph.nodes.map(\.id)) == [waits.id, runs.id])
      #expect(machine.launches.value == launches)
      #expect(await machine.typed.texts.isEmpty)

      try await registry.thaw(machine.project)
      #expect(await settles { await texts(machine) == ["held"] })
      let late = await registry.apply(create(UUID(), in: machine.project), connectionID: window.id)
      #expect(late?.succeeded == true)
      #expect(await settles { await watcher.nodes(machine.project).count == 3 })
      #expect(await texts(machine) == ["held"])
    }
  }

  /// A v1 client reads one frame after its command, so a refusal has to be sent to it.
  @Test(arguments: [true, false])
  func anOldClientHearsWhatHappened(isHost: Bool) async throws {
    try await serving(isHost: isHost, [waits]) { machine in
      let registry = await machine.registry()
      let window = await window(registry, .v1)
      await registry.handle(.openProject(path: machine.project), connectionID: window.id)
      try await registry.freeze(machine.project, because: "It moves.", within: .seconds(5))
      await registry.handle(create(UUID(), in: machine.project), connectionID: window.id)
      #expect(await window.errors.count == 1)
      #expect(await window.errors.last?.contains("It moves.") == true)
      let before = await window.graphs(machine.project).count
      await registry.handle(message("held", in: machine.project), connectionID: window.id)
      #expect(await window.graphs(machine.project).count == before + 1)
      #expect(await window.graphs(machine.project).last?.waitsForHost != nil)
    }
  }

  @Test(arguments: [true, false])
  func aProjectHeldOnTheDiskIsNotOpenedByAStartingDaemon(isHost: Bool) async throws {
    try await serving(isHost: isHost, [runs, waits]) { machine in
      try machine.holdOnDisk()
      let registry = await machine.registry()
      let window = await window(registry, .v1)
      await registry.recoverSessions()
      await registry.loadOpenSSHProjects { _ in }
      _ = await registry.apply(.restoreOpenProjects, connectionID: window.id)
      #expect(await window.nodes(machine.project) == [runs.id, waits.id])
      _ = await registry.apply(message("held", in: machine.project), connectionID: window.id)
      #expect(machine.launches.value == 0)

      machine.releaseOnDisk()
      try await registry.thaw(machine.project)
      #expect(machine.launches.value > 0)
      #expect(await settles { await texts(machine) == ["held"] })
    }
  }

  /// Killed after what held the project was gone and before the messages were handed on.
  @Test(arguments: [true, false])
  func messagesAKilledDaemonLeftGoOutAtTheNextStart(isHost: Bool) async throws {
    try await serving(isHost: isHost, [waits]) { machine in
      try machine.holdOnDisk()
      let first = await machine.registry()
      let old = await window(first)
      _ = await first.apply(message("one", in: machine.project), connectionID: old.id)
      machine.releaseOnDisk()

      let second = await machine.registry()
      let window = await window(second)
      _ = await second.apply(.openProject(path: machine.project), connectionID: window.id)
      _ = await second.apply(message("two", in: machine.project), connectionID: window.id)
      await second.recoverSessions()
      #expect(await settles { await texts(machine) == ["one", "two"] })
      _ = await second.apply(message("three", in: machine.project), connectionID: window.id)
      #expect(await settles { await texts(machine) == ["one", "two", "three"] })
    }
  }

  @Test(arguments: [true, false])
  func aFreezeThatFailsLeavesTheProjectAsItWas(isHost: Bool) async throws {
    let typed = Typed(blocked: true)
    try await serving(isHost: isHost, [waits], typed: typed) { machine in
      let registry = await machine.registry()
      let window = await window(registry)
      _ = await registry.apply(.openProject(path: machine.project), connectionID: window.id)
      _ = await registry.apply(message("slow", in: machine.project), connectionID: window.id)
      let freezing = Task {
        try await registry.freeze(machine.project, because: "It moves.", within: .seconds(1))
      }
      try await Task.sleep(for: .milliseconds(300))
      _ = await registry.apply(message("held", in: machine.project), connectionID: window.id)
      do {
        try await freezing.value
        Issue.record("it froze with a message still being typed")
      } catch {
        #expect("\(error)".contains("a message being typed"))
      }
      let answer = await registry.apply(
        create(UUID(), in: machine.project), connectionID: window.id)
      #expect(answer?.succeeded == true)
      await typed.unblock()
      #expect(await settles { await texts(machine) == ["slow", "held"] })
    }
  }

  /// Its ssh or its agent may take minutes. A second one must not start it on the other side.
  @Test
  func aFreezeWaitsForALoopThatIsBeingRecovered() async throws {
    try await serving(isHost: true, [runs]) { machine in
      try machine.sessionsRan(runs)
      let registry = await machine.registry()
      await registry.adoptLedger(boot: "now")
      let window = await window(registry)
      _ = await registry.apply(.openProject(path: machine.project), connectionID: window.id)
      await machine.recovery.block()
      let before = machine.launches.value
      let recovering = Task { await registry.recoverSessions() }
      try #require(await settles { machine.launches.value > before })
      await #expect(throws: HandoverFailure.self) {
        try await registry.freeze(machine.project, because: "It moves.", within: .seconds(1))
      }
      await machine.recovery.unblock()
      await recovering.value
      try await registry.freeze(machine.project, because: "It moves.", within: .seconds(5))
    }
  }

  /// A step that is repeated, also by a daemon that started in between, writes the graph again.
  @Test(arguments: [true, false])
  func aFreezeCanBeRepeated(isHost: Bool) async throws {
    try await serving(isHost: isHost, [waits]) { machine in
      let first = await machine.registry()
      let window = await window(first)
      _ = await first.apply(.openProject(path: machine.project), connectionID: window.id)
      for _ in 0..<2 {
        try await first.freeze(machine.project, because: "It moves.", within: .seconds(5))
      }
      try machine.holdOnDisk()
      let second = await machine.registry()
      let old = try machine.graphFileNumber()
      try await second.freeze(machine.project, because: "It moves.", within: .seconds(5))
      #expect(try machine.graphFileNumber() != old)
      #expect(machine.saved?.nodes.map(\.id) == [waits.id])
    }
  }

  /// The store is gone by then, and the copy of its graph may be on the other machine.
  @Test(arguments: [true, false])
  func aRepeatedFreezeThatFailsKeepsHolding(isHost: Bool) async throws {
    try await serving(isHost: isHost, [runs, waits]) { machine in
      try machine.holdOnDisk()
      let registry = await machine.registry()
      let window = await window(registry)
      _ = await registry.apply(.openProject(path: machine.project), connectionID: window.id)
      let good = try machine.damageGraph()
      await #expect(throws: (any Error).self) {
        try await registry.freeze(machine.project, because: "It moves.", within: .seconds(5))
      }
      let sent = await registry.apply(message("held", in: machine.project), connectionID: window.id)
      #expect(sent?.error == nil)
      await registry.recoverSessions()
      #expect(machine.launches.value == 0)
      #expect(await machine.typed.texts.isEmpty)

      try good()
      machine.releaseOnDisk()
      try await registry.thaw(machine.project)
      #expect(await settles { await texts(machine) == ["held"] })
    }
  }

  @Test(arguments: [true, false])
  func withoutAHandoverNothingIsWritten(ramp: Bool) async throws {
    let machine = try Machine(isHost: false, [waits])
    defer { machine.remove() }
    try await RemoteDaemons.$rampOverride.withValue(ramp) {
      let registry = await machine.registry()
      let window = await window(registry, .v1)
      await registry.handle(.openProject(path: machine.project), connectionID: window.id)
      await registry.handle(message("hello", in: machine.project), connectionID: window.id)
      await registry.recoverSessions()
      #expect(await settles { await texts(machine) == ["hello"] })
      let handover = machine.support.appendingPathComponent("handover")
      #expect(!FileManager.default.fileExists(atPath: handover.path))
    }
  }
}
