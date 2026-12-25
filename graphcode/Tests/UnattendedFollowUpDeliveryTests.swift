import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#endif

@Suite
struct UnattendedFollowUpDeliveryTests {
  private actor World {
    var presenceByTitle: [String: Presence] = ["Target": .busy]
    private(set) var asked: [String] = []
    private(set) var delivered: [String] = []

    func set(_ title: String, _ presence: Presence) {
      presenceByTitle[title] = presence
    }

    func read(_ node: LoopNode) -> PresenceReading {
      asked.append(node.title)
      return PresenceReading(
        presence: presenceByTitle[node.title] ?? .idle, confidence: .reported)
    }

    func deliver(_ node: LoopNode, _ text: String) -> Bool {
      delivered.append("\(node.title): \(text)")
      return true
    }

    func resetAsked() {
      asked = []
    }
  }

  private final class Peer: @unchecked Sendable {
    let daemonEnd: Int32
    private let peer: Int32
    private let drainer: Task<Void, Never>

    init() {
      var pair: [Int32] = [0, 0]
      _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
      daemonEnd = pair[0]
      peer = pair[1]
      let reading = pair[1]
      drainer = Task.detached {
        var sink = [UInt8](repeating: 0, count: 65536)
        while recv(reading, &sink, sink.count, 0) > 0 {}
      }
    }

    deinit {
      close(peer)
      drainer.cancel()
    }
  }

  private func makeRegistry(in dir: URL, world: World) -> ProjectRegistry {
    ProjectRegistry(
      persistenceDirectory: dir,
      ensureSession: { _, _ in },
      restoreRebootedSessions: nil,
      terminateSession: { _, _ in },
      restartSession: nil,
      evaluatePredicate: { _ in false },
      checkPredicate: nil,
      deliverMessage: { node, text, _ in await world.deliver(node, text) },
      awaitRenameWindow: nil,
      captureScript: nil,
      readUsage: nil,
      readGoalVerdict: nil,
      readActivity: nil,
      readSummary: nil,
      readSessionTitle: nil,
      readCurrentSessionTitle: nil,
      readPresence: { node, _ in await world.read(node) },
      sessionAlive: { _, _ in true },
      sessionLiveness: { _, _ in .live },
      composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) },
      quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] },
      releaseRemoteHost: nil,
      admitRemoteHost: nil)
  }

  @Test
  func queuedFollowUpDeliversWithNoClientConnectedWhenFlagIsOn() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-unattended-mail-\(UUID().uuidString)", isDirectory: true)
      let project = dir.appendingPathComponent("project", isDirectory: true)
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      let world = World()
      let registry = makeRegistry(in: dir, world: world)
      let peer = Peer()
      let connectionID = UUID()
      await registry.addConnection(id: connectionID, fileDescriptor: peer.daemonEnd)
      await registry.handle(.openProject(path: project.path), connectionID: connectionID)

      let drafts = [
        NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work"),
        NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work"),
      ]
      for draft in drafts {
        let result = await registry.apply(
          .graphCommand(projectPath: project.path, command: .createNode(draft)),
          connectionID: connectionID)
        #expect(result?.error == nil)
      }
      guard
        case .graphChanged(let graph)? = await registry.apply(
          .openProject(path: project.path), connectionID: connectionID)?.response
      else {
        Issue.record("expected graph snapshot")
        return
      }
      let targetID = try #require(graph.nodes.first { $0.title == "Target" }?.id)
      let senderID = try #require(graph.nodes.first { $0.title == "Sender" }?.id)

      let sendResult = await registry.apply(
        .graphCommand(
          projectPath: project.path,
          command: .messageNode(targetID, text: "HELLO", from: senderID, followUp: true)),
        connectionID: connectionID)
      #expect(sendResult?.error == nil)
      #expect(await world.delivered.isEmpty)

      await registry.removeConnection(connectionID)
      await world.set("Target", .idle)

      let deadline = ContinuousClock.now + .seconds(10)
      while ContinuousClock.now < deadline {
        if await world.delivered.contains(where: { $0.contains("HELLO") }) { break }
        try? await Task.sleep(for: .milliseconds(100))
      }

      let delivered = await world.delivered
      #expect(delivered.contains { $0.contains("Target:") && $0.contains("HELLO") })
    }
  }

  @Test
  func queuedFollowUpStaysUndeliveredWithNoClientConnectedWhenFlagIsOff() async throws {
    try await RemoteDaemons.$rampOverride.withValue(false) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in await world.deliver(node, text) },
        onReadPresence: { node, _ in await world.read(node) })
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "HELLO", from: ids[1], followUp: true))
      #expect(await world.delivered.isEmpty)

      await world.set("Target", .idle)
      await world.resetAsked()
      await store.pollPresence()
      try? await Task.sleep(for: .milliseconds(250))

      #expect(await world.delivered.isEmpty)
      #expect(await world.asked.isEmpty)
    }
  }

  @Test
  func idleStoreWithNoQueuedMailDoesNotPollWhenFlagIsOn() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in await world.deliver(node, text) },
        onReadPresence: { node, _ in await world.read(node) })
      await store.handle(
        .createNode(
          NodeDraft(title: "Running", loopType: .goalBased, goal: GoalSpec(summary: "done"))))
      await world.resetAsked()

      await store.pollPresence()
      try? await Task.sleep(for: .milliseconds(250))

      #expect(await world.asked.isEmpty)
    }
  }

  @Test
  func unattendedPollProbesOnlyTargetsWithWaitingMail() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      await world.set("Bystander", .busy)
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in await world.deliver(node, text) },
        onReadPresence: { node, _ in await world.read(node) })
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(
          NodeDraft(title: "Bystander", loopType: .goalBased, goal: GoalSpec(summary: "work"))))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "PING", from: ids[1], followUp: true))
      await world.resetAsked()
      await world.set("Target", .idle)

      await store.pollPresence()

      #expect(await world.asked == ["Target"])
      #expect(await world.delivered.contains { $0.contains("PING") })
    }
  }

  @Test
  func pollerStopsImmediatelyAfterDeliveringQueuedMail() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in await world.deliver(node, text) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(50))
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      #expect(await store.isPollingPendingFollowUps == false)
      await store.handle(.messageNode(ids[0], text: "ONCE", from: ids[1], followUp: true))
      #expect(await store.isPollingPendingFollowUps == true)

      await world.set("Target", .idle)
      let deadline = ContinuousClock.now + .seconds(2)
      while ContinuousClock.now < deadline {
        if await world.delivered.contains(where: { $0.contains("ONCE") }) { break }
        try? await Task.sleep(for: .milliseconds(25))
      }

      #expect(await world.delivered.count == 1)
      #expect(await store.isPollingPendingFollowUps == false)

      await world.resetAsked()
      try? await Task.sleep(for: .milliseconds(250))
      #expect(await world.asked.isEmpty)
    }
  }

  @Test
  func pollerStopsWhenWatchOffCancelsWaitingWake() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in await world.deliver(node, text) },
        onReadPresence: { node, _ in await world.read(node) },
        onMailroomEnabled: { true },
        followUpPollInterval: .milliseconds(50))
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.mailroomWatch(on: true, topic: "remote-daemons", from: ids[0]))
      await store.handle(
        .mailroomPost(text: "notice", topic: "remote-daemons", from: ids[1]))
      #expect(await store.isPollingPendingFollowUps == true)

      await store.handle(.mailroomWatch(on: false, topic: nil, from: ids[0]))
      #expect(await store.isPollingPendingFollowUps == false)

      await world.resetAsked()
      try? await Task.sleep(for: .milliseconds(250))
      #expect(await world.asked.isEmpty)
      #expect(await world.delivered.isEmpty)
    }
  }
}
