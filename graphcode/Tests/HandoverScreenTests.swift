import Clocks
import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Handing over, taking back and removing, against a daemon that is played by the test.
@MainActor
@Suite
struct HandoverScreenTests {
  private static let path = "ssh://dev@build-box/srv/app"
  private static let codespace = "codespace://box/workspaces/app"
  private static let local = "/tmp/handover-local"
  private static let host = "ssh://dev@build-box"

  private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [HandoverRequest] = []
    var fails = false
    func append(_ command: DaemonCommand) throws {
      if fails { throw CancellationError() as NSError }
      guard case .handover(let request) = command else { return }
      lock.withLock { requests.append(request) }
    }
    var all: [HandoverRequest] { lock.withLock { requests } }
  }

  private let sent = Sent()
  private let clock = TestClock()

  private func store(isRampedOn: Bool = true, isAvailable: Bool = true) -> StoreOf<AppFeature> {
    var state = AppFeature.State()
    for path in [Self.path, Self.codespace, Self.local] {
      state.projects.append(
        ProjectFeature.State(graph: LoopGraph(project: ProjectRef(path: path, name: "app"))))
    }
    let store = Store(initialState: state) {
      AppFeature()
    } withDependencies: { [sent, clock] in
      $0.orchestratorClient.send = { try sent.append($0) }
      $0.continuousClock = clock
      $0.gitClient.listWorktrees = { _ in [] }
      $0.gitClient.inspectWorktrees = { _ in [] }
    }
    if isAvailable {
      RemoteDaemons.$rampOverride.withValue(isRampedOn) {
        _ = store.send(.daemonEvent(.handover(.underWay([]))))
      }
    }
    return store
  }

  private func status(_ projects: [String]) -> DaemonEvent {
    .hostsChanged([
      HostStatus(host: Self.host, state: .connected, projects: projects.map { .init(path: $0) })
    ])
  }

  private func progress(
    _ phase: HandoverProgress.Phase, _ direction: HandoverProgress.Direction = .toHost,
    mayCancel: Bool = true, outcome: HandoverProgress.Outcome? = nil
  ) -> HandoverProgress {
    HandoverProgress(
      projectPath: Self.path, direction: direction, phase: phase, explanation: "words",
      mayCancel: mayCancel, outcome: outcome)
  }

  /// Each request goes out in a task of its own, so two that are sent at once may arrive in
  /// either order.
  private func arrival(
    of request: HandoverRequest, _ location: SourceLocation = #_sourceLocation
  ) async {
    await settle(location) { sent.all.contains(request) }
  }

  /// What the action started is over at the end of this, and has sent its request if it had one.
  private func sendsNothing(
    _ action: HandoverState.Action, _ store: StoreOf<AppFeature>,
    _ location: SourceLocation = #_sourceLocation
  ) async {
    let before = sent.all
    let task = store.send(.handover(action))
    task.cancel()
    await task.finish()
    #expect(sent.all == before, sourceLocation: location)
  }

  private func sheet(_ store: StoreOf<AppFeature>) -> HandoverState.Sheet? {
    store.withState { $0.handover.sheet }
  }

  @Test func nothingIsOfferedOrSentWithoutTheFeatureOrADaemonThatCanDoIt() async {
    for store in [store(isRampedOn: false), store(isAvailable: false)] {
      store.withState {
        for path in [Self.path, Self.codespace, Self.local] {
          #expect(!$0.mayHandOver(path) && !$0.mayTakeBack(path) && !$0.mayRemoveFromHost(path))
        }
      }
      await sendsNothing(.handOverTapped(Self.path), store)
      #expect(sheet(store) == nil)
    }
  }

  @Test func theButtonBesideNodsReasonOpensTheWindowAndMovesNothing() async throws {
    let store = store()
    let access = HandoverAccess(store: store)
    #expect(access.open(Self.codespace) == nil && access.open(Self.local) == nil)
    #expect(HandoverAccess().open(Self.path) == nil)
    #expect(HandoverAccess(store: self.store(isAvailable: false)).open(Self.path) == nil)
    let open = try #require(access.open(Self.path))
    #expect(sent.all.isEmpty)
    open()
    #expect(sheet(store)?.stage == .asking)
    await arrival(of: .preview(projectPath: Self.path))
    #expect(sent.all == [.preview(projectPath: Self.path)])
  }

  @Test(arguments: [true, false])
  func theReasonIsDrawnWithAndWithoutTheButton(canMove: Bool) throws {
    let store = store()
    let refusal =
      canMove
      ? NodAvailability.Refusal.overSSH
      : .notMovable(
        "GraphCode Nod can't run on build-box. It runs Darwin. "
          + "GraphCode can set up its daemon only on Linux")
    let name = canMove ? "move" : "no-move"
    try NodSetupRenderTests.render(
      NodUnavailablePane(refusal: refusal, projectPath: Self.path)
        .environment(\.handoverAccess, HandoverAccess(store: store)),
      "nod-pane-\(name)", size: CGSize(width: 720, height: 420))
  }

  @Test func theFormOffersTheMoveToo() async throws {
    let store = store()
    try await NodAvailabilityTests().withNod {
      var state = ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: Self.path, name: "app")))
      state.showingNewNodeForm = true
      state.draftBackend = .nod
      #expect(state.nodRefusal == .overSSH)
      try NodSetupRenderTests.render(
        NodeDraftForm(store: Store(initialState: state) { EmptyReducer() })
          .environment(\.handoverAccess, HandoverAccess(store: store)),
        "nod-form-move", size: CGSize(width: 560, height: 820))
    }
  }

  @Test func onlyAProjectOverSSHThatThisMacRunsCanBeHandedOver() {
    let store = store()
    #expect(store.withState { $0.mayHandOver(Self.path) })
    #expect(store.withState { !$0.mayHandOver(Self.codespace) && !$0.mayHandOver(Self.local) })
    store.send(.daemonEvent(status([Self.path])))
    #expect(store.withState { !$0.mayHandOver(Self.path) && $0.mayTakeBack(Self.path) })
  }

  @Test func aHandoverAsksShowsAndConfirmsWhatWasShown() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    #expect(sheet(store)?.stage == .asking)
    await arrival(of: .preview(projectPath: Self.path))
    #expect(sent.all == [.preview(projectPath: Self.path)])
    let offer = HandoverOffer(
      projectPath: Self.path, otherProjects: ["ssh://dev@build-box/srv/b"],
      warnings: [HandoverOffer.noStartAfterReboot])
    store.send(.daemonEvent(.handover(.offer(offer))))
    #expect(sheet(store)?.stage == .confirm(offer))
    store.send(.handover(.confirmed))
    await arrival(
      of: .handOver(projectPath: Self.path, confirmedProjects: ["ssh://dev@build-box/srv/b"]))
    #expect(sent.all.count == 2)
    store.send(.daemonEvent(.handover(.changed(progress(.copy)))))
    #expect(sheet(store)?.stage == .running(progress(.copy)))
    #expect(store.withState { !$0.mayHandOver(Self.path) })
    store.send(.daemonEvent(.handover(.changed(progress(.start, outcome: .finished)))))
    #expect(sheet(store)?.stage == .over(.finished))
    #expect(store.withState { $0.handover.underWay.isEmpty })
  }

  @Test func anObstacleCannotBeConfirmed() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    await arrival(of: .preview(projectPath: Self.path))
    store.send(
      .daemonEvent(
        .handover(.offer(HandoverOffer(projectPath: Self.path, obstacle: "no space left")))))
    await sendsNothing(.confirmed, store)
    #expect(sent.all == [.preview(projectPath: Self.path)])
  }

  @Test func closingTheSheetStopsNothingAndTheRowBringsItBack() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    await arrival(of: .preview(projectPath: Self.path))
    store.send(.daemonEvent(.handover(.offer(HandoverOffer(projectPath: Self.path)))))
    store.send(.handover(.confirmed))
    let closing = store.send(.handover(.closed))
    closing.cancel()
    await closing.finish()
    let handOver = HandoverRequest.handOver(projectPath: Self.path, confirmedProjects: [])
    await arrival(of: handOver)
    #expect(sent.all == [.preview(projectPath: Self.path), handOver])
    store.send(.daemonEvent(.handover(.changed(progress(.pause)))))
    #expect(sheet(store) == nil)
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .running(progress(.pause)))
  }

  @Test func aCancelIsSentOnlyWhileItIsAllowedAndARefusalOfItEndsNothing() async {
    let store = store()
    store.send(.daemonEvent(.handover(.changed(progress(.switchOwner, mayCancel: false)))))
    store.send(.handover(.progressTapped(Self.path)))
    await sendsNothing(.cancelTapped, store)
    #expect(sent.all.isEmpty)
    store.send(.daemonEvent(.handover(.changed(progress(.copy)))))
    store.send(.handover(.cancelTapped))
    await arrival(of: .cancel(projectPath: Self.path))
    #expect(sent.all == [.cancel(projectPath: Self.path)])
    store.send(.daemonEvent(.handover(.refused(projectPath: Self.path, reason: "too late"))))
    await settle { sheet(store)?.note == "too late" }
    #expect(sheet(store)?.stage == .running(progress(.copy)))
  }

  @Test func aRefusalIsSaidInItsWords() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    store.send(.daemonEvent(.handover(.refused(projectPath: Self.path, reason: "no engine"))))
    await settle { sheet(store)?.stage != .asking }
    #expect(sheet(store)?.stage == .failed("no engine"))
  }

  @Test func aDaemonThatDoesNotAnswerIsNotWaitedForForever() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    await settle { await clock.isAwaited() }
    await clock.advance(by: .seconds(134))
    #expect(sheet(store)?.stage == .asking)
    await clock.advance(by: .seconds(2))
    await settle { sheet(store)?.stage != .asking }
    guard case .failed(let reason) = sheet(store)?.stage else {
      Issue.record("still asking")
      return
    }
    #expect(reason.contains("did not answer"))
  }

  @Test func whatWasUndoneUnseenStaysUntilSomebodyLooks() {
    let store = store()
    store.send(.daemonEvent(.handover(.changed(progress(.copy)))))
    let undone = HandoverProgress.Outcome.undone(reason: "the copy differs")
    store.send(.daemonEvent(.handover(.changed(progress(.copy, outcome: undone)))))
    #expect(store.withState { $0.handover.unseen[Self.path] } != nil)
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .over(undone))
    #expect(store.withState { $0.handover.unseen.isEmpty })
  }

  @Test func whatIsUnderWayIsKnownAfterTheAppStartsAgain() {
    let store = store()
    store.send(.daemonEvent(.handover(.underWay([progress(.prepare, .toMac)]))))
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.purpose == .takeBack)
    #expect(sheet(store)?.stage == .running(progress(.prepare, .toMac)))
  }

  @Test func takingBackAndRemovingWorkWithTheFeatureOff() async {
    let store = store(isRampedOn: false)
    store.send(.daemonEvent(status([Self.path])))
    #expect(store.withState { !$0.mayRemoveFromHost(Self.path) })
    store.send(.handover(.takeBackTapped(Self.path)))
    store.send(.handover(.confirmed))
    await arrival(of: .takeBack(projectPath: Self.path))
    #expect(sent.all == [.takeBack(projectPath: Self.path)])
    store.send(.handover(.closed))
    store.send(.daemonEvent(status([])))
    #expect(store.withState { $0.mayRemoveFromHost(Self.path) && !$0.mayHandOver(Self.path) })
    await sendsNothing(.removeTapped(Self.path), store)
    store.send(.handover(.confirmed))
    await arrival(of: .removeFromHost(projectPath: Self.path))
    #expect(sent.all.count == 2)
    store.send(.daemonEvent(.handover(.removal(projectPath: Self.path, refusal: "it is busy"))))
    #expect(sheet(store)?.stage == .failed("it is busy"))
    store.send(.handover(.closed))
    store.send(.handover(.removeTapped(Self.path)))
    store.send(.handover(.confirmed))
    await settle { sent.all.count == 3 }
    store.send(.daemonEvent(.handover(.removal(projectPath: Self.path, refusal: nil))))
    #expect(sheet(store)?.stage == .over(.finished))
  }

  @Test func theHostOfAnotherProjectIsNotOfferedForRemoval() {
    let store = store()
    store.send(
      .daemonEvent(
        .hostsChanged([HostStatus(host: "ssh://dev@build", state: .connected, projects: [])])))
    #expect(store.withState { !$0.mayRemoveFromHost(Self.path) })
  }

  @Test func aProjectWithoutARowCanBeTakenBack() async {
    let other = Self.host + "/srv/closed"
    let store = store(isRampedOn: false)
    store.send(.daemonEvent(status([other])))
    #expect(store.withState { $0.mayTakeBack(other) && !$0.mayHandOver(other) })
    store.send(.handover(.takeBackTapped(other)))
    store.send(.handover(.confirmed))
    await arrival(of: .takeBack(projectPath: other))
    #expect(sent.all == [.takeBack(projectPath: other)])
  }

  @Test func aHostWithoutAnyProjectOfOursIsListedWithAPathThatNamesIt() {
    let store = store()
    let bare = HostStatus(host: "ssh://dev@bare:2222", state: .connected, projects: [])
    let mine = HostStatus(host: Self.host, state: .connected, projects: [])
    store.send(.daemonEvent(.hostsChanged([bare, mine])))
    #expect(store.withState { $0.hostsWithoutProject } == [bare, mine])
    #expect(store.withState { $0.pathOn(mine) } == Self.path)
    let path = store.withState { $0.pathOn(bare) }
    #expect(
      RemoteProjectLocation.parse(projectPath: path).map(DelegatedProjects.host(of:)) == bare.host)
    #expect(store.withState { $0.mayRemoveFromHost(path) })
    #expect(self.store(isAvailable: false).withState { $0.hostsWithoutProject.isEmpty })
  }
}
