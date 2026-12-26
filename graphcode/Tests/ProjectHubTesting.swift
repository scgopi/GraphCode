import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

actor Window: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)
  private(set) var events: [DaemonEvent] = []

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {
    if let event = try? JSONDecoder().decode(DaemonEvent.self, from: data) { events.append(event) }
  }
  func close() async throws {}

  var errors: [String] {
    events.compactMap { if case .errorOccurred(let text) = $0 { text } else { nil } }
  }

  var hosts: [[HostStatus]] {
    events.compactMap { if case .hostsChanged(let hosts) = $0 { hosts } else { nil } }
  }

  func graphs(_ path: String) -> [LoopGraph] {
    events.compactMap {
      if case .graphChanged(let graph) = $0, graph.project.path == path { graph } else { nil }
    }
  }

  func nodes(_ path: String) -> Set<UUID> {
    for case .graphChanged(let graph) in events.reversed() where graph.project.path == path {
      return Set(graph.nodes.map(\.id))
    }
    return []
  }
}

/// The Mac's registry with a project handed over to a host reached over real ssh.
struct Mac {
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

protocol ProjectHubTesting: HostLinkTesting {}

extension ProjectHubTesting {
  /// `handedOver: false` starts with an empty list. The Mac's own copy holds `kept`.
  func withMac(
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
    let registry = await registry(rig, launches)
    do {
      try await body(Mac(rig: rig, registry: registry, launches: launches))
    } catch {
      await stop(rig, registry)
      throw error
    }
    await stop(rig, registry)
  }

  func registry(_ rig: LoopbackSSH, _ launches: Counter) async -> ProjectRegistry {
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
    await registry.setHostLinkMaker { link(rig, supplier: $1) }
    return registry
  }

  /// The Mac's side ends with the last project in the list.
  func stop(_ rig: LoopbackSSH, _ registry: ProjectRegistry) async {
    try? FileManager.default.removeItem(at: rig.list.fileURL)
    await registry.followHosts()
    #expect(await settles { rig.clients().isEmpty })
  }
}
