import Foundation
import IdentifiedCollections
import MailroomKit
import Testing

@testable import GraphcodeKit

private actor SettleWorld {
  var presence = Presence.idle
  private(set) var delivered: [String] = []
  private(set) var launches = 0
  private(set) var checks = 0
  private var gate: CheckedContinuation<Void, Never>?
  private var blocks: Bool
  private(set) var isBlocked = false

  init(blocking: Bool = false) { blocks = blocking }

  func set(_ presence: Presence) { self.presence = presence }
  func launch() { launches += 1 }
  func check() { checks += 1 }

  func deliver(_ text: String) async -> Bool {
    if blocks {
      isBlocked = true
      await withCheckedContinuation { gate = $0 }
    }
    delivered.append(text)
    return true
  }

  func unblock() {
    blocks = false
    gate?.resume()
    gate = nil
  }
}

/// A project that is about to change its owner: its store ends what it does, and is then done.
@Suite
struct GraphStoreSettleTests {
  private let target = LoopNode(title: "Target", loopType: .turnBased, checkDescription: "?")
  private let path = "/tmp/settle"

  private func goal(_ title: String, _ predicate: String = "check") -> LoopNode {
    var goal = GoalSpec(summary: title, predicate: predicate)
    goal.pollIntervalSeconds = 1
    return LoopNode(title: title, loopType: .goalBased, goal: goal, state: .running)
  }

  private func composite(_ title: String, _ nodes: [LoopNode]) -> LoopNode {
    LoopNode(
      title: title, loopType: .composite,
      subGraph: LoopGraph(
        project: ProjectRef(path: title, name: title),
        nodes: IdentifiedArray(uniqueElements: nodes)),
      pilotState: .piloted, state: .running)
  }

  private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-settle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await RemoteDaemons.$rampOverride.withValue(true) { try await body(directory) }
  }

  private func store(
    _ directory: URL, _ world: SettleWorld, _ nodes: [LoopNode],
    deadline: Duration = .seconds(45), launches: (@Sendable () -> Bool)? = nil,
    check: (@Sendable () async -> PredicateOutcome?)? = nil
  ) -> GraphStore {
    let writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory))
    return GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: path, name: "p"),
        nodes: IdentifiedArray(uniqueElements: nodes)),
      deliveryDeadline: deadline,
      onGraphChanged: { writer.save($0) },
      onSaveDurably: { writer.saveDurably($0, completion: $1) },
      onEnsureSession: { _, _ in Task { await world.launch() } },
      onHasSessionWork: launches,
      onCheckPredicate: { _ in
        await world.check()
        return await check?() ?? PredicateOutcome(passed: false)
      },
      onDeliverMessage: { _, text, _ in MessageDelivery(await world.deliver(text)) },
      onReadPresence: { _, _ in
        PresenceReading(presence: await world.presence, confidence: .reported)
      },
      onMailroomEnabled: { true },
      followUpPollInterval: .milliseconds(20))
  }

  private func onDisk(_ directory: URL) -> LoopGraph? {
    ProjectPersistence(baseDirectory: directory).loadGraph(path: path)
  }

  private func wait(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  @Test
  func aMessageBeingTypedIsFinishedFirst() async throws {
    try await withDirectory { directory in
      let world = SettleWorld(blocking: true)
      let store = store(directory, world, [target])
      _ = await store.handle(.messageNode(target.id, text: "hello", from: nil, followUp: nil))
      #expect(await wait { await world.isBlocked })
      let settling = Task { try await store.settle(within: .seconds(5)) }
      try await Task.sleep(for: .milliseconds(100))
      #expect(onDisk(directory)?.savedMail == nil)
      await world.unblock()
      try await settling.value
      #expect(await world.delivered.count == 1)
    }
  }

  /// Its sender gave up on it, but it can still arrive.
  @Test
  func aMessageGivenUpAfterItsDeadlineIsStillWaitedFor() async throws {
    try await withDirectory { directory in
      let world = SettleWorld(blocking: true)
      let store = store(directory, world, [target], deadline: .milliseconds(50))
      _ = await store.handle(.messageNode(target.id, text: "slow", from: nil, followUp: nil))
      #expect(await wait { await world.isBlocked })
      try await Task.sleep(for: .milliseconds(200))
      await #expect(throws: HandoverFailure.self) {
        try await store.settle(within: .milliseconds(200))
      }
      await world.unblock()
      try await store.settle(within: .seconds(5))
      #expect(await world.delivered.count == 1)
    }
  }

  @Test
  func aLaunchUnderWayIsWaitedFor() async throws {
    try await withDirectory { directory in
      let launches = Counter()
      launches.add()
      let store = store(
        directory, SettleWorld(), [target], launches: { launches.value == 1 })
      do {
        try await store.settle(within: .milliseconds(200))
        Issue.record("it settled during a launch")
      } catch {
        #expect("\(error)".contains("a session being started or ended"))
      }
      launches.add()
      try await store.settle(within: .seconds(5))
    }
  }

  @Test
  func mailForABusyLoopIsOnTheDiskWithTheGraph() async throws {
    try await withDirectory { directory in
      let world = SettleWorld()
      await world.set(.busy)
      let store = store(directory, world, [target])
      _ = await store.handle(.messageNode(target.id, text: "later", from: nil, followUp: true))
      try await store.settle(within: .seconds(5))
      #expect(onDisk(directory)?.savedMail?.followUps.map(\.text) == ["[graphcode] later"])
      await world.set(.idle)
      try await Task.sleep(for: .milliseconds(200))
      #expect(await world.delivered.isEmpty)
      #expect(onDisk(directory)?.savedMail?.followUps.count == 1)
    }
  }

  /// At the top and inside a composite in a composite.
  @Test(arguments: [0, 1, 2])
  func aCheckThatTakesMinutesIsGivenUp(depth: Int) async throws {
    try await withDirectory { directory in
      let world = SettleWorld()
      let loop = goal("Goal")
      var node = loop
      for level in 0..<depth { node = composite("c\(level)", [node]) }
      let store = store(directory, world, [node]) {
        try? await Task.sleep(for: .seconds(300))
        return PredicateOutcome(passed: true)
      }
      await store.ensureUnattendedSessions()
      #expect(await wait { await world.checks == 1 })
      let started = ContinuousClock.now
      try await store.settle(within: .seconds(20))
      #expect(ContinuousClock.now - started < .seconds(5))
      try await Task.sleep(for: .milliseconds(200))
      let left = onDisk(directory)?.nodesAtAnyDepth.first { $0.id == loop.id }
      #expect(left?.state == .running)
      #expect(await store.graph.nodesAtAnyDepth.first { $0.id == loop.id }?.isResolved == false)
    }
  }

  @Test
  func nothingStartsOnceItHasSettled() async throws {
    try await withDirectory { directory in
      let world = SettleWorld()
      let timed = LoopNode(
        title: "Timed", loopType: .timeBased, triggerPrompt: "look",
        heartbeatIntervalSeconds: 10, state: .running)
      let store = store(
        directory, world,
        [target, goal("Top"), timed, composite("Outer", [composite("Inner", [goal("Deep")])])])
      await store.ensureUnattendedSessions()
      #expect(await wait { await world.checks >= 2 })
      try await store.settle(within: .seconds(5))
      try await Task.sleep(for: .milliseconds(50))
      let (launches, checks) = (await world.launches, await world.checks)
      let saved = onDisk(directory)

      await store.ensureUnattendedSessionsAlive()
      await store.ensureUnattendedSessions()
      await store.pollPresence()
      await store.deliverHeartbeat(timed.id)
      await store.evaluateGoal(goal("Top").id)
      let late = await store.handle(.memoNode(target.id, text: "late", from: nil))
      guard case .rejected = late else {
        Issue.record("a command was applied after the store had settled")
        return
      }
      try await Task.sleep(for: .seconds(2.5))

      #expect(await world.launches == launches)
      #expect(await world.checks == checks)
      #expect(await world.delivered.isEmpty)
      #expect(onDisk(directory) == saved)
    }
  }

  @Test
  func workThatDoesNotEndIsNamedAndTheProjectGoesOn() async throws {
    try await withDirectory { directory in
      let world = SettleWorld(blocking: true)
      let loop = goal("Goal")
      let store = store(directory, world, [target, loop])
      await store.ensureUnattendedSessions()
      _ = await store.handle(.messageNode(target.id, text: "hello", from: nil, followUp: nil))
      #expect(await wait { await world.isBlocked })
      let started = ContinuousClock.now
      do {
        try await store.settle(within: .milliseconds(400))
        Issue.record("it settled with a message still being typed")
      } catch {
        #expect("\(error)".contains("a message being typed"))
      }
      #expect(ContinuousClock.now - started < .seconds(3))

      let checks = await world.checks
      #expect(await wait { await world.checks > checks })
      let answer = await store.handle(.memoNode(target.id, text: "still here", from: nil))
      guard case .applied = answer else {
        Issue.record("the store no longer takes commands")
        return
      }
      await world.unblock()
      #expect(await wait { await world.delivered.count == 1 })
      try await store.settle(within: .seconds(5))
    }
  }

  @Test
  func aDetachedLaunchCountsFromTheMomentItIsAskedFor() async {
    let work = DetachedSessionWork()
    let launches = (0..<3).map { _ in SettleWorld(blocking: true) }
    for (launch, project) in zip(launches, ["/a", "/a", "/b"]) {
      work.run(project) { _ = await launch.deliver("") }
    }
    #expect(work.isRunning("/a"))
    #expect(work.isRunning("/b"))
    for launch in launches { #expect(await wait { await launch.isBlocked }) }
    await launches[0].unblock()
    try? await Task.sleep(for: .milliseconds(100))
    #expect(work.isRunning("/a"))
    await launches[1].unblock()
    #expect(await wait { !work.isRunning("/a") })
    #expect(work.isRunning("/b"))
    await launches[2].unblock()
    #expect(await wait { !work.isRunning("/b") })
  }
}
