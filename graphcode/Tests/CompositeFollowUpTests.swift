import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

private actor CompositeMailWorld {
  private var presence: Presence
  private(set) var delivered: [String] = []
  private(set) var paths: Set<String> = []

  init(_ presence: Presence) { self.presence = presence }

  func set(_ presence: Presence) { self.presence = presence }

  func read() -> PresenceReading { PresenceReading(presence: presence, confidence: .reported) }

  func deliver(_ node: LoopNode, _ text: String, _ path: String?) -> Bool {
    delivered.append("\(node.title): \(text)")
    if let path { paths.insert(path) }
    return true
  }
}

/// A composite's loop is addressed through a store built for one command. What that store
/// queued went with it.
@Suite
struct CompositeFollowUpTests {
  private let worker = LoopNode(title: "Worker", loopType: .turnBased, checkDescription: "?")
  private let peer = LoopNode(title: "Peer", loopType: .turnBased, checkDescription: "?")

  private func store(
    _ world: CompositeMailWorld, depth: Int = 1, poll: Duration = .seconds(60),
    beside outside: [LoopNode] = []
  ) -> GraphStore {
    var nodes: IdentifiedArrayOf<LoopNode> = [worker, peer]
    for level in 0..<depth {
      nodes = [
        LoopNode(
          title: "Composite \(level)", loopType: .composite,
          subGraph: LoopGraph(project: ProjectRef(path: "sub", name: "sub"), nodes: nodes),
          pilotState: .piloted)
      ]
    }
    nodes.append(contentsOf: outside)
    return GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/root", name: "root"), nodes: nodes),
      onDeliverMessage: { node, text, path in MessageDelivery(await world.deliver(node, text, path))
      },
      onReadPresence: { _, _ in await world.read() },
      onMailroomEnabled: { true },
      followUpPollInterval: poll)
  }

  private func waitForDelivery(_ world: CompositeMailWorld) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline, await world.delivered.isEmpty {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test(arguments: [1, 2, 3], [true, false])
  func aFollowUpToABusyLoopInACompositeIsTypedOnceItIsIdle(depth: Int, isServing: Bool) async {
    await RemoteDaemons.$rampOverride.withValue(isServing) {
      let world = CompositeMailWorld(.busy)
      let store = store(world, depth: depth, poll: .milliseconds(30))

      await store.handle(.messageNode(worker.id, text: "first", from: peer.id, followUp: true))
      await store.handle(.messageNode(worker.id, text: "second", from: nil, followUp: true))
      #expect(await world.delivered.isEmpty)

      await world.set(.idle)
      await waitForDelivery(world)
      try? await Task.sleep(for: .milliseconds(150))

      #expect(
        await world.delivered == [
          "Worker: [graphcode] Peer: first", "Worker: [graphcode] second",
        ])
      #expect(await world.paths == ["/tmp/root"])
      #expect(await store.isPollingPendingFollowUps == false)
    }
  }

  @Test
  func anIdleLoopInACompositeTakesItsFollowUpWithinTheCommand() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = CompositeMailWorld(.idle)
      let store = store(world)
      await store.handle(.messageNode(worker.id, text: "now", from: nil, followUp: true))
      #expect(await world.delivered == ["Worker: [graphcode] now"])
    }
  }

  @Test
  func aWatcherInsideACompositeHearsItsOwnBoardOnceItIsIdle() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let world = CompositeMailWorld(.busy)
      let store = store(world)
      let composite = try #require(await store.graph.nodes.first?.id)
      await store.handle(
        .subGraphCommand(
          nodeID: composite, command: .mailroomWatch(on: true, topic: "build", from: worker.id)))
      await store.handle(
        .subGraphCommand(
          nodeID: composite,
          command: .mailroomPost(text: "it is green", topic: "build", from: peer.id)))
      #expect(await world.delivered.isEmpty)

      await world.set(.idle)
      await store.handle(.memoNode(worker.id, text: "tick", from: nil))

      let delivered = await world.delivered
      #expect(delivered.count == 1)
      #expect(delivered.first?.contains("it is green") == true)
    }
  }

  @Test
  func aWatchTurnedOffInsideACompositeDropsItsQueuedWake() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let world = CompositeMailWorld(.busy)
      let store = store(world)
      let composite = try #require(await store.graph.nodes.first?.id)
      let commands: [GraphCommand] = [
        .mailroomWatch(on: true, topic: "build", from: worker.id),
        .mailroomPost(text: "it is green", topic: "build", from: peer.id),
        .mailroomWatch(on: false, topic: nil, from: worker.id),
      ]
      for command in commands {
        await store.handle(.subGraphCommand(nodeID: composite, command: command))
      }
      await world.set(.idle)
      await store.handle(.memoNode(worker.id, text: "tick", from: nil))
      #expect(await world.delivered.isEmpty)
      #expect(await store.isPollingPendingFollowUps == false)
    }
  }

  /// Whichever side of the composite the sender is on, and the target too.
  @Test(arguments: [true, false], [true, false])
  func aFollowUpAcrossTheEdgeOfACompositeIsTypedOnce(isInward: Bool, isServing: Bool) async {
    await RemoteDaemons.$rampOverride.withValue(isServing) {
      let world = CompositeMailWorld(.busy)
      let outside = LoopNode(title: "Outside", loopType: .turnBased, checkDescription: "?")
      let store = store(world, poll: .milliseconds(30), beside: [outside])
      await store.handle(
        .messageNode(
          isInward ? worker.id : outside.id, text: "across",
          from: isInward ? outside.id : worker.id, followUp: true))
      #expect(await world.delivered.isEmpty)

      await world.set(.idle)
      await waitForDelivery(world)
      try? await Task.sleep(for: .milliseconds(150))
      let expected =
        isInward
        ? "Worker: [graphcode] Outside: across" : "Outside: [graphcode] Worker: across"
      #expect(await world.delivered == [expected])
      let graph = await store.graph
      let board = isInward ? graph.nodes[0].subGraph?.mailroom : graph.mailroom
      #expect(board?.map(\.author) == [isInward ? "Outside" : "Worker"])
    }
  }
}
