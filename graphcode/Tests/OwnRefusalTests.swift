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

  /// A store where a follow-up to a finished loop is refused and then waits for `gate`, which
  /// holds the save of the queue behind it.
  private func refusingBehind(_ gate: Gate) async -> (store: GraphStore, first: UUID) {
    // Until all is made ready no save succeeds, so that there is still one to hold.
    let isReady = LockIsolated(false)
    let isHeld = LockIsolated(false)
    let store = GraphStore(
      onSaveDurably: { _, done in
        guard isReady.value else { return done(false) }
        let isFirst = isHeld.withValue { held in
          defer { held = true }
          return !held
        }
        Task {
          if isFirst { await gate.pass() }
          done(true)
        }
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onSessionAlive: { _, _ in false },
      onAppendMemory: { _, _ in },
      onMailroomEnabled: { true },
      mailSaveDeadline: .seconds(30))
    let first = await finishedWatcher(in: store, "First")
    let busy = NodeDraft(title: "Busy", loopType: .turnBased, firstInstruction: "Work")
    await store.handle(.createNode(busy))
    await store.handle(.messageNode(busy.id, text: "later", from: nil, followUp: true))
    isReady.setValue(true)
    return (store, first)
  }

  @Test
  func aCommandDoesNotGetTheRefusalOfTheOneBesideIt() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let gate = Gate()
      let (store, first) = await refusingBehind(gate)

      let send = Task {
        await store.handle(.messageNode(first, text: "news", from: nil, followUp: true))
      }
      await gate.reached()
      let memo = await store.handle(.memoNode(first, text: "a note", from: nil))
      await gate.open()

      guard case .applied = memo else {
        Issue.record("the memo was told: \(memo)")
        return
      }
      guard case .rejected(let message, _) = await send.value else {
        Issue.record("the sender was not told that First isn't live")
        return
      }
      #expect(message.hasPrefix("First isn't live right now"))
    }
  }

  /// The post is on the board, so nobody hears an error, also not a client that asked for no
  /// reply and takes the first graph or error for the answer.
  @Test(arguments: [["First"], ["First", "Second"]])
  func aPostIsPostedThoughSomeWhoWatchAreNotLive(titles: [String]) async throws {
    let staged = LockIsolated<[UUID: String]>([:])
    let store = GraphStore(
      onSessionAlive: { _, _ in false },
      onAppendMemory: { id, text in staged.withValue { $0[id] = text } },
      onMailroomEnabled: { true })
    var watchers: [UUID] = []
    for title in titles { watchers.append(await finishedWatcher(in: store, title)) }
    let (window, bystander) = (Window(), Window())
    for one in [window, bystander] { await store.addConnection(id: one.id, connection: one) }
    let opened = await window.events.count
    let given = LockIsolated<[OwnReply]>([])

    let post = await store.handle(
      .mailroomPost(text: "news", topic: nil, from: nil), from: window.id,
      reply: ReplySlip { reply in given.withValue { $0.append(reply) } })

    guard case .applied(let graph) = post else {
      Issue.record("the post was told: \(post)")
      return
    }
    #expect(graph.mailroom.map(\.body) == ["news"])
    #expect(await window.events.dropFirst(opened).map(\.kindName) == ["graphChanged"])
    #expect(await bystander.errors.isEmpty)
    for id in watchers { #expect(staged.value[id]?.contains("news") == true) }
    guard case .accepted(nil, let note?) = given.value.first, given.value.count == 1 else {
      Issue.record("\(given.value)")
      return
    }
    #expect(note.hasPrefix(titles.joined(separator: ", ") + " "))
    #expect(note.contains("live right now"))
  }

  @Test
  func aPostThatIsNotMadeIsStillRefused() async throws {
    let store = GraphStore(
      onSessionAlive: { _, _ in false }, onAppendMemory: { _, _ in }, onMailroomEnabled: { true })
    _ = await finishedWatcher(in: store, "First")
    let given = LockIsolated<[OwnReply]>([])
    let post = await store.handle(
      .mailroomPost(text: " ", topic: nil, from: nil), from: nil,
      reply: ReplySlip { reply in given.withValue { $0.append(reply) } })
    guard case .rejected = post else {
      Issue.record("an empty post was told: \(post)")
      return
    }
    #expect(given.value == [.refused("mail post refused: empty note")])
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
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let gate = Gate()
      let (store, first) = await refusingBehind(gate)
      let window = Window()
      await store.addConnection(id: window.id, connection: window)
      let opened = await window.events.count

      let send = Task {
        await store.handle(.messageNode(first, text: "news", from: nil, followUp: true))
      }
      await gate.reached()
      let slip = ReplySlip { reply in
        try? await window.sendFrame(JSONEncoder().encode(DaemonEvent.reply(id: window.id, reply)))
      }
      let memo = await store.handle(
        .memoNode(first, text: "a note", from: nil), from: window.id, reply: slip)
      let heard = await window.events.dropFirst(opened).prefix(2).map(\.kindName)
      await gate.open()
      _ = await send.value

      guard case .applied = memo else {
        Issue.record("the memo was told: \(memo)")
        return
      }
      #expect(heard == ["errorOccurred", "graphChanged"])
    }
  }
}
