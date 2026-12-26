import Foundation
import Testing

@testable import GraphcodeKit

private actor RecordingConnection: DaemonConnection {
  nonisolated let id = UUID()
  private(set) var sent = Data()

  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws { sent.append(data) }
  func close() async throws {}
}

/// Every way a graph leaves the daemon, asked of a project whose file holds waiting mail.
@Suite
struct SavedMailWireTests {
  private static let secret = "text-only-the-target-may-see"

  private func withOpenProject(
    mode: DaemonProtocolMode,
    _ body: (ProjectRegistry, RecordingConnection, String) async throws -> Void
  ) async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-mail-wire-\(UUID().uuidString)", isDirectory: true)
      let folder = root.appendingPathComponent("project", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let path = ProjectRegistry.canonicalize(folder.path)
      let target = LoopNode(title: "Target", loopType: .turnBased, checkDescription: "?")
      var graph = LoopGraph(project: ProjectRef(path: path, name: "p"), nodes: [target])
      graph.savedMail = SavedMail(followUps: [
        SavedMail.FollowUp(
          id: UUID(), nodeID: target.id, text: Self.secret, watchedPostID: nil, recorded: true,
          resumesIfAbsent: false)
      ])
      let persistence = ProjectPersistence(baseDirectory: root)
      #expect(persistence.saveGraph(graph))

      let registry = ProjectRegistry(
        persistenceDirectory: root,
        ensureSession: { _, _ in }, restoreRebootedSessions: nil, terminateSession: { _, _ in },
        restartSession: nil, evaluatePredicate: { _ in false }, checkPredicate: nil,
        deliverMessage: { _, _, _ in
          Issue.record("typed into a busy session")
          return true
        },
        awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
        readActivity: nil, readSummary: nil, readSessionTitle: nil, readCurrentSessionTitle: nil,
        readPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
        sessionAlive: { _, _ in true }, sessionLiveness: { _, _ in .live }, composeBoard: nil,
        startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      let connection = RecordingConnection()
      await registry.addConnection(id: connection.id, connection: connection, mode: mode)

      try expectClean(
        await registry.apply(.openProject(path: path), connectionID: connection.id)?.response)
      try await body(registry, connection, path)

      #expect(!String(decoding: await connection.sent, as: UTF8.self).contains(Self.secret))
      registry.flushPersistence()
      #expect(
        persistence.loadGraph(path: path)?.savedMail?.followUps.map(\.text) == [Self.secret],
        "the mail must still be waiting, or this proved nothing")
      await registry.removeConnection(connection.id)
    }
  }

  private func expectClean(_ event: DaemonEvent?) throws {
    let event = try #require(event)
    guard case .graphChanged(let graph) = event else {
      Issue.record("expected a graph, got \(event)")
      return
    }
    #expect(graph.savedMail == nil)
    #expect(!String(decoding: try JSONEncoder().encode(event), as: UTF8.self).contains(Self.secret))
  }

  @Test
  func openingAndEditing() async throws {
    for mode in [DaemonProtocolMode.v1, .v2(version: 2)] {
      try await withOpenProject(mode: mode) { registry, connection, path in
        let edit = GraphCommand.createNode(
          NodeDraft(title: "New", loopType: .turnBased, firstInstruction: "Work"))
        let result = await registry.apply(
          .graphCommand(projectPath: path, command: edit), connectionID: connection.id)
        #expect(result?.error == nil)
      }
    }
  }

  @Test
  func responseEvent() async throws {
    try await withOpenProject(mode: .v2(version: 2)) { registry, _, path in
      try expectClean(await registry.responseEvent(for: .openProject(path: path)))
      try expectClean(
        await registry.responseEvent(
          for: .graphCommand(projectPath: path, command: .refreshUsage)))
    }
  }

  @Test
  func readProjectGraph() async throws {
    try await withOpenProject(mode: .v2(version: 2)) { registry, connection, path in
      try expectClean(
        await registry.apply(.readProjectGraph(path: path), connectionID: connection.id)?.response)
    }
  }

  @Test
  func projectSnapshotValidationAndCheckedImport() async throws {
    try await withOpenProject(mode: .v2(version: 2)) { registry, connection, path in
      let token = UUID()
      let snapshot = await registry.apply(
        .projectSnapshot(path: path, token: token), connectionID: connection.id)?.response
      try expectClean(snapshot)
      guard case .graphChanged(let graph)? = snapshot else { return }
      try expectClean(
        await registry.apply(
          .validateProjectTransfer(path: path, expectedGraphID: graph.id, snapshotToken: token),
          connectionID: connection.id)?.response)
      let arriving = LoopGraph(
        project: ProjectRef(path: "/other", name: "o"),
        nodes: [LoopNode(title: "Arriving", loopType: .turnBased, checkDescription: "?")])
      try expectClean(
        await registry.apply(
          .importProjectChecked(
            path: path, expectedGraphID: graph.id, snapshotToken: token,
            request: GraphImportRequest(snapshot: arriving)),
          connectionID: connection.id)?.response)
    }
  }

  @Test
  func waitingMailCausesNoExtraBroadcast() async throws {
    try await withOpenProject(mode: .v1) { registry, connection, _ in
      let before = await connection.sent.count
      try await Task.sleep(for: .milliseconds(300))
      #expect(await connection.sent.count == before)
      _ = registry
    }
  }

  @Test
  func deletingAProjectDoesNotLeaveItsMailBehind() async throws {
    let world = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-mail-delete-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: world) }
    await RemoteDaemons.$rampOverride.withValue(true) {
      let persistence = ProjectPersistence(baseDirectory: world)
      let writer = GraphWriter(persistence: persistence)
      let target = LoopNode(title: "Target", loopType: .turnBased, checkDescription: "?")
      let (begun, begin) = AsyncStream<Void>.makeStream()
      let store = GraphStore(
        graph: LoopGraph(project: ProjectRef(path: "/tmp/gone", name: "p"), nodes: [target]),
        onGraphChanged: { writer.save($0) },
        onSaveDurably: { writer.saveDurably($0, completion: $1) },
        onDeliverMessage: { _, _, _ in
          begin.yield()
          try? await Task.sleep(for: .milliseconds(200))
          return true
        },
        onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) })
      async let sending = store.handle(
        .messageNode(target.id, text: "x", from: nil, followUp: true))
      let hasBegun = await withDeadline(.seconds(20)) { await begun.first { _ in true } != nil }
      #expect(hasBegun == true)
      await store.finishQueuedCommands()
      writer.forget(path: "/tmp/gone")
      persistence.deleteGraph(path: "/tmp/gone")
      _ = await sending
      await store.finishSessionTyping()
      try? await Task.sleep(for: .milliseconds(300))
      writer.flush()
      #expect(persistence.loadGraph(path: "/tmp/gone") == nil)
    }
  }
}
