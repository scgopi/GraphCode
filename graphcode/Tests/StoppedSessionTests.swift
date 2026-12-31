import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@Suite
struct StoppedSessionTests {
  private struct Harness {
    let store: GraphStore
    let id: UUID
    let ended: LockIsolated<[UUID]>
    let ensured: LockIsolated<[UUID]>
  }

  private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<300 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  private func stoppedHarness(
    backend: CLISessionBackendKind = .nod,
    loopType: LoopType = .goalBased,
    presence: @escaping @Sendable () -> PresenceReading? = {
      PresenceReading(presence: .idle, confidence: .reported)
    },
    clients: @escaping @Sendable () -> Int? = { 0 },
    restsAtPrompt: @escaping @Sendable () -> Bool = { true },
    grace: Duration? = nil
  ) -> Harness {
    let ended = LockIsolated<[UUID]>([])
    let ensured = LockIsolated<[UUID]>([])
    let node = LoopNode(
      title: "Worker", loopType: loopType,
      goal: loopType == .goalBased ? GoalSpec(summary: "Do work") : nil,
      backend: backend, state: .stopped)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onEnsureSession: { target, _ in ensured.withValue { $0.append(target.id) } },
      onReadPresence: { _, _ in presence() ?? .absent },
      onEndSession: { target, _ in
        ended.withValue { $0.append(target.id) }
        return true
      },
      onAttachedClients: { _, _ in clients() },
      onRestsAtPrompt: { _, _ in restsAtPrompt() },
      onResolvedSessionGrace: { grace })
    return Harness(store: store, id: node.id, ended: ended, ensured: ensured)
  }

  @Test(arguments: [CLISessionBackendKind.nod, .claudeCode, .codex, .copilotCLI])
  func aStoppedLoopEndsAfterTwoConfirmedIdleReadings(backend: CLISessionBackendKind) async {
    let harness = stoppedHarness(backend: backend)

    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value.isEmpty)

    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value == [harness.id])
    #expect(await harness.store.graph.nodes[id: harness.id]?.state == .stopped)
  }

  @Test(arguments: [true, false])
  func aStoppedCopilotLoopEndsOnlyWhenItsLogRestsAtPrompt(rests: Bool) async {
    let harness = stoppedHarness(
      backend: .copilotCLI,
      presence: { PresenceReading(presence: .awaitingInput, confidence: .scanned) },
      restsAtPrompt: { rests })

    await harness.store.endResolvedSession(harness.id)
    await harness.store.endResolvedSession(harness.id)

    #expect(harness.ended.value == (rests ? [harness.id] : []))
  }

  @Test
  func aStopStillUnderWayOrWithAnOpenPaneIsNeverCutOff() async {
    let reading = LockIsolated(PresenceReading(presence: .busy, confidence: .reported))
    let clients = LockIsolated(1)
    let ended = LockIsolated<[UUID]>([])
    let node = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "Do work"),
      backend: .nod, state: .running)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onDeliverMessage: { _, _, _ in .typed },
      onReadPresence: { _, _ in reading.value },
      onEndSession: { target, _ in
        ended.withValue { $0.append(target.id) }
        return true
      },
      onAttachedClients: { _, _ in clients.value },
      onResolvedSessionGrace: { .milliseconds(10) })
    let id = node.id
    await store.handle(.stopNode(id))

    try? await Task.sleep(for: .milliseconds(60))
    #expect(ended.value.isEmpty)

    reading.setValue(PresenceReading(presence: .idle, confidence: .reported))
    try? await Task.sleep(for: .milliseconds(60))
    #expect(ended.value.isEmpty)

    clients.setValue(0)
    #expect(await eventually { ended.value == [id] })
    #expect(await store.graph.nodes[id: id]?.state == .stopped)
  }

  @Test(arguments: [LoopType.goalBased, .timeBased, .sketch, .turnBased])
  func aLoopAlreadyStoppedAtDaemonStartIsScheduledToEndWithoutRestarting(
    loopType: LoopType
  ) async {
    let harness = stoppedHarness(
      backend: .nod, loopType: loopType, grace: .milliseconds(10))

    await harness.store.ensureUnattendedSessions()

    #expect(await eventually { harness.ended.value == [harness.id] })
    #expect(harness.ensured.value.isEmpty)
    #expect(await harness.store.graph.nodes[id: harness.id]?.state == .stopped)
  }

  @Test
  func openingAStoppedLoopWithNoSessionResumesItWithoutTheGoal() async {
    let resumed = LockIsolated<[LoopNode]>([])
    let node = LoopNode(
      title: "Docs", loopType: .goalBased, goal: GoalSpec(summary: "Write it"),
      backend: .nod, state: .stopped)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onSessionAlive: { _, _ in false },
      onResumeSession: { target, _ in
        resumed.withValue { $0.append(target) }
        return true
      })

    await store.handle(.resumeSession(node.id))

    #expect(resumed.value.map(\.id) == [node.id])
    #expect(resumed.value.first?.sessionPrompt?.contains("Write it") == false)
    #expect(await store.graph.nodes[id: node.id]?.state == .stopped)
  }

  @Test
  func aMessageToAnOpenStoppedLoopArrivesAndPostponesTheEnd() async {
    let delivered = LockIsolated<[String]>([])
    let ended = LockIsolated<[UUID]>([])
    let node = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "Do work"),
      backend: .nod, state: .stopped)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onDeliverMessage: { _, text, _ in
        delivered.withValue { $0.append(text) }
        return .typed
      },
      onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) },
      onSessionAlive: { _, _ in true },
      onEndSession: { target, _ in
        ended.withValue { $0.append(target.id) }
        return true
      },
      onAttachedClients: { _, _ in 0 })

    await store.endResolvedSession(node.id)
    #expect(ended.value.isEmpty)

    await store.handle(.messageNode(node.id, text: "one more thing", from: nil, followUp: false))
    await store.finishSessionTyping()
    #expect(delivered.value == ["[graphcode] one more thing"])

    // The message voided the first quiet reading, so the next reading does not end it yet.
    await store.endResolvedSession(node.id)
    #expect(ended.value.isEmpty)

    // Two fresh quiet readings end it.
    await store.endResolvedSession(node.id)
    #expect(ended.value == [node.id])
  }

  @Test
  func aMessageToAnEndedStoppedLoopStaysInMemoryUntilAPersonOpensIt() async {
    let resumed = LockIsolated<[LoopNode]>([])
    let memory = LockIsolated<[String]>([])
    let errors = LockIsolated<[String]>([])
    let node = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "Do work"),
      backend: .nod, state: .stopped)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onSessionAlive: { _, _ in false },
      onResumeSession: { target, _ in
        resumed.withValue { $0.append(target) }
        return true
      },
      onAppendMemory: { _, entry in memory.withValue { $0.append(entry) } },
      onAnnounceError: { message in errors.withValue { $0.append(message) } })

    await store.handle(.messageNode(node.id, text: "check this", from: nil, followUp: false))
    await store.handle(.broadcastMessage(text: "for everyone", from: nil))
    await store.finishSessionTyping()

    #expect(resumed.value.isEmpty)
    #expect(
      errors.value.contains {
        $0.contains("isn't live right now — message staged to its memory")
      })
    #expect(memory.value.contains { $0 == "while you were away: [graphcode] check this" })
    #expect(memory.value.contains { $0 == "while you were away: [graphcode] for everyone" })

    await store.handle(.resumeSession(node.id))

    #expect(resumed.value.map(\.id) == [node.id])
    #expect(resumed.value.first?.sessionPrompt?.contains("Do work") == false)
    #expect(await store.graph.nodes[id: node.id]?.state == .stopped)
    #expect(memory.value.contains { $0 == "while you were away: [graphcode] check this" })
  }
}
