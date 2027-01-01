import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// `graphcode node done` — the completion report every backend can send (#346).
@Suite
struct NodeDoneTests {
  private struct Fixture {
    let store: GraphStore
    let goalID: UUID
    let peerID: UUID
  }

  private func goalStore(
    backend: CLISessionBackendKind? = nil, predicate: String? = nil,
    predicatePasses: Bool = false, errors: LockIsolated<[String]> = LockIsolated([])
  ) async -> Fixture {
    let store = GraphStore(
      onEvaluatePredicate: { _ in predicatePasses },
      onAnnounceError: { message in errors.withValue { $0.append(message) } })
    await store.handle(
      .createNode(
        NodeDraft(
          title: "Docs", loopType: .goalBased,
          goal: GoalSpec(summary: "The doc reads well", predicate: predicate),
          backend: backend)))
    await store.handle(
      .createNode(
        NodeDraft(
          title: "Ship", loopType: .turnBased, checkDescription: "?", firstInstruction: "Work")))
    let nodes = await store.graph.nodes
    await store.handle(.createEdge(from: nodes[0].id, to: nodes[1].id, spec: EdgeSpec()))
    return Fixture(store: store, goalID: nodes[0].id, peerID: nodes[1].id)
  }

  @Test
  func theLoopReportingItselfDoneResolvesItOnceWithItsResult() async {
    let fixture = await goalStore()

    await fixture.store.handle(
      .completeNode(fixture.goalID, result: "PR #12 merged", from: fixture.goalID))
    await fixture.store.handle(.completeNode(fixture.goalID, result: "again", from: fixture.goalID))

    let graph = await fixture.store.graph
    #expect(graph.nodes[id: fixture.goalID]?.state == .succeeded)
    #expect(graph.nodes[id: fixture.goalID]?.resolution?.basis == .agentReported)
    #expect(graph.nodes[id: fixture.goalID]?.resolution?.detail == "PR #12 merged")
    #expect(graph.edges[0].fireCount == 1)
  }

  @Test
  func aPiLoopWithNoVerdictOfItsOwnResolvesByReportingDone() async throws {
    // pi has no `/goal`, so nothing in its session records a verdict: the report is the
    // only way its predicate-less goal can resolve.
    let fixture = await goalStore(backend: .pi)
    let node = await fixture.store.graph.nodes[id: fixture.goalID]
    #expect(node?.backend == .pi)
    #expect(await GoalVerdictReader.verdict(of: try #require(node), projectPath: nil) == nil)

    await fixture.store.handle(.completeNode(fixture.goalID, result: nil, from: fixture.goalID))

    #expect(
      await fixture.store.graph.nodes[id: fixture.goalID]?.resolution?.basis == .agentReported)
  }

  @Test
  func aHumanAtTheShellMarksItDone() async {
    let fixture = await goalStore()

    await fixture.store.handle(.completeNode(fixture.goalID, result: nil, from: nil))

    #expect(await fixture.store.graph.nodes[id: fixture.goalID]?.resolution?.basis == .human)
  }

  @Test
  func anUnrelatedPeerCannotReportAnotherLoopDone() async {
    let errors = LockIsolated<[String]>([])
    let fixture = await goalStore(errors: errors)

    await fixture.store.handle(.completeNode(fixture.goalID, result: nil, from: fixture.peerID))

    #expect(await fixture.store.graph.nodes[id: fixture.goalID]?.state == .running)
    #expect(errors.value.contains { $0.hasPrefix("done refused:") })
  }

  @Test
  func aFailingPredicateOutranksTheReport() async {
    let checked = LockIsolated(0)
    let store = GraphStore(onEvaluatePredicate: { _ in
      checked.withValue { $0 += 1 }
      return false
    })
    await store.handle(
      .createNode(
        NodeDraft(
          title: "Docs", loopType: .goalBased,
          goal: GoalSpec(summary: "The doc reads well", predicate: "make test"))))
    let goalID = await store.graph.nodes[0].id

    await store.handle(.completeNode(goalID, result: nil, from: goalID))

    #expect(await eventually { checked.value > 0 })
    #expect(await store.graph.nodes[id: goalID]?.state == .running)
  }

  @Test
  func aPassingPredicateResolvesOnTheReportAsThePredicate() async {
    let fixture = await goalStore(predicate: "make test", predicatePasses: true)

    await fixture.store.handle(.completeNode(fixture.goalID, result: nil, from: fixture.goalID))

    #expect(
      await eventually {
        await fixture.store.graph.nodes[id: fixture.goalID]?.resolution?.basis == .predicate
      })
  }

  private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<300 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  @Test
  func onlyAGoalLoopCanBeReportedDone() async {
    let errors = LockIsolated<[String]>([])
    let fixture = await goalStore(errors: errors)

    await fixture.store.handle(.completeNode(fixture.peerID, result: nil, from: nil))

    #expect(await fixture.store.graph.nodes[id: fixture.peerID]?.state != .succeeded)
    #expect(errors.value.contains { $0.contains("is not a goal loop") })
  }

  @Test
  func theVerbTakesTrailingWordsAsTheResult() throws {
    let id = UUID()
    #expect(
      try GraphcodeCommand.parse(["node", "done", "/p", id.uuidString, "merged", "#12"])
        == .completeNode(projectPath: "/p", nodeID: id, result: "merged #12"))
    #expect(
      try GraphcodeCommand.parse(["node", "done", "/p", id.uuidString])
        == .completeNode(projectPath: "/p", nodeID: id, result: nil))
  }

  @Test
  func doneRefusedWhileReopenedGoalDeliveryIsInFlightAndAcceptedAfter() async {
    let work = StoreWork()
    let errors = LockIsolated<[String]>([])
    let deliveryGate = LockIsolated<CheckedContinuation<MessageDelivery, Never>?>(nil)
    let store = GraphStore(
      onDeliverMessage: { _, text, _ in
        guard text.contains("Second goal") else { return .typed }
        return await withCheckedContinuation { continuation in
          deliveryGate.setValue(continuation)
        }
      },
      onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) },
      onSessionLiveness: { _, _ in .live },
      onAnnounceError: { message in errors.withValue { $0.append(message) } },
      work: work)

    await store.handle(
      .createNode(
        NodeDraft(
          title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "First goal"))))
    let goalID = await store.graph.nodes[0].id
    await store.handle(.completeNode(goalID, result: "done 1", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .succeeded)

    await store.handle(.updateNode(goalID, update: NodeUpdate(goalSummary: "Second goal")))
    #expect(await eventually { deliveryGate.value != nil })

    await store.handle(.completeNode(goalID, result: "stale done", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .running)
    #expect(errors.value.contains { $0.contains("new goal has not reached its session yet") })

    deliveryGate.withValue {
      $0?.resume(returning: .typed)
      $0 = nil
    }
    #expect(await eventually { work.names.isEmpty })

    await store.handle(.completeNode(goalID, result: "done 2", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .succeeded)
    #expect(await store.graph.nodes[id: goalID]?.resolution?.detail == "done 2")
  }

  @Test
  func doneAcceptedAfterReopenedGoalDeliveryIsDroppedForGood() async {
    let work = StoreWork()
    let errors = LockIsolated<[String]>([])
    let reopenLivenessChecks = LockIsolated<Int?>(nil)
    let resumeGate = LockIsolated<CheckedContinuation<Bool, Never>?>(nil)
    let store = GraphStore(
      onDeliverMessage: { _, _, _ in .typed },
      onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) },
      onSessionLiveness: { _, _ in
        reopenLivenessChecks.withValue { count in
          guard let current = count else { return .live }
          count = current + 1
          return current == 0 ? .live : .absent
        }
      },
      onResumeSession: { _, _ in
        await withCheckedContinuation { continuation in
          resumeGate.setValue(continuation)
        }
      },
      onAnnounceError: { message in errors.withValue { $0.append(message) } },
      work: work)

    await store.handle(
      .createNode(
        NodeDraft(
          title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "First goal"))))
    let goalID = await store.graph.nodes[0].id
    await store.handle(.completeNode(goalID, result: "done 1", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .succeeded)

    reopenLivenessChecks.setValue(0)
    await store.handle(.updateNode(goalID, update: NodeUpdate(goalSummary: "Second goal")))
    #expect(await eventually { resumeGate.value != nil })

    await store.handle(.completeNode(goalID, result: "early done", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .running)
    #expect(errors.value.contains { $0.contains("new goal has not reached its session yet") })

    resumeGate.withValue {
      $0?.resume(returning: false)
      $0 = nil
    }
    #expect(await eventually { work.names.isEmpty })

    await store.handle(.completeNode(goalID, result: "done after drop", from: goalID))
    #expect(await store.graph.nodes[id: goalID]?.state == .succeeded)
    #expect(await store.graph.nodes[id: goalID]?.resolution?.detail == "done after drop")
  }
}
