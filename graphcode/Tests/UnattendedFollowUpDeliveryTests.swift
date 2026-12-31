import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#endif

private actor UnattendedMailWorld {
  var presenceByTitle: [String: Presence] = ["Target": .busy]
  private(set) var asked: [String] = []
  private(set) var livenessAsked: [String] = []
  private(set) var delivered: [String] = []

  func set(_ title: String, _ presence: Presence) {
    presenceByTitle[title] = presence
  }

  func read(_ node: LoopNode) -> PresenceReading {
    asked.append(node.title)
    return PresenceReading(
      presence: presenceByTitle[node.title] ?? .idle, confidence: .reported)
  }

  func liveness(_ node: LoopNode) -> SessionLiveness {
    livenessAsked.append(node.title)
    return .live
  }

  func deliver(_ node: LoopNode, _ text: String) -> Bool {
    delivered.append("\(node.title): \(text)")
    return true
  }

  func resetCounters() {
    asked = []
    livenessAsked = []
  }
}

private final class UnattendedMailPeer: @unchecked Sendable {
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

@Suite
struct UnattendedFollowUpDeliveryTests {
  private typealias World = UnattendedMailWorld
  private typealias Peer = UnattendedMailPeer

  private func makeRegistry(in dir: URL, world: World) -> ProjectRegistry {
    ProjectRegistry(
      persistenceDirectory: dir,
      ensureSession: { _, _ in },
      restoreRebootedSessions: nil,
      terminateSession: { _, _ in },
      restartSession: nil,
      evaluatePredicate: { _ in false },
      checkPredicate: nil,
      deliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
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
      sessionLiveness: { node, _ in await world.liveness(node) },
      composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) },
      quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] },
      releaseRemoteHost: nil,
      admitRemoteHost: nil)
  }

  /// A message counts as delivered while the drain that typed it is still finishing.
  private func stopsPolling(_ store: GraphStore) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while await store.isPollingPendingFollowUps {
      guard ContinuousClock.now < deadline else { return false }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return true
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
      // Without this it may go, and close its end, before the channel has armed the socket
      // against SIGPIPE, which macOS refuses once the peer has gone. The next write then
      // ends the test process.
      defer { withExtendedLifetime(peer) {} }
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
  func withTheFlagOffAFollowUpIsTypedOnceTheLoopIsFreeWithNoClientConnected() async {
    await RemoteDaemons.$rampOverride.withValue(false) {
      let world = World()
      let saved = LockIsolated<[String]>([])
      let store = GraphStore(
        onSaveDurably: { graph, done in
          saved.setValue(graph.savedMail?.followUps.map(\.text) ?? [])
          done(true)
        },
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(30))
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "HELLO", from: ids[1], followUp: true))
      try? await Task.sleep(for: .milliseconds(150))
      #expect(await world.delivered.isEmpty)
      #expect(saved.value == ["[graphcode] Sender: HELLO"])

      await world.set("Target", .idle)
      let deadline = ContinuousClock.now + .seconds(5)
      while ContinuousClock.now < deadline, await world.delivered.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
      }
      #expect(await stopsPolling(store))
      #expect(await world.delivered.count == 1)
      #expect(saved.value.isEmpty)
    }
  }

  @Test(arguments: [true, false])
  func idleStoreWithNoQueuedMailDoesNotPoll(isServing: Bool) async {
    await RemoteDaemons.$rampOverride.withValue(isServing) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(30))
      await store.handle(
        .createNode(
          NodeDraft(title: "Running", loopType: .goalBased, goal: GoalSpec(summary: "done"))))
      #expect(await store.isPollingPendingFollowUps == false)
      await world.resetCounters()

      try? await Task.sleep(for: .milliseconds(200))

      #expect(await store.isPollingPendingFollowUps == false)
      #expect(await world.asked.isEmpty)
    }
  }

  @Test
  func unattendedPollerProbesOnlyTargetsWithWaitingMail() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      await world.set("Bystander", .busy)
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(30))
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(
          NodeDraft(title: "Bystander", loopType: .goalBased, goal: GoalSpec(summary: "work"))))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "PING", from: ids[1], followUp: true))
      await world.resetCounters()
      await world.set("Target", .idle)

      let deadline = ContinuousClock.now + .seconds(2)
      while ContinuousClock.now < deadline {
        if await world.delivered.contains(where: { $0.contains("PING") }) { break }
        try? await Task.sleep(for: .milliseconds(20))
      }

      #expect(await world.asked == ["Target"])
      #expect(await world.delivered.contains { $0.contains("PING") })
      #expect(await stopsPolling(store))
    }
  }

  @Test
  func pollerStopsImmediatelyAfterDeliveringQueuedMail() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(40))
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
        try? await Task.sleep(for: .milliseconds(20))
      }

      #expect(await world.delivered.count == 1)
      #expect(await stopsPolling(store))

      await world.resetCounters()
      try? await Task.sleep(for: .milliseconds(200))
      #expect(await world.asked.isEmpty)
    }
  }

  @Test
  func pollerStopsWhenWatchOffCancelsWaitingWake() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        onMailroomEnabled: { true },
        followUpPollInterval: .milliseconds(40))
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

      await world.resetCounters()
      try? await Task.sleep(for: .milliseconds(200))
      #expect(await world.asked.isEmpty)
      #expect(await world.delivered.isEmpty)
    }
  }

  @Test
  func followUpPollIntervalDependsOnProjectKindAndCapsBackoff() {
    let local = "/tmp/local-project"
    #expect(GraphStore.followUpPollBaseInterval(forProjectPath: local) == .seconds(5))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 0) == .seconds(5))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 1) == .seconds(10))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 2) == .seconds(20))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 3) == .seconds(40))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 4) == .seconds(60))
    #expect(GraphStore.followUpPollDelay(forProjectPath: local, backoffStep: 8) == .seconds(60))

    let ssh = "ssh://devbox/workspaces/repo"
    #expect(
      GraphStore.followUpPollBaseInterval(forProjectPath: ssh)
        == ProjectRegistry.remoteLivenessSweepInterval)
    #expect(GraphStore.followUpPollDelay(forProjectPath: ssh, backoffStep: 0) == .seconds(30))
    #expect(GraphStore.followUpPollDelay(forProjectPath: ssh, backoffStep: 1) == .seconds(60))
    #expect(GraphStore.followUpPollDelay(forProjectPath: ssh, backoffStep: 2) == .seconds(60))

    let codespace = "codespace://my-cs/workspaces/repo"
    let codespaceSweep =
      ProjectRegistry.remoteLivenessSweepInterval * ProjectRegistry.codespaceSweepTicks
    #expect(GraphStore.followUpPollBaseInterval(forProjectPath: codespace) == codespaceSweep)
    #expect(
      GraphStore.followUpPollDelay(forProjectPath: codespace, backoffStep: 0) == codespaceSweep)
    #expect(
      GraphStore.followUpPollDelay(forProjectPath: codespace, backoffStep: 3) == codespaceSweep)
  }

  @Test
  func localPollerBacksOffWhileTargetStaysBusyAndResetsOnNewMail() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let store = GraphStore(
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        followUpPollInterval: .milliseconds(30),
        followUpPollMaxInterval: .milliseconds(400))
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "FIRST", from: ids[1], followUp: true))
      await world.resetCounters()

      // Over 350ms without backoff at 30ms this would run ~11 reads. With exponential backoff
      // (30ms, 60ms, 120ms, 240ms) only 3 ticks land inside 350ms and step climbs to >= 3.
      try? await Task.sleep(for: .milliseconds(350))
      let readsUnderBackoff = await world.asked.count
      let stepUnderBackoff = await store.currentFollowUpBackoffStep
      #expect(readsUnderBackoff >= 2)
      #expect(readsUnderBackoff <= 5)
      #expect(stepUnderBackoff >= 2)

      // Queueing new mail must reset the backoff and wake out of the long sleep.
      await store.handle(.messageNode(ids[0], text: "SECOND", from: ids[1], followUp: true))
      #expect(await store.currentFollowUpBackoffStep == 0)

      await world.set("Target", .idle)
      let started = ContinuousClock.now
      let deadline = started + .milliseconds(250)
      while ContinuousClock.now < deadline {
        if await world.delivered.count == 2 { break }
        try? await Task.sleep(for: .milliseconds(15))
      }

      #expect(await world.delivered.count == 2)
      #expect(await stopsPolling(store))
    }
  }

  @Test(arguments: [true, false])
  func stoppedCodespaceIsNeverDialedByUnattendedPoller(isServing: Bool) async {
    await RemoteDaemons.$rampOverride.withValue(isServing) {
      let world = World()
      let codespaceRunning = LockIsolated(false)
      let codespaceChecks = LockIsolated(0)
      let store = GraphStore(
        graph: LoopGraph(
          scope: LoopGraphScope(
            projectPath: "codespace://stopped-cs/workspaces/repo", name: "repo")),
        onEnsureSession: { _, _ in },
        onDeliverMessage: { node, text, _ in MessageDelivery(await world.deliver(node, text)) },
        onReadPresence: { node, _ in await world.read(node) },
        onSessionLiveness: { node, _ in await world.liveness(node) },
        followUpPollInterval: .milliseconds(30),
        followUpPollMaxInterval: .milliseconds(60),
        onCodespaceRunning: { _ in
          codespaceChecks.withValue { $0 += 1 }
          return codespaceRunning.value
        })
      await store.handle(
        .createNode(NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")))
      await store.handle(
        .createNode(NodeDraft(title: "Sender", loopType: .turnBased, firstInstruction: "Work")))
      let ids = await store.graph.nodes.map(\.id)

      await store.handle(.messageNode(ids[0], text: "WAIT-CS", from: ids[1], followUp: true))
      await world.resetCounters()
      codespaceChecks.setValue(0)

      // While the codespace is stopped, the poller may check running state via gh view,
      // but must NEVER dial sessionLiveness or readPresence (which would start it).
      try? await Task.sleep(for: .milliseconds(220))
      #expect(codespaceChecks.value >= 2)
      #expect(await world.asked.isEmpty)
      #expect(await world.livenessAsked.isEmpty)
      #expect(await world.delivered.isEmpty)

      codespaceRunning.setValue(true)
      await world.set("Target", .idle)
      let deadline = ContinuousClock.now + .seconds(2)
      while ContinuousClock.now < deadline {
        if await world.delivered.contains(where: { $0.contains("WAIT-CS") }) { break }
        try? await Task.sleep(for: .milliseconds(20))
      }

      #expect(await world.delivered.contains { $0.contains("WAIT-CS") })
      #expect(await stopsPolling(store))
    }
  }
}
