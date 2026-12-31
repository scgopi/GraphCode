import ConcurrencyExtras
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A start that ends at once says that something kills or breaks it, not that its conversation
/// is gone. Only the provider can say that.
@Suite
struct KeptConversationTests {
  private typealias Launcher = ZmxSessionLauncher

  private final class Session {
    var ends: [Launcher.SessionTaskState]
    var words = ""
    var isEnded = false
    var launches = 0
    var pauses: [Int] = []
    var troubles: [Int?] = []

    init(_ ends: [Launcher.SessionTaskState]) { self.ends = ends }

    func resume(isPatient: Bool = true) async -> (verdict: Launcher.ResumeVerdict, exitCode: Int?) {
      await Launcher.tryToResume(
        "abc-123", of: .codex, isPatient: isPatient,
        launch: {
          self.launches += 1
          return true
        },
        look: { launched in
          let state = self.ends.isEmpty ? .alive : self.ends.removeFirst()
          return (state, Launcher.resumeRanAndDied(launched: launched, state: state))
        },
        lastWords: { self.words },
        inTrouble: { self.troubles.append($0) },
        pause: {
          self.pauses.append($0)
          return !self.isEnded
        })
    }
  }

  private static let killed = Launcher.SessionTaskState.exited(exitCode: 137)

  @Test
  func aChatKilledTwiceWithinSecondsComesBack() async {
    let session = Session([Self.killed, Self.killed])
    #expect(await session.resume().verdict == .took)
    #expect(session.launches == 3)
    #expect(session.pauses == [5, 15])
  }

  @Test
  func aStartThatAlwaysEndsIsGivenUpAndNotForgotten() async {
    let session = Session(Array(repeating: Self.killed, count: 20))
    let (verdict, exitCode) = await session.resume()
    #expect(verdict == .failing)
    #expect(exitCode == 137)
    #expect(session.launches == 4)
    #expect(session.pauses == [5, 15, 30])
    #expect(session.troubles == [137])
  }

  @Test
  func aRecoveryWithOtherLoopsWaitingTriesTwice() async {
    let session = Session(Array(repeating: Self.killed, count: 20))
    #expect(await session.resume(isPatient: false).verdict == .failing)
    #expect(session.launches == 2)
  }

  @Test
  func aConversationTheProviderDoesNotKnowIsGoneAtOnce() async {
    let session = Session([.exited(exitCode: 1)])
    session.words = "ERROR: No saved session found with ID abc-\n123. Run `codex resume`"
    #expect(await session.resume().verdict == .gone)
    #expect(session.launches == 1)
  }

  @Test
  func aLoopEndedBetweenTwoTriesIsNotBroughtBack() async {
    let session = Session([Self.killed])
    session.isEnded = true
    #expect(await session.resume().verdict == .notStarted)
    #expect(session.launches == 1)
  }

  @Test
  func anIDThatIsReplacedOrRemovedStaysOnRecord() {
    let node = UUID()
    defer { try? FileManager.default.removeItem(at: SessionIDStore.historyFile(forNodeID: node)) }
    SessionIDStore.save("first", forNodeID: node)
    SessionIDStore.save("first", forNodeID: node)
    #expect(SessionIDStore.history(forNodeID: node).isEmpty)
    SessionIDStore.save("second", forNodeID: node)
    SessionIDStore.remove(forNodeID: node)
    #expect(SessionIDStore.load(forNodeID: node) == nil)
    #expect(SessionIDStore.history(forNodeID: node).map(\.sessionID) == ["first", "second"])
  }

  @Test
  func aStartThatWaitedForAFailedOneDoesNotTryAllOver() async {
    let starts = LaunchesInFlight()
    let id = UUID()
    #expect(await starts.beginUnlessFailed(id) == nil)
    async let second = starts.beginUnlessFailed(id)
    async let third = starts.beginUnlessFailed(id)
    while await starts.waiters(of: id) < 2 { await Task.yield() }
    await starts.fail(id, Self.failure)
    #expect(await [second, third] == [Self.failure, Self.failure])
    #expect(await starts.beginUnlessFailed(id) == nil)
  }

  // MARK: - What the graph says

  private static let failure = LaunchFailure(
    executable: "graphcode-nod", backend: .nod, occurredAt: Date(timeIntervalSince1970: 1),
    reason: "Nod ended right after each start", keepsConversation: true)

  @Test
  func aStartThatKeepsFailingIsTriedTwiceLaterThenStoppedAndRestartTriesAgain() async throws {
    let ensured = LockIsolated(0)
    let ended = LockIsolated(0)
    let current = LockIsolated<GraphStore?>(nil)
    let node = LoopNode(title: "Chat", loopType: .sketch, backend: .nod)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/kept", name: "kept"), nodes: [node]),
      onEnsureSession: { node, _ in
        ensured.withValue { $0 += 1 }
        Task { await current.value?.noteStart(node.id, .failed(Self.failure)) }
      },
      onTerminateSession: { _, _ in ended.withValue { $0 += 1 } },
      onSessionLiveness: { _, _ in .absent })
    current.setValue(store)
    defer { current.setValue(nil) }

    await store.setLaterStarts([.milliseconds(300), .milliseconds(300)])
    for _ in 1...4 { await store.noteStart(node.id, .failed(Self.failure)) }
    let waiting = try #require(await store.graph.nodes[id: node.id])
    #expect(waiting.state == .idle)
    #expect(waiting.startTrouble == Self.failure)

    for _ in 0..<500 where await store.graph.nodes[id: node.id]?.state != .stopped {
      try await Task.sleep(for: .milliseconds(10))
    }
    let stopped = try #require(await store.graph.nodes[id: node.id])
    #expect(stopped.state == .stopped)
    #expect(stopped.launchFailure == Self.failure)
    #expect(stopped.startTrouble == nil)
    #expect(ensured.value == 2)
    #expect(ended.value == 0)

    current.setValue(nil)
    await store.handle(.restartNode(node.id))
    let again = try #require(await store.graph.nodes[id: node.id])
    #expect(again.state == .idle)
    #expect(again.launchFailure == nil)
    #expect(ensured.value == 3)
  }

  @Test
  func aLaterStartThatLaunchesNothingIsFollowedByTheNextOne() async throws {
    let ensured = LockIsolated(0)
    let current = LockIsolated<GraphStore?>(nil)
    let node = LoopNode(title: "Chat", loopType: .sketch, backend: .nod)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/kept", name: "kept"), nodes: [node]),
      onEnsureSession: { node, _ in
        ensured.withValue { $0 += 1 }
        Task { await current.value?.noteStart(node.id, .notStarted) }
      },
      onTerminateSession: { _, _ in },
      onSessionLiveness: { _, _ in .absent })
    current.setValue(store)
    defer { current.setValue(nil) }
    await store.setLaterStarts([.milliseconds(50), .milliseconds(50)])

    await store.noteStart(node.id, .notStarted)
    #expect(await store.graph.nodes[id: node.id]?.startTrouble == nil)
    await store.noteStart(node.id, .trouble(Self.failure))
    await store.noteStart(node.id, .notStarted)
    for _ in 0..<500 where await store.graph.nodes[id: node.id]?.state != .stopped {
      try await Task.sleep(for: .milliseconds(10))
    }
    let stopped = try #require(await store.graph.nodes[id: node.id])
    #expect(stopped.state == .stopped)
    #expect(stopped.launchFailure == Self.failure)
    #expect(ensured.value == 2)
  }

  @Test
  func aSessionThatCameBackMeanwhileIsNotStopped() async {
    let node = LoopNode(title: "Chat", loopType: .sketch, backend: .nod)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/kept", name: "kept"), nodes: [node]),
      onSessionLiveness: { _, _ in .live })
    await store.setLaterStarts([])
    await store.noteStart(node.id, .failed(Self.failure))
    #expect(await store.graph.nodes[id: node.id]?.launchFailure == nil)
  }

  @Test
  func aStartThatTookEndsTheTroubleAndTheCount() async {
    let node = LoopNode(title: "Chat", loopType: .sketch, backend: .nod)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/kept", name: "kept"), nodes: [node]),
      onSessionLiveness: { _, _ in .absent })
    for _ in 1...3 {
      await store.noteStart(node.id, .trouble(Self.failure))
      await store.noteStart(node.id, .failed(Self.failure))
      #expect(await store.graph.nodes[id: node.id]?.startTrouble == Self.failure)
      await store.noteStart(node.id, .took)
      #expect(await store.graph.nodes[id: node.id]?.startTrouble == nil)
    }
    #expect(await store.graph.nodes[id: node.id]?.state == .idle)
  }

  @Test
  func theCardSaysThatALoopIsInTrouble() {
    var node = LoopNode(title: "Fix", loopType: .goalBased, goal: GoalSpec(summary: "tests pass"))
    node.startTrouble = Self.failure
    #expect(
      LoopCardPresentation(node: node).liveLine
        == "Nod ended right after each start · trying again")
  }

  @Test
  func theFailureIsReadByAndFromOlderVersions() throws {
    let encoded = try JSONEncoder().encode(Self.failure)
    #expect(try JSONDecoder().decode(LaunchFailure.self, from: encoded) == Self.failure)
    var fields = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    fields["keepsConversation"] = nil
    let old = try JSONDecoder().decode(
      LaunchFailure.self, from: JSONSerialization.data(withJSONObject: fields))
    #expect(old.keepsConversation == nil)
  }
}
