import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// Messages, posts and memos run beside each other in the store. Each is told what became of
/// it, not of its neighbour.
@Suite
struct OwnRefusalTests {
  private actor Gate {
    private var isOpen = false
    private(set) var isReached = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
      isReached = true
      guard !isOpen else { return }
      await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
      isOpen = true
      for one in waiting { one.resume() }
      waiting = []
    }

    func reached() async {
      while !isReached { await Task.yield() }
    }
  }

  private func finishedWatcher(in store: GraphStore, _ title: String) async -> UUID {
    let draft = NodeDraft(title: title, loopType: .goalBased, goal: GoalSpec(summary: "done"))
    await store.handle(.createNode(draft))
    await store.handle(.mailroomWatch(on: true, topic: nil, from: draft.id))
    await store.handle(.completeNode(draft.id, result: "done", from: draft.id))
    return draft.id
  }

  @Test
  func aCommandDoesNotGetTheRefusalOfTheOneBesideIt() async throws {
    let gate = Gate()
    let second = LockIsolated<UUID?>(nil)
    let store = GraphStore(
      onSessionAlive: { node, _ in
        if node.id == second.value { await gate.pass() }
        return false
      },
      onAppendMemory: { _, _ in },
      onMailroomEnabled: { true })
    let first = await finishedWatcher(in: store, "First")
    let other = await finishedWatcher(in: store, "Second")
    second.setValue(other)

    let post = Task { await store.handle(.mailroomPost(text: "news", topic: nil, from: nil)) }
    await gate.reached()
    let memo = await store.handle(.memoNode(first, text: "a note", from: nil))
    await gate.open()

    guard case .applied = memo else {
      Issue.record("the memo was told: \(memo)")
      return
    }
    guard case .rejected(let message, _) = await post.value else {
      Issue.record("the post was not told that First isn't live")
      return
    }
    #expect(message.hasPrefix("First isn't live right now"))
  }

  /// Every command ends by typing what is waiting. What does not get in stays on the queue,
  /// so it is no refusal of the command.
  @Test
  func aFollowUpThatDoesNotGetInYetIsNotRefused() async throws {
    let tries = LockIsolated(0)
    let store = GraphStore(
      onDeliverMessage: { _, _, _ in
        tries.withValue { $0 += 1 }
        return false
      },
      onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) },
      onAppendMemory: { _, _ in })
    let target = NodeDraft(title: "Target", loopType: .turnBased, firstInstruction: "Work")
    await store.handle(.createNode(target))

    let sent = await store.handle(
      .messageNode(target.id, text: "later", from: nil, followUp: true))

    #expect(tries.value == 1)
    guard case .applied = sent else {
      Issue.record("the sender was told: \(sent)")
      return
    }
  }

  /// An error, also somebody else's, takes the place of the graph for everyone. The client that
  /// was told it went through prints from that graph.
  @Test
  func aChangeBesideSomebodysErrorStillGetsItsGraph() async throws {
    let gate = Gate()
    let second = LockIsolated<UUID?>(nil)
    let store = GraphStore(
      onSessionAlive: { node, _ in
        if node.id == second.value { await gate.pass() }
        return false
      },
      onAppendMemory: { _, _ in },
      onMailroomEnabled: { true })
    let first = await finishedWatcher(in: store, "First")
    let other = await finishedWatcher(in: store, "Second")
    second.setValue(other)
    let window = Window()
    await store.addConnection(id: window.id, connection: window)
    let opened = await window.events.count

    let post = Task { await store.handle(.mailroomPost(text: "news", topic: nil, from: nil)) }
    await gate.reached()
    let slip = ReplySlip { reply in
      try? await window.sendFrame(JSONEncoder().encode(DaemonEvent.reply(id: window.id, reply)))
    }
    let memo = await store.handle(
      .memoNode(first, text: "a note", from: nil), from: window.id, reply: slip)
    await gate.open()
    _ = await post.value

    guard case .applied = memo else {
      Issue.record("the memo was told: \(memo)")
      return
    }
    let heard = await window.events.dropFirst(opened).prefix(2).map(\.kindName)
    #expect(heard == ["errorOccurred", "graphChanged"])
  }
}
