import Clocks
import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Calling a handover off: the daemon says nothing until the step under way ends, which can
/// take many minutes, and until then a person has to see that it was heard.
@MainActor
@Suite
struct HandoverCallOffTests {
  private typealias Sheet = HandoverSheet
  private static let path = "ssh://dev@build-box/srv/app"

  private let sent = LockIsolated<[HandoverRequest]>([])
  private let isReachable = LockIsolated(true)
  private let clock = TestClock()

  private func progress(
    _ phase: HandoverProgress.Phase = .prepare, _ direction: HandoverProgress.Direction = .toHost,
    isUndoing: Bool = false, mayCancel: Bool = true, outcome: HandoverProgress.Outcome? = nil
  ) -> HandoverProgress {
    HandoverProgress(
      projectPath: Self.path, direction: direction, phase: phase, explanation: "words",
      isUndoing: isUndoing, mayCancel: mayCancel, outcome: outcome)
  }

  private func tell(_ store: StoreOf<AppFeature>, _ progress: HandoverProgress) {
    store.send(.daemonEvent(.handover(.changed(progress))))
  }

  /// A handover under way whose sheet is open and where Call Off was pressed.
  private func calledOff(
    _ direction: HandoverProgress.Direction = .toHost, isHeard: Bool = true
  ) async -> StoreOf<AppFeature> {
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: ProjectRef(path: Self.path, name: "app"))))
    let store = Store(initialState: state) {
      AppFeature()
    } withDependencies: { [sent, isReachable, clock] in
      $0.orchestratorClient.send = { command in
        guard case .handover(let request) = command else { return }
        guard isReachable.value else { throw URLError(.cannotConnectToHost) }
        sent.withValue { $0.append(request) }
      }
      $0.continuousClock = clock
      $0.gitClient.listWorktrees = { _ in [] }
      $0.gitClient.inspectWorktrees = { _ in [] }
    }
    RemoteDaemons.$rampOverride.withValue(true) {
      _ = store.send(.daemonEvent(.handover(.underWay([progress(.prepare, direction)]))))
    }
    store.send(.handover(.progressTapped(Self.path)))
    #expect(mayCallOff(store))
    store.send(.handover(.cancelTapped))
    if isHeard { await settle { !sent.value.isEmpty } }
    return store
  }

  private func sheet(_ store: StoreOf<AppFeature>) -> HandoverState.Sheet? {
    store.withState { $0.handover.sheet }
  }

  private func callOff(_ store: StoreOf<AppFeature>) -> HandoverState.CallOff? {
    store.withState { $0.handover.callOffs[Self.path] }
  }

  private func mayCallOff(_ store: StoreOf<AppFeature>) -> Bool {
    Sheet.mayCallOff(store.withState { $0.handover.underWay[Self.path] }, callOff(store))
  }

  private func mark(_ store: StoreOf<AppFeature>) -> String? {
    store.withState {
      HandoverMark(
        progress: $0.handover.underWay[Self.path], unseen: $0.handover.unseen[Self.path],
        callOff: $0.handover.callOffs[Self.path]
      ) {}.words
    }
  }

  @Test func thePressIsSeenAtOnceAndSaysWhichStepHasToEnd() async {
    let store = await calledOff()
    #expect(!mayCallOff(store))
    #expect(mark(store) == "Calling off…")
    let words = Sheet.explanation(progress(), callOff(store), .handOver)
    #expect(words.contains("as soon as this step ends: “Prepare the host”"))
    #expect(words.contains("many minutes"))
    #expect(!Sheet.outlook(progress(), callOff(store)).contains("goes on"))
    store.send(.handover(.cancelTapped))
    // The step that was under way ends, and the next event may still speak of the one after it.
    tell(store, progress(.pause))
    #expect(!mayCallOff(store))
    #expect(sent.value == [.cancel(projectPath: Self.path)])
    #expect(
      Sheet.explanation(progress(.pause), callOff(store), .handOver).contains("Pause changes"))
  }

  @Test func itEndsWhenItIsUndone() async {
    let store = await calledOff()
    tell(store, progress(isUndoing: true))
    #expect(mark(store) == "Undoing…")
    #expect(Sheet.explanation(progress(isUndoing: true), callOff(store), .handOver) == "words")
    let undone = HandoverProgress.Outcome.undone(reason: "It was called off.")
    tell(store, progress(isUndoing: true, outcome: undone))
    #expect(sheet(store)?.stage == .over(undone))
    #expect(sheet(store)?.note == nil)
    #expect(callOff(store) == nil)
    tell(store, progress())
    #expect(mayCallOff(store))
  }

  @Test(arguments: [HandoverProgress.Direction.toHost, .toMac])
  func aSwitchThatWonMeanwhileIsToldAsTooLate(direction: HandoverProgress.Direction) async {
    let store = await calledOff(direction)
    let late = progress(.switchOwner, direction, mayCancel: false)
    tell(store, late)
    #expect(mark(store) == (direction == .toHost ? "Handing over…" : "Taking back…"))
    #expect(Sheet.explanation(late, callOff(store), .handOver) == "words")
    #expect(Sheet.outlook(late, callOff(store)).hasPrefix("It was too late to call it off"))
    tell(store, progress(.start, direction, mayCancel: false, outcome: .finished))
    #expect(sheet(store)?.stage == .over(.finished))
    #expect(sheet(store)?.note?.hasPrefix("It was too late to call it off") == true)
    #expect(
      sheet(store)?.note?.contains(direction == .toHost ? "take the project back" : "hand") == true)
    #expect(callOff(store) == nil)
  }

  @Test func whoClosedTheSheetIsToldThatItWasTooLate() async {
    let store = await calledOff()
    store.send(.handover(.closed))
    tell(store, progress(.start, mayCancel: false, outcome: .finished))
    #expect(mark(store) == "Not called off")
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .over(.finished))
    #expect(sheet(store)?.note?.hasPrefix("It was too late to call it off") == true)
    #expect(mark(store) == nil)
  }

  @Test func aHandoverNobodyCalledOffEndsQuietly() async {
    let store = await calledOff()
    tell(store, progress(outcome: .undone(reason: "r")))
    store.send(.handover(.closed))
    tell(store, progress())
    tell(store, progress(.start, mayCancel: false, outcome: .finished))
    #expect(mark(store) == nil)
  }

  @Test(arguments: [true, false])
  func aRefusalMakesTheButtonWorkAgain(isSheetOpen: Bool) async {
    let store = await calledOff()
    if !isSheetOpen { store.send(.handover(.closed)) }
    store.send(.daemonEvent(.handover(.refused(projectPath: Self.path, reason: "Not now."))))
    await settle { mayCallOff(store) }
    #expect(mark(store) == "Handing over…")
    if isSheetOpen {
      await settle { sheet(store)?.note == "Not now." }
      #expect(sheet(store)?.stage == .running(progress()))
    }
    tell(store, progress(.start, mayCancel: false, outcome: .finished))
    #expect(
      (isSheetOpen ? sheet(store)?.note : mark(store))?.contains("alled off") == !isSheetOpen)
    #expect(callOff(store) == nil)
  }

  @Test func aDaemonThatIsGoneIsSaidAndTheButtonWorksAgain() async {
    isReachable.setValue(false)
    let store = await calledOff(isHeard: false)
    await settle { sheet(store)?.note?.contains("cannot be reached") == true }
    #expect(callOff(store) == nil)
    #expect(mayCallOff(store))
  }

  /// A daemon that dies after it took the request says nothing at all.
  @Test func withoutAnyNewsItCanBeAskedForAgain() async {
    let store = await calledOff()
    await settle { await clock.isAwaited() }
    await clock.advance(by: .seconds(134))
    #expect(!mayCallOff(store))
    await clock.advance(by: .seconds(2))
    await settle { mayCallOff(store) }
    #expect(mark(store) == "Calling off…")
    #expect(Sheet.explanation(progress(), callOff(store), .handOver).contains("this step ends"))
    store.send(.handover(.cancelTapped))
    #expect(!mayCallOff(store))
    await settle { sent.value.count == 2 }
  }

  @Test func aDaemonThatStartedAgainHasForgottenIt() async {
    let store = await calledOff()
    store.send(.daemonEvent(.handover(.underWay([progress()]))))
    #expect(callOff(store) == nil)
    #expect(mayCallOff(store))
    #expect(sheet(store)?.note?.contains("Call it off again") == true)
    store.send(.handover(.cancelTapped))
    #expect(sheet(store)?.note == nil)
    #expect(!mayCallOff(store))
  }

  @Test func whatWasAlreadyUndoneOrTooLateIsNotForgotten() async {
    for known in [progress(isUndoing: true), progress(.start, mayCancel: false)] {
      let store = await calledOff()
      store.send(.daemonEvent(.handover(.underWay([known]))))
      #expect(callOff(store) != nil)
      #expect(sheet(store)?.note == nil)
      tell(store, progress(.start, mayCancel: false, outcome: .finished))
      #expect(sheet(store)?.note?.hasPrefix("It was too late") == true)
    }
  }

  @Test func whatEndedUnseenDoesNotLeaveTheSheetRunning() async {
    let store = await calledOff()
    store.send(.daemonEvent(.handover(.underWay([]))))
    guard case .failed(let reason) = sheet(store)?.stage else {
      Issue.record("the sheet still runs")
      return
    }
    #expect(reason.contains("Take Back to This Mac"))
    #expect(callOff(store) == nil)
  }

  @Test func aSheetThatIsOpenedAgainStillShowsIt() async {
    let store = await calledOff()
    store.send(.handover(.closed))
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .running(progress()))
    #expect(!mayCallOff(store))
    #expect(mark(store) == "Calling off…")
  }

  @Test func theWordsAreThoseOfTheButton() {
    #expect(
      Sheet.outlook(progress(.start, mayCancel: false), nil).hasSuffix(
        "because the switch has happened."))
    for direction in [HandoverRecord.Direction.toHost, .toMac] {
      for step in HandoverRecord.Step.order(direction) {
        var record = HandoverRecord(direction: direction, macName: Self.path)
        record.step = step
        #expect(!record.explanation.contains("cancel"))
        #expect(record.explanation.contains("call this off") == record.mayCancel)
      }
    }
  }
}
