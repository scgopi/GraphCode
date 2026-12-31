import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// A message to a loop whose program or session crashed waits for the session, and brings the
/// conversation back when it was addressed to that loop alone.
@Suite(WithoutHosts())
struct WaitingForSessionTests {
  private final class Session: @unchecked Sendable {
    let liveness = LockIsolated<SessionLiveness>(.absent)
    let reading = LockIsolated(PresenceReading(presence: .idle, confidence: .reported))
    let revival = LockIsolated(GraphStore.Revival.resumed)
    let reviveTakes = LockIsolated<Duration>(.zero)
    let events = LockIsolated<[String]>([])
    let memory = LockIsolated<[String]>([])
    let saved = LockIsolated<LoopGraph?>(nil)
    let mostCopies = LockIsolated(0)
    let showsDialog = LockIsolated(false)
    let peerIsLive = LockIsolated(true)
    let answers = LockIsolated(true)
    let lostAnswers = LockIsolated(0)
    let typingTakes = LockIsolated<Duration>(.zero)
    let ids = LockIsolated<[UUID?]>([])
    let node: LoopNode
    let peer = LoopNode(
      title: "Peer", loopType: .turnBased, checkDescription: "ok", state: .running)

    init(
      _ loopType: LoopType = .sketch, state: LoopState = .running,
      backend: CLISessionBackendKind = .claudeCode, prompt: String? = nil,
      of earlier: Session? = nil
    ) {
      node =
        earlier?.node
        ?? LoopNode(
          title: "Main", loopType: loopType, firstInstruction: prompt,
          goal: loopType == .goalBased ? GoalSpec(summary: "Write it") : nil,
          backend: backend, state: state)
    }

    func store(
      path: String = "/tmp/waiting", edges: [LoopEdge] = [], from graph: LoopGraph? = nil,
      retries: [Duration] = [.milliseconds(30), .milliseconds(30), .milliseconds(30)]
    ) async -> GraphStore {
      var timing = GraphStore.WakeTiming()
      timing.resumeDeadline = .seconds(5)
      timing.readyDeadline = .milliseconds(200)
      timing.settle = .milliseconds(20)
      timing.unknownDeadline = .milliseconds(100)
      timing.poll = .milliseconds(5)
      let isRemote = RemoteProjectLocation.parse(projectPath: path) != nil
      let store = GraphStore(
        graph: graph
          ?? LoopGraph(
            project: ProjectRef(path: path, name: "waiting"), nodes: [node, peer],
            edges: .init(uniqueElements: edges)),
        wakeTiming: timing,
        onSaveDurably: { [self] graph, done in
          saved.setValue(graph)
          let mail = graph.savedMail ?? SavedMail()
          let texts = mail.sends.map(\.text) + mail.followUps.map(\.text)
          let copies = Dictionary(grouping: texts) { $0 }.values.map(\.count).max() ?? 0
          mostCopies.withValue { $0 = max($0, copies) }
          done(true)
        },
        onEnsureSession: { [self] node, _ in note("ensure \(node.title)") },
        onDeliverMessage: { [self] target, text, _ in
          guard target.id == node.id else {
            note("to \(target.title): \(text)")
            return .typed
          }
          ids.withValue { $0.append(MessageID.current) }
          guard liveness.value == .live, answers.value else { return .notTyped }
          let id = MessageID.current
          if let id, lostAnswers.value > 0 {
            lostAnswers.withValue { $0 -= 1 }
            MessageID.noteLostAnswer(to: id)
            return .notTyped
          }
          if let id { MessageID.noteAnswer(to: id) }
          try? await Task.sleep(for: typingTakes.value)
          note(text)
          return .typed
        },
        onReadPresence: { [self] target, _ in
          guard target.id == node.id else {
            return PresenceReading(presence: .idle, confidence: .reported)
          }
          switch liveness.value {
          case .live: return reading.value
          case .absent: return .absent
          case .unknown: return .unknown
          }
        },
        onSessionLiveness: { [self] target, _ in
          target.id != node.id
            ? (peerIsLive.value ? .live : .absent) : isRemote ? .absent : liveness.value
        },
        onResumeSession: { [self] _, _ in
          note("start")
          liveness.setValue(.live)
          return true
        },
        onReviveSession: { [self] _, _ in
          note("resume")
          try? await Task.sleep(for: reviveTakes.value)
          if revival.value == .resumed { liveness.setValue(.live) }
          return revival.value
        },
        onShowsDialog: { [self] _, _ in showsDialog.value },
        onAppendMemory: { [self] _, entry in memory.withValue { $0.append(entry) } })
      await store.setHeldRetries(retries)
      return store
    }

    func note(_ event: String) { events.withValue { $0.append(event) } }

    func send(_ texts: String..., to store: GraphStore, followUp: Bool = false) async {
      for text in texts {
        await store.handle(.messageNode(node.id, text: text, from: peer.id, followUp: followUp))
      }
      await store.finishSessionTyping()
    }

    var typed: [String] {
      events.value.filter { $0.hasPrefix("[graphcode]") }.map {
        $0.replacingOccurrences(of: "[graphcode] Peer: ", with: "")
      }
    }

    func count(_ event: String) -> Int { events.value.count { $0 == event } }

    func wait(until condition: @Sendable () -> Bool) async {
      for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }
  }

  @Test(arguments: [
    CLISessionBackendKind.claudeCode, .copilotCLI, .codex, .antigravity, .nod,
  ])
  func aCrashedAttendedLoopIsResumedAndHearsEverythingOnceInOrder(
    backend: CLISessionBackendKind
  ) async {
    let session = Session(backend: backend, prompt: "Say hello")
    await session.send("one", "two", "three", to: await session.store())
    #expect(session.count("resume") == 1)
    #expect(session.count("start") == 0)
    #expect(session.typed == ["one", "two", "three"])
    #expect(session.memory.value.allSatisfy { !$0.contains("while you were away") })
  }

  @Test
  func aRemoteLoopIsResumedWhenItsHostSaysTheSessionIsGone() async {
    let session = Session()
    await session.send("one", to: await session.store(path: "ssh://dev@box/srv/app"))
    #expect(session.events.value == ["resume", "[graphcode] Peer: one"])
  }

  @Test
  func nothingIsStartedWhileTheSessionIsUnknown() async {
    let session = Session()
    session.liveness.setValue(.unknown)
    let store = await session.store(retries: [.milliseconds(20), .milliseconds(20)])
    await session.send("one", to: store)
    #expect(session.events.value.isEmpty)
    #expect(session.saved.value?.savedMail?.sends.count == 1)
    session.liveness.setValue(.live)
    await session.wait { session.typed == ["one"] }
    #expect(session.events.value == ["[graphcode] Peer: one"])
  }

  /// zmx calls a session unknown for a moment after its program was killed.
  @Test
  func aSessionThatTurnsOutToBeGoneIsResumed() async {
    let session = Session()
    session.liveness.setValue(.unknown)
    let store = await session.store()
    Task {
      try? await Task.sleep(for: .milliseconds(40))
      session.liveness.setValue(.absent)
    }
    await session.send("one", to: store)
    #expect(session.events.value == ["resume", "[graphcode] Peer: one"])
  }

  @Test
  func aDialogIsNotAnswered() async {
    let session = Session(backend: .claudeCode)
    session.reading.setValue(PresenceReading(presence: .idle, confidence: .heuristic))
    let store = await session.store(retries: [.milliseconds(20)])
    await session.send("one", to: store)
    #expect(session.typed.isEmpty)
    session.reading.setValue(PresenceReading(presence: .idle, confidence: .reported))
    await session.wait { session.typed == ["one"] }
    #expect(session.typed == ["one"])
  }

  /// Enter would take what a resumed Codex offers, such as another model.
  @Test
  func aQuestionOfTheResumedProgramIsNotAnswered() async {
    let session = Session(backend: .codex)
    session.showsDialog.setValue(true)
    let store = await session.store(retries: [.milliseconds(20)])
    await session.send("one", to: store)
    #expect(session.typed.isEmpty)
    session.showsDialog.setValue(false)
    await session.wait { session.typed == ["one"] }
    #expect(session.typed == ["one"])
    #expect(session.count("resume") == 1)
  }

  @Test
  func aStoppedLoopStaysDown() async {
    let session = Session(state: .stopped)
    await session.send("one", to: await session.store())
    #expect(session.events.value.isEmpty)
    #expect(session.memory.value.contains { $0.contains("while you were away") })
  }

  @Test
  func aLoopStoppedMeanwhileIsNotStartedForWhatWaits() async {
    let session = Session()
    session.revival.setValue(.failed)
    let store = await session.store(retries: [.milliseconds(300)])
    await session.send("one", to: store)
    await store.handle(.stopNode(session.node.id))
    let before = session.count("resume")
    await session.wait { session.memory.value.contains { $0.contains("while you were away") } }
    #expect(session.count("resume") == before)
    #expect(session.memory.value.contains { $0.contains("while you were away") })
    #expect(session.saved.value?.savedMail?.sends.isEmpty != false)
  }

  @Test
  func aDeletedLoopTakesWhatWaitsWithIt() async {
    let session = Session()
    session.revival.setValue(.failed)
    let store = await session.store(retries: [.seconds(60)])
    await session.send("one", to: store)
    #expect(session.saved.value?.savedMail?.sends.count == 1)
    await store.handle(.deleteNode(session.node.id))
    await session.send("two", to: store)
    #expect(session.saved.value?.savedMail?.sends.isEmpty != false)
    #expect(session.count("resume") == 1)
    #expect(session.typed.isEmpty)
  }

  @Test
  func aLoopThatNeverRanIsNotGivenItsPromptByAMessage() async {
    let session = Session(backend: .nod, prompt: "Delete the old files")
    session.revival.setValue(.nothingToResume)
    await session.send("one", to: await session.store())
    #expect(session.count("start") == 0)
    #expect(session.typed.isEmpty)
  }

  @Test
  func anEmptyChatWithoutAConversationIsStarted() async {
    let session = Session(backend: .nod)
    session.revival.setValue(.nothingToResume)
    await session.send("one", to: await session.store())
    #expect(session.events.value == ["resume", "start", "[graphcode] Peer: one"])
  }

  @Test
  func startsAreBoundedAndThenTheSenderAndTheCardAreTold() async {
    let session = Session()
    session.revival.setValue(.failed)
    let store = await session.store()
    await session.send("one", to: store)
    await session.wait { session.events.value.contains { $0.contains("has not arrived") } }
    try? await Task.sleep(for: .milliseconds(200))
    #expect(session.count("resume") == 3)
    #expect(session.events.value.count { $0.hasPrefix("to Peer: ") } == 1)
    #expect(await store.graph.nodes[id: session.node.id]?.startTrouble != nil)

    session.liveness.setValue(.live)
    await session.wait { session.typed == ["one"] }
    #expect(session.typed == ["one"])
    #expect(session.count("resume") == 3)
    #expect(await store.graph.nodes[id: session.node.id]?.startTrouble == nil)
  }

  @Test
  func aLaterMessageDoesNotOvertakeOneThatWaits() async {
    let session = Session()
    session.revival.setValue(.failed)
    let store = await session.store(retries: [.seconds(60)])
    await session.send("one", to: store)
    session.liveness.setValue(.live)
    await session.send("two", to: store)
    #expect(session.typed == ["one", "two"])
  }

  /// The daemon may die while the first one still waits for the conversation to come back.
  @Test
  func whatWasAcceptedBehindAWaitingMessageIsOnTheDiskWithIt() async {
    let session = Session()
    session.reviveTakes.setValue(.milliseconds(400))
    let store = await session.store()
    for text in ["one", "two", "three"] {
      await store.handle(
        .messageNode(session.node.id, text: text, from: session.peer.id, followUp: nil))
    }
    await session.wait { session.count("resume") == 1 }
    #expect(session.saved.value?.savedMail?.sends.count == 3)
    #expect(session.typed.isEmpty)
    await store.handle(
      .messageNode(session.node.id, text: "four", from: session.peer.id, followUp: nil))
    #expect(session.saved.value?.savedMail?.sends.count == 4)
    await store.finishSessionTyping()
    #expect(session.typed == ["one", "two", "three", "four"])
    #expect(session.saved.value?.savedMail?.sends.isEmpty != false)
  }

  @Test
  func openingTheLoopWhileItIsBroughtBackStartsNoSecondSession() async {
    let session = Session(backend: .nod)
    session.reviveTakes.setValue(.milliseconds(150))
    let store = await session.store()
    await store.handle(
      .messageNode(session.node.id, text: "one", from: session.peer.id, followUp: nil))
    for _ in 0..<3 {
      try? await Task.sleep(for: .milliseconds(20))
      await store.handle(.resumeSession(session.node.id))
    }
    await store.finishSessionTyping()
    #expect(session.count("resume") == 1)
    #expect(session.typed == ["one"])
  }

  @Test
  func whatWaitsSurvivesARestartOfTheDaemon() async throws {
    let first = Session()
    first.revival.setValue(.failed)
    await first.send("one", "two", to: await first.store(retries: [.seconds(60)]))
    let saved = try #require(first.saved.value)

    let second = Session(of: first)
    let graph = try JSONDecoder().decode(LoopGraph.self, from: JSONEncoder().encode(saved))
    second.liveness.setValue(.live)
    let store = await second.store(from: graph)
    await second.wait { second.typed.count >= 2 }
    await store.finishSessionTyping()
    #expect(second.typed == ["one", "two"])
  }
}

extension WaitingForSessionTests {
  @Test
  func aFollowUpToACrashedLoopBringsItBack() async {
    let session = Session()
    let store = await session.store()
    await session.send("one", to: store, followUp: true)
    await session.wait { session.typed == ["one"] }
    #expect(session.events.value == ["resume", "[graphcode] Peer: one"])
    #expect(session.mostCopies.value == 1, "a crash after any save finds it once")
  }

  @Test(arguments: [LoopState.running, .succeeded])
  func whatIsNotTypedWhenTheDaemonIsToldToEndIsTypedByTheNext(state: LoopState) async throws {
    let first = Session(state: state)
    first.liveness.setValue(.live)
    first.typingTakes.setValue(.milliseconds(100))
    let store = await first.store()
    for text in ["one", "two", "three"] {
      await store.handle(
        .messageNode(first.node.id, text: text, from: first.peer.id, followUp: false))
    }
    try? await Task.sleep(for: .milliseconds(30))
    await store.prepareToEnd(within: .seconds(5))
    await store.handle(
      .messageNode(first.node.id, text: "four", from: first.peer.id, followUp: false))
    #expect(first.typed == ["one"], "the one under way arrives, no other is begun")

    let second = Session(of: first)
    second.liveness.setValue(.live)
    let next = await second.store(from: try #require(first.saved.value))
    await second.wait { second.typed.count >= 3 }
    await next.finishSessionTyping()
    #expect(second.typed == ["two", "three", "four"])
    #expect(first.memory.value + second.memory.value == [])
  }

  @Test
  func aMessageCutOffInTheMiddleIsNotTypedAgain() async throws {
    let session = Session()
    session.liveness.setValue(.live)
    session.typingTakes.setValue(.seconds(2))
    let store = await session.store()
    for text in ["one", "two"] {
      await store.handle(
        .messageNode(session.node.id, text: text, from: session.peer.id, followUp: false))
    }
    try? await Task.sleep(for: .milliseconds(50))
    await store.prepareToEnd(within: .milliseconds(50))
    let sends = try #require(session.saved.value?.savedMail?.sends)
    #expect(sends.map(\.text) == ["[graphcode] Peer: two"])
    #expect(session.memory.value.count { $0.contains("one") && $0.contains("twice") } == 1)
  }

  @Test
  func aDaemonThatOwesNothingEndsAtOnce() async {
    let session = Session()
    let store = await session.store()
    let started = ContinuousClock.now
    await store.prepareToEnd(within: .seconds(20))
    #expect(ContinuousClock.now - started < .seconds(5))
    #expect(session.saved.value?.savedMail?.isEmpty != false)
  }

  @Test(arguments: [0, 100, 300, 600])
  func aNewMessageGoesBehindThoseTheLastDaemonLeft(after milliseconds: Int) async throws {
    let first = Session()
    first.revival.setValue(.failed)
    await first.send("one", "two", to: await first.store(retries: [.seconds(60)]))

    let second = Session(of: first)
    second.reviveTakes.setValue(.milliseconds(300))
    second.typingTakes.setValue(.milliseconds(50))
    let store = await second.store(from: try #require(first.saved.value))
    try? await Task.sleep(for: .milliseconds(milliseconds))
    await store.handle(
      .messageNode(second.node.id, text: "three", from: first.peer.id, followUp: false))
    await second.wait { second.typed.count >= 3 }
    await store.finishSessionTyping()
    #expect(second.typed == ["one", "two", "three"])
    #expect(second.saved.value?.savedMail?.sends.isEmpty != false)
  }

  @Test(arguments: [EdgeKind.message, .handoff])
  func aNoticeToAChatThatGivesNoAnswerIsTypedOnceItAnswers(kind: EdgeKind) async {
    let session = Session(backend: .nod)
    session.liveness.setValue(.live)
    session.answers.setValue(false)
    let edge = LoopEdge(from: session.peer.id, to: session.node.id, kind: kind)
    let store = await session.store(edges: [edge])
    session.peerIsLive.setValue(false)
    await store.handle(.nodeCheckApproved(session.peer.id))
    await store.finishSessionTyping()
    #expect(session.events.value.isEmpty)
    #expect(session.saved.value?.savedMail?.sends.count == 1)

    session.answers.setValue(true)
    await session.wait { !session.events.value.isEmpty }
    try? await Task.sleep(for: .milliseconds(150))
    #expect(session.events.value.count == 1, "\(session.events.value)")
    #expect(session.saved.value?.savedMail?.sends.isEmpty != false)
  }

  @Test(arguments: [EdgeKind.message, nil])
  func eachTryOfAMessageHasTheSameID(kind: EdgeKind?) async {
    let session = Session(backend: .nod)
    session.liveness.setValue(.live)
    session.answers.setValue(false)
    let edges = kind.map { [LoopEdge(from: session.peer.id, to: session.node.id, kind: $0)] }
    let store = await session.store(edges: edges ?? [])
    if kind == nil {
      await session.send("one", to: store)
    } else {
      session.peerIsLive.setValue(false)
      await store.handle(.nodeCheckApproved(session.peer.id))
      await store.finishSessionTyping()
    }
    await session.wait { session.ids.value.count >= 3 }
    session.answers.setValue(true)
    await session.wait { !session.events.value.isEmpty }
    #expect(session.ids.value.count >= 3)
    #expect(Set(session.ids.value).count == 1)
    #expect(session.ids.value.first != .some(nil))
  }

  /// Nobody sends to a finished loop again later, nor to one inside a composite.
  @Test(arguments: [1, 9], [true, false])
  func aLostAnswerIsAskedForOnceMoreWhereNobodySendsAgain(lost: Int, isInside: Bool) async {
    let session = Session(state: isInside ? .running : .succeeded, backend: .nod)
    session.liveness.setValue(.live)
    session.lostAnswers.setValue(lost)
    let project = ProjectRef(path: "/tmp/waiting", name: "waiting")
    let box = LoopNode(
      title: "Box", loopType: .composite,
      subGraph: LoopGraph(project: project, nodes: [session.node]), pilotState: .piloted)
    let graph = LoopGraph(project: project, nodes: [box, session.peer])
    let store = await session.store(from: isInside ? graph : nil)
    await session.send("one", to: store)
    #expect(session.ids.value.count == 2)
    #expect(Set(session.ids.value).count == 1)
    #expect(session.ids.value.first != .some(nil))
    let typed = session.events.value.filter { $0.hasSuffix("one") }
    #expect(typed.count == (lost == 1 ? 1 : 0))
    let notes = session.memory.value.filter { $0.contains("while you were away") }
    #expect(notes.count == (lost == 1 ? 0 : 1))
    #expect(notes.allSatisfy { $0.contains("do not act on it twice") })
  }

  @Test
  func whatTheLastDaemonLeftForAFinishedLoopKeepsItsID() async {
    let session = Session(state: .succeeded, backend: .nod)
    session.liveness.setValue(.live)
    let send = SavedMail.Send(
      id: UUID(), nodeID: session.node.id, text: "[graphcode] Peer: one", isBroadcast: false)
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/waiting", name: "waiting"),
      nodes: [session.node, session.peer])
    graph.savedMail = SavedMail(sends: [send])
    let store = await session.store(from: graph)
    await session.wait { !session.typed.isEmpty }
    await store.finishSessionTyping()
    #expect(session.typed == ["one"])
    #expect(session.ids.value == [send.id])
  }

  /// The chat may have taken it before it crashed, and only the id tells it so.
  @Test
  func aFollowUpKeepsItsIDWhenItsChatHasToBeBroughtBack() async {
    let session = Session(backend: .nod)
    session.liveness.setValue(.live)
    session.answers.setValue(false)
    let store = await session.store()
    await session.send("one", to: store, followUp: true)
    #expect(session.ids.value.count == 1)

    session.liveness.setValue(.absent)
    session.answers.setValue(true)
    await store.handle(.memoNode(session.node.id, text: "tick", from: nil))
    await session.wait { !session.typed.isEmpty }
    #expect(session.typed == ["one"])
    #expect(session.count("resume") == 1)
    #expect(session.ids.value.count >= 2)
    #expect(Set(session.ids.value).count == 1)
  }

  @Test(arguments: [EdgeKind.message, .handoff, nil])
  func aNoticeToALoopWithAnOpenQuestionIsKept(kind: EdgeKind?) async {
    let session = Session(.goalBased, state: .awaitingInput)
    session.liveness.setValue(.live)
    session.reading.setValue(PresenceReading(presence: .awaitingInput, confidence: .reported))
    let edges = kind.map { [LoopEdge(from: session.peer.id, to: session.node.id, kind: $0)] }
    let store = await session.store(edges: edges ?? [])
    if kind == nil {
      await store.handle(
        .updateNode(session.node.id, update: NodeUpdate(goalSummary: "Write it twice")))
    } else {
      session.peerIsLive.setValue(false)
      await store.handle(.nodeCheckApproved(session.peer.id))
    }
    await store.finishSessionTyping()
    #expect(session.events.value.isEmpty)
    #expect(session.saved.value?.savedMail?.followUps.count == 1)
  }

  @Test(arguments: [EdgeKind.message, .handoff])
  func aNoticeWaitsButStartsNothing(kind: EdgeKind) async {
    let session = Session()
    let edge = LoopEdge(from: session.peer.id, to: session.node.id, kind: kind)
    let store = await session.store(edges: [edge])
    session.peerIsLive.setValue(false)
    await store.handle(.nodeCheckApproved(session.peer.id))
    await store.finishSessionTyping()
    try? await Task.sleep(for: .milliseconds(150))
    #expect(session.events.value.isEmpty)
    #expect(session.saved.value?.savedMail?.sends.count == 1, "\(session.memory.value)")

    session.liveness.setValue(.live)
    await session.wait { !session.events.value.isEmpty }
    try? await Task.sleep(for: .milliseconds(100))
    #expect(session.events.value.count == 1, "\(session.events.value)")
    #expect(session.saved.value?.savedMail?.sends.isEmpty != false)
  }
}

@Suite
struct DialogOnScreenTests {
  @Test(arguments: [
    "  Meet GPT-6 Luna\n\n› 1. Try new model\n  2. Use existing model\n\n  enter/esc confirm · ⌃c quit\n\n\n",
    " Trust this folder?\n /srv/app\n\n ❯ No, exit\n   Yes, I trust this folder\n\n enter to confirm · esc to cancel\n",
    " ❯ 1. Yes\n   2. No\n ↑↓ to navigate · Enter to select · Esc to cancel",
    "  Press enter to continue",
  ])
  func aQuestionIsSeen(screen: String) {
    #expect(ZmxSessionLauncher.showsDialog(screen))
  }

  @Test(arguments: [
    "› Ask Codex to do anything\n────\n  GPT-6 Luna medium fast · /srv/app\n  ← for agents · ? for shortcuts",
    "❯\n────\n ← open sidebar · Autopilot · Allow All · / commands · tab next tab    fake",
    "> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)",
    "• All done. Press Enter to continue\n  Worked for <1s\n› Ask Codex to do anything\n  GPT-6 Luna\n  ? for shortcuts",
    "All done. Press Enter to continue\n\n /srv/app [⎇ main]\n❯\n Autopilot · Allow All · / commands",
    "⏺ Press Enter to continue\n────\n❯\n────\n  ⏵⏵ auto mode on (shift+tab to cycle)",
    "",
  ])
  func aComposerIsNoQuestion(screen: String) {
    #expect(!ZmxSessionLauncher.showsDialog(screen))
  }
}

/// Waiting mail is kept for everyone, not only where remote daemons are switched on.
private struct WithoutHosts: SuiteTrait, TestTrait, TestScoping {
  let isRecursive = true

  func provideScope(
    for test: Test, testCase: Test.Case?, performing body: @Sendable () async throws -> Void
  ) async throws {
    try await RemoteDaemons.$servingOverride.withValue(false) { try await body() }
  }
}
