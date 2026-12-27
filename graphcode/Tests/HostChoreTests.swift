import Clocks
import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Updating GraphCode on a host and removing it: both take minutes, and nobody keeps a sheet
/// open that long.
@MainActor
@Suite
struct HostChoreTests {
  private static let path = "ssh://dev@build-box/srv/app"
  private static let other = "ssh://dev@build-box/srv/other"
  private static let host = "ssh://dev@build-box"

  private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [HandoverRequest] = []
    func append(_ command: DaemonCommand) {
      guard case .handover(let request) = command else { return }
      lock.withLock { requests.append(request) }
    }
    var all: [HandoverRequest] { lock.withLock { requests } }
  }

  private let sent = Sent()
  private let clock = TestClock()

  private func store(
    isRampedOn: Bool = true, version: String? = "0.1.91", projects: [String] = [Self.path]
  ) -> StoreOf<AppFeature> {
    var state = AppFeature.State()
    state.handover.macVersion = "0.1.92"
    for path in [Self.path, Self.other] {
      state.projects.append(
        ProjectFeature.State(graph: LoopGraph(project: ProjectRef(path: path, name: "app"))))
    }
    let store = Store(initialState: state) {
      AppFeature()
    } withDependencies: { [sent, clock] in
      $0.orchestratorClient.send = { sent.append($0) }
      $0.continuousClock = clock
      $0.gitClient.listWorktrees = { _ in [] }
      $0.gitClient.inspectWorktrees = { _ in [] }
    }
    RemoteDaemons.$rampOverride.withValue(isRampedOn) {
      _ = store.send(.daemonEvent(.handover(.underWay([]))))
    }
    tell(store, version, projects)
    return store
  }

  private func tell(
    _ store: StoreOf<AppFeature>, _ version: String?, _ projects: [String] = [Self.path],
    _ state: HostStatus.State = .connected
  ) {
    store.send(
      .daemonEvent(
        .hostsChanged([
          HostStatus(
            host: Self.host, state: state, projects: projects.map { .init(path: $0) },
            version: version)
        ])))
  }

  private func stage(_ store: StoreOf<AppFeature>) -> HandoverState.Sheet.Stage? {
    store.withState { $0.handover.sheet?.stage }
  }
  private func start(_ action: HandoverState.Action, _ store: StoreOf<AppFeature>) async {
    let before = sent.all.count
    store.send(.handover(action))
    store.send(.handover(.confirmed))
    await settle { sent.all.count > before }
  }

  @Test(arguments: [
    ("0.1.91", true), ("0.1.92-beta3", true), ("0.1.92", false), ("0.1.93", false),
    ("unversioned", false), (nil, false),
  ])
  func onlyAnOlderHostIsOfferedAnUpdate(version: String?, isOffered: Bool) {
    let store = store(version: version)
    #expect(store.withState { $0.versionsToUpdate(Self.path) != nil } == isOffered)
    store.send(.handover(.updateTapped(Self.path)))
    #expect((stage(store) != nil) == isOffered)
  }

  /// A project may only be taken back once its host is updated.
  @Test func anUpdateWorksWithTheFeatureOffWhileAHostIsInUse() async {
    let store = store(isRampedOn: false)
    #expect(store.withState { $0.versionsToUpdate(Self.path) } != nil)
    #expect(store.withState { !$0.mayHandOver(Self.path) })
    await start(.updateTapped(Self.path), store)
    #expect(sent.all == [.updateHost(projectPath: Self.path)])

    let unused = self.store(isRampedOn: false)
    unused.send(.daemonEvent(.hostsChanged([])))
    #expect(unused.withState { $0.versionsToUpdate(Self.path) } == nil)
    unused.send(.handover(.updateTapped(Self.path)))
    #expect(stage(unused) == nil)
  }

  @Test func anUpdateNeedsAHostThatAnswers() {
    let store = store()
    tell(store, "0.1.91", [Self.path], .away(since: Date(), reason: "asleep"))
    #expect(store.withState { $0.versionsToUpdate(Self.path) } == nil)
    tell(store, "0.1.91", [Self.path], .refused(reason: "too old"))
    #expect(store.withState { $0.versionsToUpdate(Self.path) } != nil)
  }

  @Test func anUpdateShowsBothVersionsAndIsAskedForOnce() async {
    let store = store()
    store.send(.handover(.updateTapped(Self.path)))
    #expect(store.withState { $0.handover.sheet?.versions } == .init(host: "0.1.91", mac: "0.1.92"))
    #expect(sent.all.isEmpty)
    store.send(.handover(.confirmed))
    await settle { !sent.all.isEmpty }
    #expect(sent.all == [.updateHost(projectPath: Self.path)])
    store.send(.handover(.closed))
    for path in [Self.path, Self.other] {
      #expect(store.withState { $0.versionsToUpdate(path) } == nil)
      #expect(store.withState { !$0.mayHandOver(path) && !$0.mayRemoveFromHost(path) })
    }
    store.send(.handover(.progressTapped(Self.path)))
    #expect(stage(store) == .running(nil))
    store.send(.daemonEvent(.handover(.hostUpdate(projectPath: Self.path, refusal: nil))))
    #expect(stage(store) == .over(.finished))
    #expect(store.withState { $0.handover.chores.isEmpty })
  }

  @Test func aRefusalAfterTheSheetWasClosedWaitsOnTheRow() async {
    let store = store(projects: [])
    await start(.removeTapped(Self.path), store)
    store.send(.handover(.closed))
    #expect(store.withState { $0.chore(on: Self.host)?.chore } == .init(purpose: .remove))
    #expect(store.withState { !$0.mayRemoveFromHost(Self.path) })
    store.send(.daemonEvent(.handover(.removal(projectPath: Self.path, refusal: "it is busy"))))
    #expect(stage(store) == nil)
    #expect(store.withState { $0.chore(on: Self.host)?.chore.refusal } == "it is busy")
    #expect(store.withState { $0.mayRemoveFromHost(Self.path) })
    store.send(.handover(.progressTapped(Self.path)))
    #expect(stage(store) == .failed("it is busy"))
    #expect(store.withState { $0.handover.chores.isEmpty })
  }

  @Test func theWordsForASecondRequestAreShownInTheSheet() async {
    let store = store()
    await start(.updateTapped(Self.path), store)
    store.send(
      .daemonEvent(.handover(.hostUpdate(projectPath: Self.path, refusal: "It runs already."))))
    #expect(stage(store) == .failed("It runs already."))
    #expect(store.withState { $0.handover.chores.isEmpty })
  }

  @Test func theHostItselfProvesWhatALostAnswerWouldHaveSaid() async {
    let updating = store()
    await start(.updateTapped(Self.path), updating)
    updating.send(.handover(.closed))
    tell(updating, "0.1.91")
    #expect(updating.withState { !$0.handover.chores.isEmpty })
    tell(updating, "0.1.92")
    #expect(updating.withState { $0.handover.chores.isEmpty })

    let removing = store(projects: [])
    await start(.removeTapped(Self.path), removing)
    removing.send(.daemonEvent(.hostsChanged([])))
    #expect(stage(removing) == .over(.finished))
    #expect(removing.withState { $0.handover.chores.isEmpty })
  }

  private func tellUpdate(
    _ store: StoreOf<AppFeature>, _ update: HostStatus.Update?, version: String = "0.1.91"
  ) {
    store.send(
      .daemonEvent(
        .hostsChanged([
          HostStatus(
            host: Self.host, state: .connected,
            projects: [.init(path: Self.path), .init(path: Self.other)], version: version,
            update: update)
        ])))
  }

  private func row(_ store: StoreOf<AppFeature>, _ path: String = Self.path) -> String? {
    store.withState {
      HandoverMark(progress: nil, unseen: nil, chore: $0.choreOnRow(path), onTap: {}).words
    }
  }

  @Test func anUpdateThatNobodyAskedForIsShownLikeOneByHand() {
    let store = store()
    tellUpdate(store, .init(version: "0.1.92"))
    for path in [Self.path, Self.other] {
      #expect(row(store, path) == "Updating…")
      #expect(store.withState { $0.versionsToUpdate(path) } == nil)
    }
    store.send(.handover(.progressTapped(Self.path)))
    #expect(stage(store) == .running(nil))
    store.send(.handover(.closed))

    tellUpdate(store, .init(version: "0.1.92", failure: "It did not start."))
    #expect(row(store) == "Not updated")
    #expect(store.withState { $0.versionsToUpdate(Self.path) } != nil)
    store.send(.handover(.progressTapped(Self.path)))
    #expect(stage(store) == .failed("It did not start."))
    #expect(row(store) == nil)
    tellUpdate(store, .init(version: "0.1.92", failure: "It did not start."))
    #expect(row(store) == nil)
    #expect(store.withState { $0.versionsToUpdate(Self.path) } != nil)
    tellUpdate(store, .init(version: "0.1.93", failure: "It did not start."))
    #expect(row(store) == "Not updated")
  }

  @Test func anUpdateThatNobodyAskedForEndsQuietly() {
    let store = store()
    tellUpdate(store, .init(version: "0.1.92"))
    store.send(.handover(.progressTapped(Self.path)))
    tellUpdate(store, nil, version: "0.1.92")
    #expect(row(store) == nil)
    #expect(stage(store) == .over(.finished))
  }

  @Test func theSheetOfAnUpdateThatNobodyAskedForFollowsIt() {
    let store = store()
    tellUpdate(store, .init(version: "0.1.92"))
    store.send(.handover(.progressTapped(Self.path)))
    tellUpdate(store, .init(version: "0.1.92", failure: "It did not start."))
    #expect(stage(store) == .failed("It did not start."))
    #expect(row(store) == nil)

    tellUpdate(store, .init(version: "0.1.92"))
    store.send(.handover(.progressTapped(Self.path)))
    tellUpdate(store, nil)
    #expect(stage(store) == nil)
    #expect(row(store) == nil)
  }

  /// One by hand on one project keeps its place, and is not shown on the others.
  @Test func whatWasAskedForGoesBeforeWhatWasNot() async {
    let store = store()
    await start(.updateTapped(Self.other), store)
    store.send(.handover(.closed))
    tellUpdate(store, .init(version: "0.1.92", failure: "earlier"))
    #expect(row(store, Self.other) == "Updating…")
    #expect(row(store) == nil)
  }

  @Test func theListSaysWhyTheDaemonCannotBeRemovedYet() {
    let store = store()
    #expect(store.withState { $0.removalObstacle(Self.path) }?.contains("a project") == true)
    tell(store, "0.1.91", [Self.path, Self.other])
    #expect(store.withState { $0.removalObstacle(Self.path) }?.contains("2 projects") == true)
    tell(store, "0.1.91", [])
    #expect(store.withState { $0.removalObstacle(Self.path) } == nil)
  }

  @Test func withoutAnAnswerTheRowSaysSoInTheEnd() async {
    let store = store(projects: [])
    await start(.removeTapped(Self.path), store)
    store.send(.handover(.closed))
    await settle { await clock.isAwaited() }
    await clock.advance(by: .seconds(376))
    await settle { store.withState { $0.handover.chores[Self.path]?.refusal } != nil }
  }

  @Test func anAnswerDoesNotTouchTheSheetOfAnotherQuestion() async {
    let store = store()
    await start(.updateTapped(Self.path), store)
    store.send(.handover(.closed))
    store.send(.handover(.takeBackTapped(Self.path)))
    store.send(.daemonEvent(.handover(.hostUpdate(projectPath: Self.path, refusal: "no space"))))
    #expect(stage(store) == .confirm(nil))
    #expect(store.withState { $0.handover.chores[Self.path]?.refusal } == "no space")
  }

  @Test func onlyADaemonThatServesTellsItsVersion() {
    #expect(
      RemoteDaemons.$servingOverride.withValue(false) { DaemonIdentity.announcedVersion } == nil)
    #expect(
      RemoteDaemons.$servingOverride.withValue(true) { DaemonIdentity.announcedVersion }
        == DaemonIdentity.version)
    #expect(DaemonIdentity.readable("0.1.92\u{1B}[31m") == nil)
  }

  @Test(arguments: [
    ("/home/dev/.graphcode/versions/0.1.92-beta1-0a1b2c3d/graphcoded", "0.1.92-beta1"),
    ("/home/dev/.graphcode/versions/0.1.92-0a1b2c3d/graphcoded (deleted)", "0.1.92"),
    ("/home/dev/.graphcode/versions/0.1.92/graphcoded", nil),
    ("/home/dev/.graphcode/versions/test-0a1b2c3d/graphcoded", nil),
    ("/usr/local/bin/graphcoded", nil),
  ])
  func aHostsDaemonKnowsItsVersionFromItsFolder(path: String, version: String?) {
    #expect(DaemonIdentity.installedVersion(executable: path) == version)
  }

  @Test func aDaemonWithoutAVersionLeavesItOutOfTheGreeting() throws {
    #expect(DaemonIdentity.readable("unversioned") == nil)
    let hello = try JSONEncoder().encode(
      DaemonWireEnvelope.helloResponse(
        selectedVersion: 2, capabilities: ["relay.v1"],
        software: DaemonIdentity.readable("unversioned")))
    #expect(!String(decoding: hello, as: UTF8.self).contains("software"))
    #expect(HostLinkWire.objection(to: hello, from: "box") == nil)
    let version = HostLinkWire.version(in: hello)
    #expect(version == nil)
    #expect(store(version: version).withState { $0.versionsToUpdate(Self.path) } == nil)
  }

  @Test(
    arguments: [
      ("0.1.91", "0.1.91"), ("0.1.92-beta1", "0.1.92-beta1"),
      ("0." + String(repeating: "1", count: 39), nil), ("0.1.91\n0.1.92", nil), ("0.1.91 ", nil),
      ("\u{1B}[31m0.1.91", nil), ("0.1.91/../..", nil), ("0.1.\u{0669}", nil), ("", nil),
      ("v0.1.91", nil),
    ] as [(String, String?)])
  func anOddVersionInAGreetingIsDroppedAndTheHostStillWorks(sent: String, read: String?) throws {
    let hello = try JSONEncoder().encode(
      DaemonWireEnvelope.helloResponse(
        selectedVersion: 2, capabilities: ["relay.v1"], software: sent))
    #expect(HostLinkWire.version(in: hello) == read)
    #expect(HostLinkWire.objection(to: hello, from: "box") == nil)
  }

  @Test func aVersionThatIsNoTextDoesNotCostTheConnection() throws {
    var fields = try #require(
      try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(
          DaemonWireEnvelope.helloResponse(selectedVersion: 2, capabilities: ["relay.v1"])))
        as? [String: Any])
    fields["software"] = 7
    let hello = try JSONSerialization.data(withJSONObject: fields)
    #expect(HostLinkWire.version(in: hello) == nil)
    #expect(HostLinkWire.objection(to: hello, from: "box") == nil)
  }
}
