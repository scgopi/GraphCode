import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// A host that is away: nothing that needs it is sent, mail still is, and a project the
/// Mac runs itself notices nothing.
@MainActor
@Suite
struct HostGuardTests {
  private static let path = "ssh://dev@box.example/srv/app"
  private static let localPath = "/tmp/guard-local"
  private static let host = "ssh://dev@box.example"
  private let first = LoopNode(title: "First", loopType: .goalBased, goal: GoalSpec(summary: "a"))
  private let second = LoopNode(title: "Second", loopType: .sketch)

  private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [DaemonCommand] = []
    func append(_ command: DaemonCommand) { lock.withLock { commands.append(command) } }
    var all: [DaemonCommand] { lock.withLock { commands } }
  }

  private static func status(
    _ state: HostStatus.State, waiting: Int = 0, projects: [String] = [path]
  ) -> HostStatus {
    HostStatus(
      host: host, state: state, waitingMessages: waiting,
      projects: projects.map { .init(path: $0, asOf: Date(timeIntervalSince1970: 1000)) })
  }

  private static let away = HostStatus.State.away(
    since: Date(timeIntervalSince1970: 2000), reason: "cannot be reached")

  private func graph(_ path: String) -> LoopGraph {
    var graph = LoopGraph(
      project: ProjectRef(path: path, name: "app"), nodes: [first, second])
    graph.edges.append(LoopEdge(from: first.id, to: second.id, kind: .handoff))
    return graph
  }

  private func store(_ path: String = path, sent: Sent) -> StoreOf<AppFeature> {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: graph(path)))
    state.selectedProjectPath = path
    return Store(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { sent.append($0) }
      $0.orchestratorClient.connect = { AsyncStream { $0.finish() } }
      $0.gitClient.listWorktrees = { _ in [] }
      $0.gitClient.inspectWorktrees = { _ in [] }
      $0.terminalLayoutStore = TerminalLayoutStore(
        baseDirectory: FileManager.default.temporaryDirectory
          .appendingPathComponent("host-guard-\(UUID().uuidString)", isDirectory: true))
    }
  }

  /// Every request about a project that only its own daemon can carry out.
  private func requests(_ graph: LoopGraph) -> [(String, ProjectFeature.Action)] {
    let edge = graph.edges[0].id
    return [
      ("new loop", .addNodeButtonTapped(parentBackend: .claudeCode)),
      ("new entry", .addEntryLoopTapped), ("new after", .addChildNodeTapped(first.id)),
      ("new child", .newChildLoopTapped(first.id)), ("create", .createNodeConfirmed),
      ("entry", .markAsEntryTapped(second.id)),
      ("edge", .edgeDrawn(from: second.id, to: first.id)),
      ("delete", .deleteNodeRequested(first.id)), ("rename", .renameNodeRequested(first.id)),
      ("promote", .promoteNodeRequested(second.id, to: .goalBased)),
      ("delete edge", .deleteEdgeTapped(edge)), ("stop", .stopNodeTapped(first.id)),
      ("pilot", .pilotCompositeTapped(first.id)), ("arm", .armCompositeTapped(first.id)),
      ("move", .reparentRequested(nodeID: second.id, newParent: nil)),
      ("cut", .rewire(.cutNodeRequested(second.id))),
      ("rewire", .rewire(.edgeDropped(edgeID: edge, onto: first.id))),
      ("detach", .detachTemplateTapped(first.id)),
      ("from template", .startFromTemplateTapped(first.id)),
    ]
  }

  /// For what must not come, which no condition can wait for.
  private func pause() async { try? await Task.sleep(for: .milliseconds(60)) }

  @Test func whileTheHostIsAwayNothingThatNeedsItIsSentAndNoFormOpens() async {
    for state in [Self.away, .connecting, .refused(reason: "too old")] {
      let sent = Sent()
      let store = store(sent: sent)
      store.send(.daemonEvent(.hostsChanged([Self.status(state)])))
      let before = store.withState { $0.projects[id: Self.path]?.host }
      #expect(before == Self.status(state))
      for (index, (name, action)) in requests(graph(Self.path)).enumerated() {
        store.send(.projects(.element(id: Self.path, action: action)))
        let project = store.withState { $0.projects[id: Self.path] }
        #expect(project?.heldRequests == index + 1, "\(name) was not held")
        #expect(project?.showingNewNodeForm == false, "\(name) opened the form")
        #expect(project?.pendingEdge == nil, "\(name) opened the edge form")
        #expect(project?.nodePendingPromotion == nil, "\(name) opened the promotion")
      }
      store.send(.stopNodeTapped(projectPath: Self.path, nodeID: first.id))
      store.send(.projectDeleteLoopsConfirmed(Self.path))
      #expect(store.withState { $0.pendingLoopRename == nil && $0.pendingLoopDeletion == nil })
      await pause()
      #expect(sent.all.isEmpty, "\(state): \(sent.all)")
      #expect(store.withState { $0.welcome.errorMessage } == nil)
    }
  }

  @Test func aProjectOfThisMacIsNotTouchedByAHostThatIsAway() async {
    let sent = Sent()
    let store = store(Self.localPath, sent: sent)
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.projects(.element(id: Self.localPath, action: .stopNodeTapped(first.id))))
    store.send(
      .projects(.element(id: Self.localPath, action: .addNodeButtonTapped(parentBackend: nil))))
    let stop = DaemonCommand.graphCommand(
      projectPath: Self.localPath, command: .stopNode(first.id))
    await settle { sent.all.contains(stop) }
    let project = store.withState { $0.projects[id: Self.localPath] }
    #expect(project?.host == nil)
    #expect(project?.heldRequests == 0)
    #expect(project?.showingNewNodeForm == true)
  }

  @Test func whenTheHostIsBackEverythingWorksAgain() async {
    let sent = Sent()
    let store = store(sent: sent)
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.projects(.element(id: Self.path, action: .stopNodeTapped(first.id))))
    store.send(.daemonEvent(.hostsChanged([Self.status(.connected)])))
    #expect(store.withState { $0.projects[id: Self.path]?.heldRequests } == 0)
    store.send(.projects(.element(id: Self.path, action: .stopNodeTapped(first.id))))
    await settle { !sent.all.isEmpty }
    await pause()
    #expect(sent.all == [.graphCommand(projectPath: Self.path, command: .stopNode(first.id))])
  }

  @Test func aLoopOpensWithoutItsTerminalAndAPostStillGoes() async {
    let sent = Sent()
    let store = store(sent: sent)
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.projects(.element(id: Self.path, action: .nodeTapped(first.id))))
    #expect(store.withState { $0.openLoop?.node.id } == first.id)
    let tabs = store.withState { $0.openLoop?.layout.tabs.count }
    store.send(.openLoop(.newTabButtonTapped))
    store.send(.openLoop(.restartLoopTapped))
    store.send(.openLoop(.stopLoopTapped))
    store.send(.sessionRestart(.openLoopTapped))
    #expect(store.withState { $0.openLoop?.node.id } == first.id)
    #expect(store.withState { $0.openLoop?.layout.tabs.count } == tabs)
    store.send(.openLoop(.mailroomPostSubmitted(text: "hello", topic: nil)))
    await settle { !sent.all.isEmpty }
    await pause()
    #expect(
      sent.all == [
        .graphCommand(
          projectPath: Self.path, command: .mailroomPost(text: "hello", topic: nil, from: nil))
      ])
  }

  @Test func aDialogThatWasOpenWhenTheHostLeftClosesAndChangesNothing() async {
    let sent = Sent()
    let store = store(sent: sent)
    store.send(.projects(.element(id: Self.path, action: .renameNodeRequested(first.id))))
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.projects(.element(id: Self.path, action: .renameNodeConfirmed)))
    #expect(store.withState { $0.pendingLoopRename } == nil)
    await pause()
    #expect(sent.all.isEmpty)
  }

  @Test func whatWasTypedForANewLoopSurvivesAHostThatLeaves() async {
    let sent = Sent()
    let store = store(sent: sent)
    store.send(.projects(.element(id: Self.path, action: .addNodeButtonTapped(parentBackend: nil))))
    store.send(
      .projects(.element(id: Self.path, action: .binding(.set(\.draftGoal, "long words")))))
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.projects(.element(id: Self.path, action: .createNodeConfirmed)))
    await pause()
    let project = store.withState { $0.projects[id: Self.path] }
    #expect(project?.showingNewNodeForm == true)
    #expect(project?.draftGoal == "long words")
    #expect(sent.all.isEmpty)
  }

  @Test func restartAllLeavesOutTheHostThatIsAway() async {
    let sent = Sent()
    let store = store(sent: sent)
    store.send(.daemonEvent(.graphChanged(graph(Self.localPath))))
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.sessionRestart(.allConfirmed))
    await settle { !sent.all.isEmpty }
    await pause()
    #expect(sent.all == [.graphCommand(projectPath: Self.localPath, command: .restartSessions)])
  }

  @Test func aProjectThatArrivesLaterKnowsItsHost() {
    let store = store(Self.localPath, sent: Sent())
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(.daemonEvent(.graphChanged(graph(Self.path))))
    #expect(store.withState { $0.projects[id: Self.path]?.host } == Self.status(Self.away))
    store.send(.daemonEvent(.hostsChanged([])))
    #expect(store.withState { $0.projects[id: Self.path]?.host } == nil)
  }

  @Test func aProjectAHostRunsWithoutARowIsListedOnceTheSidebarIsFilled() {
    let other = Self.host + "/srv/other"
    let store = store(sent: Sent())
    store.send(
      .daemonEvent(.hostsChanged([Self.status(.connected, projects: [Self.path, other])])))
    #expect(store.withState { $0.projectsWithoutRow.isEmpty })
    store.send(.daemonEvent(.graphChanged(graph(LoopGraphScope.globalPath))))
    #expect(store.withState { $0.projectsWithoutRow.map(\.path) } == [other])
    store.send(.daemonEvent(.graphChanged(graph(other))))
    #expect(store.withState { $0.projectsWithoutRow.isEmpty })
  }

  @Test func aTerminalThatEndsWhileTheHostIsAwayIsNotAFinishedLoop() async {
    for succeeded in [true, false] {
      let sent = Sent()
      let retired = LockIsolated<[UUID]>([])
      let store = withDependencies {
        $0.terminalSurfaceClient.retire = { ids in retired.withValue { $0 += ids } }
      } operation: {
        self.store(sent: sent)
      }
      store.send(.projects(.element(id: Self.path, action: .nodeTapped(first.id))))
      let agent = store.withState {
        $0.openLoop?.layout.tabs.flatMap(\.surfaces).first(where: \.launchesClaudeCode)?.id
      }
      store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
      store.send(.openLoop(.primarySurfaceExited(succeeded: succeeded)))
      await settle { !retired.value.isEmpty }
      await pause()
      #expect(store.withState { $0.openLoop?.node.state } == first.state)
      #expect(sent.all.isEmpty)
      #expect(agent != nil && retired.value == [agent].compactMap { $0 })
      store.send(.openLoop(.primaryExitAcknowledged))
      #expect(store.withState { $0.openLoop?.node.id } == first.id)
    }
  }

  @Test func panesStillCloseWhileTheHostIsAway() {
    let store = store(sent: Sent())
    store.send(.projects(.element(id: Self.path, action: .nodeTapped(first.id))))
    store.send(.openLoop(.newTabButtonTapped))
    let shell = store.withState { $0.openLoop?.layout.tabs.last }
    #expect(store.withState { $0.openLoop?.layout.tabs.count } == 2)
    store.send(.daemonEvent(.hostsChanged([Self.status(Self.away)])))
    store.send(
      .openLoop(.paneClosed(tabID: shell?.id ?? UUID(), surfaceID: shell?.surfaces[0].id ?? UUID()))
    )
    #expect(store.withState { $0.openLoop?.layout.tabs.count } == 1)
  }

  @Test func onlyAPaneWithoutASurfaceGivesWayWhileTheHostIsAway() {
    typealias View = LoopWorkspaceView
    #expect(View.showsHostAwayPane(isHostAway: true, isRetained: false))
    #expect(!View.showsHostAwayPane(isHostAway: true, isRetained: true))
    #expect(!View.showsHostAwayPane(isHostAway: false, isRetained: false))
    #expect(!View.showsHostAwayPane(isHostAway: false, isRetained: true))
  }
}
