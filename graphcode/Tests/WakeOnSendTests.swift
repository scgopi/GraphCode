import ComposableArchitecture
import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// A direct `node send` to a finished loop whose session was closed brings the session back,
/// as opening the loop does (#1158).
@Suite
struct WakeOnSendTests {
  private final class Session: @unchecked Sendable {
    let liveness: LockIsolated<SessionLiveness>
    let reading = LockIsolated(PresenceReading(presence: .idle, confidence: .reported))
    let resumeWorks = LockIsolated(true)
    let events = LockIsolated<[String]>([])
    let resumed = LockIsolated<[LoopNode]>([])
    let memory = LockIsolated<[String]>([])
    let isEnding = LockIsolated(false)
    let comesUpAfterFirstLook = LockIsolated(false)
    let endTakes = LockIsolated<Duration>(.zero)
    let node: LoopNode

    init(
      _ state: LoopState = .succeeded, liveness: SessionLiveness = .absent,
      backend: CLISessionBackendKind = .claudeCode, watch: Bool = false,
      loopType: LoopType = .goalBased
    ) {
      self.liveness = LockIsolated(liveness)
      var node = LoopNode(
        title: "Docs", loopType: loopType, goal: GoalSpec(summary: "Write it"),
        backend: backend, state: state)
      if watch { node.mailroomWatch = MailroomWatch() }
      self.node = node
    }

    func store(
      path: String = "/tmp/wake", canResume: Bool = true, grace: Duration? = nil
    ) -> GraphStore {
      var timing = GraphStore.WakeTiming()
      timing.resumeDeadline = .seconds(5)
      timing.readyDeadline = .milliseconds(300)
      timing.settle = .milliseconds(50)
      timing.poll = .milliseconds(5)
      let resume: @Sendable (LoopNode, String?) async -> Bool = { [self] node, _ in
        events.withValue { $0.append(isEnding.value ? "resume during the end" : "resume") }
        resumed.withValue { $0.append(node) }
        if resumeWorks.value { liveness.setValue(.live) }
        return resumeWorks.value
      }
      let isRemote = RemoteProjectLocation.parse(projectPath: path) != nil
      return GraphStore(
        graph: LoopGraph(project: ProjectRef(path: path, name: "wake"), nodes: [node]),
        wakeTiming: timing,
        onEnsureSession: { [self] _, _ in events.withValue { $0.append("ensure") } },
        onDeliverMessage: { [self] _, text, _ in
          guard liveness.value == .live else { return .notTyped }
          events.withValue { $0.append(text) }
          return .typed
        },
        onReadPresence: { [self] _, _ in
          switch liveness.value {
          case .live: return reading.value
          case .absent: return .absent
          case .unknown: return .unknown
          }
        },
        onSessionAlive: { [self] _, _ in
          let wasLive = liveness.value == .live
          if comesUpAfterFirstLook.value { liveness.setValue(.live) }
          return !isRemote && wasLive
        },
        onSessionLiveness: { [self] _, _ in isRemote ? .absent : liveness.value },
        onEndSession: { [self] _, _ in
          isEnding.setValue(true)
          try? await Task.sleep(for: endTakes.value)
          liveness.setValue(.absent)
          isEnding.setValue(false)
          events.withValue { $0.append("end") }
          return true
        },
        onAttachedClients: { _, _ in 0 },
        onRestsAtPrompt: { _, _ in true },
        onResumeSession: canResume ? resume : nil,
        onAppendMemory: { [self] _, entry in memory.withValue { $0.append(entry) } },
        onResolvedSessionGrace: { grace },
        onMailroomEnabled: { true })
    }

    func send(_ text: String = "hello", to store: GraphStore, followUp: Bool = false) async {
      await store.handle(.messageNode(node.id, text: text, from: nil, followUp: followUp))
      await store.finishSessionTyping()
    }

    var staged: Bool { memory.value.contains { $0 == "while you were away: [graphcode] hello" } }
  }

  @Test(arguments: [LoopState.succeeded, .failed, .stalled], [false, true])
  func aClosedFinishedLoopIsResumedAndTyped(state: LoopState, followUp: Bool) async {
    let session = Session(state)
    let store = session.store()

    await session.send(to: store, followUp: followUp)

    #expect(session.events.value == ["resume", "[graphcode] hello"])
    #expect(session.resumed.value.first?.sessionPrompt?.contains("Write it") == false)
    #expect(await store.graph.nodes[id: session.node.id]?.state == state)
    #expect(!session.staged)
  }

  @Test
  func aRemoteLoopIsResumedWhenItsHostSaysTheSessionIsGone() async {
    let session = Session()
    await session.send(to: session.store(path: "ssh://dev@box/srv/app"))
    #expect(session.events.value == ["resume", "[graphcode] hello"])
  }

  @Test(arguments: ["/tmp/wake", "ssh://dev@box/srv/app"])
  func anUnknownSessionIsNeverResumed(path: String) async {
    let session = Session(liveness: .unknown)
    await session.send(to: session.store(path: path))
    #expect(session.events.value.isEmpty)
    #expect(session.staged)
  }

  @Test
  func aStoppedLoopStaysDown() async {
    let session = Session(.stopped)
    await session.send(to: session.store())
    #expect(session.events.value.isEmpty)
    #expect(session.staged)
  }

  @Test
  func aFinishedCompositeHasNoSessionToWake() async {
    let session = Session(loopType: .composite)
    await session.send(to: session.store())
    #expect(session.events.value.isEmpty)
    #expect(session.staged)
  }

  @Test
  func aStoreThatCannotResumeStages() async {
    let session = Session()
    await session.send(to: session.store(canResume: false))
    #expect(session.events.value.isEmpty)
    #expect(session.staged)
  }

  @Test
  func aBroadcastWakesNobody() async {
    let session = Session()
    let store = session.store()
    await store.handle(.broadcastMessage(text: "hello", from: nil))
    await store.finishSessionTyping()
    #expect(session.events.value.isEmpty)
    #expect(session.staged)
  }

  @Test(arguments: [false, true])
  func aMessageFromAnotherMachineWakesTheLoopUnlessItIsABroadcast(isBroadcast: Bool) async {
    let session = Session()
    let store = session.store()
    let command: GraphCommand =
      isBroadcast
      ? .broadcastMessage(text: "hello", from: nil)
      : .messageNode(session.node.id, text: "hello", from: nil, followUp: false)
    await RemoteDaemons.$servingOverride.withValue(true) {
      let applied = await store.applyRelayed(
        RelayedCommand(origin: "mac", hops: 0, projectPath: "/tmp/wake", command: command))
      #expect(applied == .applied)
      await store.deliverRelayed()
      for _ in 0..<300 where session.events.value.count < 2 && !session.staged {
        try? await Task.sleep(for: .milliseconds(10))
      }
      await store.finishSessionTyping()
    }
    #expect(session.events.value == (isBroadcast ? [] : ["resume", "[graphcode] hello"]))
    #expect(session.staged == isBroadcast)
  }

  @Test
  func aMailroomPostWakesNoFinishedWatcher() async {
    let session = Session(watch: true)
    let store = session.store()
    await store.handle(.mailroomPost(text: "news", topic: nil, from: nil))
    await store.finishSessionTyping()
    #expect(session.events.value.isEmpty)
    #expect(session.memory.value.contains { $0.contains("news") })
  }

  @Test
  func aResumeThatBringsNothingBackStages() async {
    let session = Session()
    session.resumeWorks.setValue(false)
    await session.send(to: session.store())
    #expect(session.events.value == ["resume"])
    #expect(session.staged)
  }

  @Test
  func aSessionThatNeverTakesInputIsNotTypedInto() async {
    let session = Session()
    session.reading.setValue(PresenceReading(presence: .awaitingInput, confidence: .reported))
    await session.send(to: session.store())
    #expect(session.events.value == ["resume"])
    #expect(session.staged)
  }

  @Test
  func theMessageWaitsUntilTheSessionTakesInput() async {
    let session = Session()
    session.reading.setValue(PresenceReading(presence: .idle, confidence: .heuristic))
    let store = session.store()
    await store.handle(.messageNode(session.node.id, text: "hello", from: nil, followUp: false))
    try? await Task.sleep(for: .milliseconds(120))
    #expect(session.events.value == ["resume"])
    session.reading.setValue(PresenceReading(presence: .idle, confidence: .reported))
    await store.finishSessionTyping()
    #expect(session.events.value == ["resume", "[graphcode] hello"])
  }

  @Test
  func messagesSentTogetherShareOneResumeAndKeepTheirOrder() async {
    let session = Session()
    let store = session.store()
    for text in ["one", "two", "three"] {
      await store.handle(.messageNode(session.node.id, text: text, from: nil, followUp: false))
    }
    await store.finishSessionTyping()
    #expect(
      session.events.value == [
        "resume", "[graphcode] one", "[graphcode] two", "[graphcode] three",
      ])
  }

  @Test
  func aSessionThatCameUpBetweenTheTwoLooksIsTypedInto() async {
    let session = Session()
    session.comesUpAfterFirstLook.setValue(true)
    await session.send(to: session.store())
    #expect(session.events.value == ["[graphcode] hello"])
    #expect(!session.staged)
  }

  @Test
  func aSendWhileTheSessionIsBeingEndedWaitsForTheEnd() async {
    let session = Session(liveness: .live)
    session.endTakes.setValue(.milliseconds(150))
    let store = session.store()
    await store.endResolvedSession(session.node.id)
    let ending = Task { await store.endResolvedSession(session.node.id) }
    while !session.isEnding.value { await Task.yield() }

    await session.send(to: store)
    await ending.value

    #expect(session.events.value == ["end", "resume", "[graphcode] hello"])
    #expect(!session.staged)
  }

  @Test
  func aWokenSessionIsEndedAgainOnceQuiet() async {
    let session = Session()
    let store = session.store(grace: .milliseconds(20))
    await session.send(to: store)
    for _ in 0..<300 where session.events.value.last != "end" {
      try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(session.events.value == ["resume", "[graphcode] hello", "end"])
    #expect(await store.graph.nodes[id: session.node.id]?.state == .succeeded)
  }

  @Test
  func eachBackendIsReadyOnItsOwnEvidence() {
    func ready(
      _ backend: CLISessionBackendKind, _ presence: Presence, _ confidence: PresenceConfidence,
      settled: Bool = true, exitCode: Int? = nil
    ) -> Bool {
      GraphStore.takesInput(
        PresenceReading(presence: presence, confidence: confidence, exitCode: exitCode),
        backend: backend, hasSettled: settled)
    }
    for backend in [CLISessionBackendKind.claudeCode, .pi, .openCode] {
      #expect(ready(backend, .idle, .reported, settled: false))
      #expect(ready(backend, .busy, .reported, settled: false))
      #expect(!ready(backend, .idle, .heuristic))
    }
    #expect(ready(.codex, .busy, .scanned))
    #expect(!ready(.codex, .busy, .scanned, settled: false))
    #expect(ready(.copilotCLI, .idle, .heuristic))
    #expect(!ready(.copilotCLI, .absent, .scanned))
    #expect(!ready(.copilotCLI, .awaitingInput, .scanned))
    #expect(ready(.antigravity, .idle, .heuristic))
    #expect(!ready(.codex, .idle, .scanned, exitCode: 1))
  }
}
