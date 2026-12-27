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

  private let reading = SummaryReading(beats: [
    SummaryBeat(
      id: "beat", at: Date(timeIntervalSince1970: 1), pass: 1, kind: .reading, text: "Hello")
  ])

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
  func aTranscriptMarkedSeenAfterTheDeadlineIsStillReadAgain() async throws {
    let node = loop("Slow")
    let transcript = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("poll-deadline-\(UUID().uuidString)")
    try Data("beat".utf8).write(to: transcript)
    defer { try? FileManager.default.removeItem(at: transcript) }
    let marked = LockIsolated(false)
    let store = GraphStore(
      graph: graph([node]),
      onReadSummary: { node, _ in
        while !Task.isCancelled { await Task.yield() }
        await Task.detached { try? await Task.sleep(for: .milliseconds(200)) }.value
        _ = await TranscriptFreshness.shared.hasChanged(transcript, forNode: node.id)
        marked.setValue(true)
        return nil
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      presenceReadDeadline: Self.deadline)

    await store.handle(.refreshUsage)
    #expect(!marked.value)
    for _ in 0..<100 where !marked.value { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))

    #expect(marked.value)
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

  @Test(arguments: CLISessionBackendKind.allCases)
  func aReadThatFinishesInTimeIsUnchanged(backend: CLISessionBackendKind) async {
    var node = loop("Quick")
    node.backend = backend
    let id = node.id
    let verdict = GoalVerdict(met: true, detail: "\(backend) is done")
    let store = GraphStore(
      graph: graph([node]),
      onReadActivity: { node, path in "\(node.backend) in \(path ?? "-")" },
      onReadSummary: { [reading] _, _ in reading },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onReadGoalVerdict: { node, _ in node.backend == backend ? verdict : nil })

    await store.handle(.refreshUsage)

    let polled = await store.graph.nodes[id: id]
    #expect(polled?.activity == "\(backend) in /tmp/polldeadline")
    #expect(polled?.summary == LoopSummary().merging(reading))

    await store.evaluateGoal(id)
    #expect(await store.graph.nodes[id: id]?.resolution?.detail == verdict.detail)
  }

  @Test
  func oneStuckSummaryDoesNotKeepTheOthersFromLanding() async {
    let nodes = [loop("Stuck"), loop("Quick")]
    let store = GraphStore(
      graph: graph(nodes),
      onReadSummary: { [reading] node, _ in
        if node.id == nodes[0].id { try? await Task.sleep(for: Self.slow) }
        return Task.isCancelled ? nil : reading
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      presenceReadDeadline: Self.deadline)
    let started = ContinuousClock.now

    await store.handle(.refreshUsage)

    #expect(ContinuousClock.now - started < Self.slow)
    #expect(await store.graph.nodes[id: nodes[1].id]?.summary != nil)
    #expect(await store.graph.nodes[id: nodes[0].id]?.summary == nil)
  }

  @Test
  func aSlowRemoteReadIsLoggedEndsItsDialAndIsAskedAgain() async throws {
    let node = loop("Remote")
    let pidFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("poll-deadline-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: pidFile) }
    let quoted = RemoteProjectLocation.shellQuoted(pidFile.path)
    let dials = LockIsolated(0)
    let lines = LockIsolated<[String]>([])
    let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
    defer { DaemonLog.shared.untap(tap) }
    let store = GraphStore(
      graph: graph([node]),
      onReadSummary: { [reading] _, _ in
        dials.withValue { $0 += 1 }
        guard dials.value == 1 else { return reading }
        _ = await RemoteTranscriptProbe.run(
          ["/bin/sh", "-c", "echo $$ > \(quoted); exec sleep 60"], timeout: .seconds(60))
        return nil
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      presenceReadDeadline: .seconds(1))

    await store.handle(.refreshUsage)

    let text = try String(contentsOf: pidFile, encoding: .utf8)
    let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(kill(pid, 0) != 0)
    #expect(
      lines.value.contains {
        $0.contains("read-stall") && $0.contains("summary") && $0.contains(node.id.uuidString)
      })

    await store.handle(.refreshUsage)
    #expect(await store.graph.nodes[id: node.id]?.summary != nil)
  }
}
