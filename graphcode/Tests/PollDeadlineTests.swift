import ConcurrencyExtras
import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// Only the presence read had a deadline, so a slow activity, summary or goal-verdict read
/// held the poll, or the goal's timer, for as long as it took (issue #1138).
@Suite
struct PollDeadlineTests {
  private static let slow: Duration = .seconds(3)
  private static let deadline: Duration = .milliseconds(100)

  private func loop(_ title: String, activity: String? = nil) -> LoopNode {
    LoopNode(
      title: title, loopType: .goalBased, goal: GoalSpec(summary: title),
      activity: activity, presence: PresenceReading(presence: .busy, confidence: .reported),
      state: .running)
  }

  private func graph(_ nodes: [LoopNode]) -> LoopGraph {
    LoopGraph(
      project: ProjectRef(path: "/tmp/polldeadline", name: "polldeadline"),
      nodes: .init(uniqueElements: nodes))
  }

  @Test
  func aSlowActivityReadKeepsTheLastAnswerAndLetsThePollGoOn() async {
    let nodes = [loop("Slow", activity: "running make"), loop("Quick")]
    let finished = LockIsolated(false)
    let store = GraphStore(
      graph: graph(nodes),
      onReadActivity: { node, _ in
        guard node.id == nodes[0].id else { return "reading a file" }
        try? await Task.sleep(for: Self.slow)
        finished.setValue(!Task.isCancelled)
        return nil
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      presenceReadDeadline: Self.deadline)

    await store.handle(.refreshUsage)

    let after = await store.graph
    #expect(after.nodes[id: nodes[0].id]?.activity == "running make")
    #expect(after.nodes[id: nodes[1].id]?.activity == "reading a file")
    #expect(!finished.value)
  }

  @Test
  func aSlowSummaryIsReadAgainOnTheNextPoll() async throws {
    let node = loop("Slow")
    let transcript = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("poll-deadline-\(UUID().uuidString)")
    try Data("beat".utf8).write(to: transcript)
    defer { try? FileManager.default.removeItem(at: transcript) }
    let finished = LockIsolated(false)
    let store = GraphStore(
      graph: graph([node]),
      onReadSummary: { node, _ in
        _ = await TranscriptFreshness.shared.hasChanged(transcript, forNode: node.id)
        try? await Task.sleep(for: Self.slow)
        finished.setValue(!Task.isCancelled)
        return nil
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      presenceReadDeadline: Self.deadline)

    await store.handle(.refreshUsage)

    #expect(!finished.value)
    #expect(await TranscriptFreshness.shared.hasChanged(transcript, forNode: node.id))
  }

  @Test
  func aSlowGoalVerdictLeavesTheGoalOpen() async {
    let node = loop("Slow")
    let finished = LockIsolated(false)
    let store = GraphStore(
      graph: graph([node]),
      onReadGoalVerdict: { _, _ in
        try? await Task.sleep(for: Self.slow)
        finished.setValue(!Task.isCancelled)
        return GoalVerdict(met: true)
      },
      presenceReadDeadline: Self.deadline)

    await store.evaluateGoal(node.id)

    #expect(await store.graph.nodes[id: node.id]?.isResolved == false)
    #expect(!finished.value)
  }
}
