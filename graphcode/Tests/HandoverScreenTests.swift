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

  private func settle() async { try? await Task.sleep(for: .milliseconds(80)) }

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
      store.send(.handover(.handOverTapped(Self.path)))
      #expect(sheet(store) == nil)
    }
    await settle()
    #expect(sent.all.isEmpty)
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
    await settle()
    #expect(sent.all == [.preview(projectPath: Self.path)])
    let offer = HandoverOffer(
      projectPath: Self.path, otherProjects: ["ssh://dev@build-box/srv/b"],
      warnings: [HandoverOffer.noStartAfterReboot])
    store.send(.daemonEvent(.handover(.offer(offer))))
    #expect(sheet(store)?.stage == .confirm(offer))
    store.send(.handover(.confirmed))
    await settle()
    #expect(
      sent.all.last
        == .handOver(projectPath: Self.path, confirmedProjects: ["ssh://dev@build-box/srv/b"]))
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
    store.send(
      .daemonEvent(
        .handover(.offer(HandoverOffer(projectPath: Self.path, obstacle: "no space left")))))
    store.send(.handover(.confirmed))
    await settle()
    #expect(sent.all == [.preview(projectPath: Self.path)])
  }

  @Test func closingTheSheetStopsNothingAndTheRowBringsItBack() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    store.send(.daemonEvent(.handover(.offer(HandoverOffer(projectPath: Self.path)))))
    store.send(.handover(.confirmed))
    store.send(.handover(.closed))
    await settle()
    #expect(sent.all.last == .handOver(projectPath: Self.path, confirmedProjects: []))
    #expect(!sent.all.contains(.cancel(projectPath: Self.path)))
    store.send(.daemonEvent(.handover(.changed(progress(.pause)))))
    #expect(sheet(store) == nil)
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .running(progress(.pause)))
  }

  @Test func aCancelIsSentOnlyWhileItIsAllowedAndARefusalOfItEndsNothing() async {
    let store = store()
    store.send(.daemonEvent(.handover(.changed(progress(.switchOwner, mayCancel: false)))))
    store.send(.handover(.progressTapped(Self.path)))
    store.send(.handover(.cancelTapped))
    await settle()
    #expect(sent.all.isEmpty)
    store.send(.daemonEvent(.handover(.changed(progress(.copy)))))
    store.send(.handover(.cancelTapped))
    await settle()
    #expect(sent.all == [.cancel(projectPath: Self.path)])
    store.send(.daemonEvent(.handover(.refused(projectPath: Self.path, reason: "too late"))))
    await settle()
    #expect(sheet(store)?.stage == .running(progress(.copy)))
    #expect(sheet(store)?.note == "too late")
  }

  @Test func aRefusalIsSaidInItsWords() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    store.send(.daemonEvent(.handover(.refused(projectPath: Self.path, reason: "no engine"))))
    await settle()
    #expect(sheet(store)?.stage == .failed("no engine"))
  }

  @Test func aDaemonThatDoesNotAnswerIsNotWaitedForForever() async {
    let store = store()
    store.send(.handover(.handOverTapped(Self.path)))
    await settle()
    await clock.advance(by: .seconds(134))
    #expect(sheet(store)?.stage == .asking)
    await clock.advance(by: .seconds(2))
    await settle()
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
    #expect(store.withState { $0.handover.undone[Self.path] } != nil)
    store.send(.handover(.progressTapped(Self.path)))
    #expect(sheet(store)?.stage == .over(undone))
    #expect(store.withState { $0.handover.undone.isEmpty })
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
    await settle()
    #expect(sent.all == [.takeBack(projectPath: Self.path)])
    store.send(.handover(.closed))
    store.send(.daemonEvent(status([])))
    #expect(store.withState { $0.mayRemoveFromHost(Self.path) && !$0.mayHandOver(Self.path) })
    store.send(.handover(.removeTapped(Self.path)))
    #expect(sent.all.count == 1)
    store.send(.handover(.confirmed))
    await settle()
    #expect(sent.all.last == .removeFromHost(projectPath: Self.path))
    store.send(.daemonEvent(.handover(.removal(projectPath: Self.path, refusal: "it is busy"))))
    #expect(sheet(store)?.stage == .failed("it is busy"))
    store.send(.handover(.closed))
    store.send(.handover(.removeTapped(Self.path)))
    store.send(.handover(.confirmed))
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
    await settle()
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
