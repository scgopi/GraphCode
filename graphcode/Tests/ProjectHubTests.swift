import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

private actor Window: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)
  private var events: [DaemonEvent] = []

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {
    if let event = try? JSONDecoder().decode(DaemonEvent.self, from: data) { events.append(event) }
  }
  func close() async throws {}

  var errors: [String] {
    events.compactMap { if case .errorOccurred(let text) = $0 { text } else { nil } }
  }

  func nodes(_ path: String) -> Set<UUID> {
    for case .graphChanged(let graph) in events.reversed() where graph.project.path == path {
      return Set(graph.nodes.map(\.id))
    }
    return []
  }
}

/// The Mac's registry with a project handed over to a host reached over real ssh.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct ProjectHubTests: HostLinkTesting {
  private struct Mac {
    let rig: LoopbackSSH
    let registry: ProjectRegistry
    /// Sessions the Mac started for itself.
    let launches: Counter
    var remote: String { rig.location.projectPath }

    func window(restoring: Bool = false) async -> Window {
      let window = Window()
      await registry.addConnection(id: window.id, connection: window)
      if restoring { await registry.handle(.restoreOpenProjects, connectionID: window.id) }
      return window
    }

    func open(_ path: String, _ window: Window) async -> ProjectRegistryCommandResult? {
      await registry.apply(.openProject(path: path), connectionID: window.id)
    }
  }

  /// `handedOver: false` starts with an empty list. The Mac's own copy holds `kept`.
  private func withMac(
    handedOver: Bool = true, kept: LoopNode? = nil,
    _ body: (Mac) async throws -> Void
  ) async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let remote = rig.location.projectPath
    if !handedOver { try rig.list.remove(macName: remote) }
    let persistence = ProjectPersistence(baseDirectory: rig.directory)
    if let kept {
      persistence.saveGraph(
        LoopGraph(project: ProjectRef(path: remote, name: "app"), nodes: [kept]))
    }
    persistence.recordOpened(ProjectRef(path: remote, name: "app"))
    persistence.saveOpenProjects([remote])
    let launches = Counter()
    let registry = ProjectRegistry(
      persistenceDirectory: rig.directory, ensureSession: { _, _ in launches.add() },
      restoreRebootedSessions: nil, terminateSession: { _, _ in launches.add() },
      restartSession: nil, evaluatePredicate: { _ in false }, checkPredicate: nil,
      deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil, readUsage: nil,
      readGoalVerdict: nil, readActivity: nil, readSummary: nil, readSessionTitle: nil,
      readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil, sessionLiveness: nil,
      composeBoard: nil, startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
    await registry.setHostLinkMaker { _ in link(rig) }
    do {
      try await body(Mac(rig: rig, registry: registry, launches: launches))
    } catch {
      await stop(rig, registry)
      throw error
    }
    await stop(rig, registry)
  }

  /// The Mac's side ends with the last project in the list.
  private func stop(_ rig: LoopbackSSH, _ registry: ProjectRegistry) async {
    try? FileManager.default.removeItem(at: rig.list.fileURL)
    await registry.followHosts()
    #expect(await settles { rig.clients().isEmpty })
  }

  private let waiting = LoopNode(title: "Kept", loopType: .turnBased, checkDescription: "?")
  private let unattended = LoopNode(title: "Runs", loopType: .goalBased, state: .running)

  @Test
  func aWindowShowsWhatTheHostHasAndTheMacStartsNothing() async throws {
    try await withMac(kept: unattended) { mac in
      let daemon = try HostDaemon(mac.rig)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)

      #expect(await settles { await window.nodes(mac.remote) == [made] })

      #expect(mac.launches.value == 0)
      let kept = ProjectPersistence(baseDirectory: mac.rig.directory).loadGraph(path: mac.remote)
      #expect(kept?.nodes.map(\.id) == [unattended.id])
    }
  }

  @Test
  func aHostThatIsDownShowsTheLastGraphAndHoldsNothingUp() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)
      #expect(await window.nodes(mac.remote) == [waiting.id])

      let folder = mac.rig.directory.appendingPathComponent("local", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let local = ProjectRegistry.canonicalize(folder.path)
      let started = ContinuousClock.now
      _ = await mac.open(local, window)
      let made = UUID()
      let answer = await mac.registry.apply(create(made, in: local), connectionID: window.id)
      #expect(answer?.succeeded == true)
      #expect(await window.nodes(local) == [made])
      #expect(ContinuousClock.now - started < .seconds(2))
    }
  }

  @Test
  func aProjectHandedOverWhileOpenGivesUpItsStore() async throws {
    try await withMac(handedOver: false, kept: waiting) { mac in
      let daemon = try HostDaemon(mac.rig)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      #expect(await window.nodes(mac.remote) == [waiting.id])

      try mac.rig.list.add(macName: mac.remote)
      await mac.registry.followHosts()

      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)
      #expect(await settles { await window.nodes(mac.remote) == [made] })
      let refused = await mac.registry.apply(
        create(UUID(), in: mac.remote), connectionID: window.id)
      #expect(refused?.succeeded == false)
    }
  }

  @Test
  func aProjectTakenOffTheListIsTheMacsAgainWithoutARestart() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)

      try mac.rig.list.remove(macName: mac.remote)
      await mac.registry.followHosts()

      let made = UUID()
      #expect(
        await settles {
          await mac.registry.apply(create(made, in: mac.remote), connectionID: window.id)?
            .succeeded == true
        })
      #expect(await settles { await window.nodes(mac.remote) == [waiting.id, made] })
      #expect(await settles { mac.rig.clients().isEmpty })
    }
  }

  @Test
  func aListNobodyCanReadOpensNoRemoteProject() async throws {
    try await withMac(kept: unattended) { mac in
      try Data("{".utf8).write(to: mac.rig.list.fileURL)
      let window = await mac.window(restoring: true)

      #expect(await window.nodes(mac.remote).isEmpty)
      #expect(await window.errors.count == 1)
      #expect(await mac.open(mac.remote, window)?.error?.contains("remote-delegated.json") == true)
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func deletingAHostsProjectIsRefusedAndClosingItKeepsIt() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)

      let deleted = await mac.registry.apply(
        .deleteProjectGraph(path: mac.remote), connectionID: window.id)
      #expect(deleted?.succeeded == false)
      let persistence = ProjectPersistence(baseDirectory: mac.rig.directory)
      #expect(persistence.loadOpenProjects() == [mac.remote])
      #expect(persistence.loadGraph(path: mac.remote) != nil)

      _ = await mac.registry.apply(.closeProject(path: mac.remote), connectionID: window.id)
      #expect(persistence.loadOpenProjects().isEmpty)
      let listed = try mac.rig.list.load()
      #expect(listed.map(\.macName) == [mac.remote])
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func afterARestartTheHostsLastGraphIsShown() async throws {
    try await withMac(kept: waiting) { mac in
      let daemon = try HostDaemon(mac.rig)
      let window = await mac.window(restoring: true)
      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)
      try #require(await settles { await window.nodes(mac.remote) == [made] })
      daemon.stop()
      mac.registry.flushPersistence()

      #expect(
        HostedGraphs(directory: mac.rig.directory).load(mac.remote)?.nodes.map(\.id) == [made])
    }
  }

  @Test
  func nothingHandedOverLeavesNoFileBehind() async throws {
    try await withMac(handedOver: false) { mac in
      try FileManager.default.removeItem(at: mac.rig.list.fileURL)
      let window = await mac.window(restoring: true)
      _ = await mac.open(mac.remote, window)
      await mac.registry.recoverSessions()
      mac.registry.flushPersistence()

      let files = try FileManager.default.contentsOfDirectory(atPath: mac.rig.directory.path)
      #expect(!files.contains("hosted"))
      #expect(!files.contains("hub-id"))
      #expect(!files.contains(DelegatedProjects.fileName))
    }
  }
}
