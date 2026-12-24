import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// `AppFeature` owns cross-project selection (which loop's terminal workspace is open,
/// which project's canvas is the fallback) and the list of open projects — both moved
/// up from `ProjectFeature` in the multi-project sidebar follow-up to Phase 4
/// (docs/07-roadmap.md#phase-4--projects), since a shared sidebar and detail pane
/// across several open projects can't have either live inside any one project's state.
/// `openLoop` (at most one loop's whole terminal workspace, see
/// `LoopWorkspaceFeature`) replaced a cross-loop tab bar in the follow-up after that.
@Suite
struct AppFeatureTests {
  // These have to be spelled the way `ProjectRegistry.canonicalize` leaves them, which
  // for `/tmp` is unchanged: the daemon names a project by its resolved path, and
  // selection now turns on matching that against the path the app asked for.
  private static let projectA = ProjectRef(path: "/tmp/project-a", name: "project-a")
  private static let projectB = ProjectRef(path: "/tmp/project-b", name: "project-b")

  private func makeTerminalLayoutStore() -> TerminalLayoutStore {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    return TerminalLayoutStore(baseDirectory: directory)
  }

  @Test
  @MainActor
  func openingTwoDifferentProjectsAddsBothAndAutoSelectsTheSecond() async {
    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    // Each folder is asked for the way a human asks for one — the graph that comes back
    // is the daemon answering *this* app, which is what earns the selection.
    await store.send(.welcome(.recentProjectTapped(Self.projectA)))
    await store.send(.daemonEvent(.graphChanged(LoopGraph(project: Self.projectA))))
    #expect(store.state.projects.count == 1)
    #expect(store.state.selectedProjectPath == Self.projectA.path)

    await store.send(.welcome(.recentProjectTapped(Self.projectB)))
    await store.send(.daemonEvent(.graphChanged(LoopGraph(project: Self.projectB))))
    #expect(store.state.projects.count == 2)
    #expect(store.state.selectedProjectPath == Self.projectB.path)
  }

  /// A project can arrive because *another* client opened it — `graphcode status
  /// <folder>`, which is how an editor plugin adds one, joins every running sidebar to
  /// the folder it persists. The row has to appear; the human's open terminal and their
  /// place in the sidebar must not move for it.
  @Test
  @MainActor
  func aProjectOpenedByAnotherClientAppearsWithoutStealingTheOpenWorkspace() async {
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.selectedProjectPath = Self.projectA.path
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.projectA.path,
      projectName: Self.projectA.name)

    let store = TestStore(initialState: state) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.daemonEvent(.graphChanged(LoopGraph(project: Self.projectB))))

    #expect(store.state.projects.count == 2)
    #expect(store.state.projects[id: Self.projectB.path] != nil)
    #expect(store.state.selectedProjectPath == Self.projectA.path)
    #expect(store.state.openLoop?.node.id == node.id)
  }

  @Test
  @MainActor
  func closingAProjectTakesItsOpenWorkspaceAndSelectionWithIt() async {
    // Selection and `openLoop` are cross-project, so removing a project from the sidebar
    // has to clear both — otherwise its terminal workspace stays on screen with nothing
    // in the sidebar pointing at it.
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: Self.projectB)))
    state.selectedProjectPath = Self.projectA.path

    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = makeTerminalLayoutStore()
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    await store.send(.projects(.element(id: Self.projectA.path, action: .nodeTapped(node.id))))
    #expect(store.state.openLoop != nil)

    await store.send(.projectCloseTapped(Self.projectA.path))
    #expect(store.state.projects.count == 1)
    #expect(store.state.openLoop == nil)
    // Falls back to a project that still exists rather than dangling on the closed one.
    #expect(store.state.selectedProjectPath == Self.projectB.path)
    // Closing must not forget the project — that's `.forgetProject`.
    #expect(await sentCommands.all == [.closeProject(path: Self.projectA.path)])
  }

  @Test
  @MainActor
  func removingTheLastProjectOnARemoteHostReleasesIt() async {
    let first = ProjectRef(path: "ssh://dev@build-box:22/srv/first", name: "first")
    let second = ProjectRef(path: "ssh://dev@build-box:22/srv/second", name: "second")
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: first)))
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: second)))
    let released = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { _ in }
      $0.remoteHostClient.release = { host in released.withValue { $0.append(host.authority) } }
    }
    store.exhaustivity = .off

    await store.send(.projectRemoveTapped(first.path)).finish()
    #expect(released.value.isEmpty)

    await store.send(.projectRemoveTapped(second.path)).finish()
    #expect(released.value == ["dev@build-box:22"])
  }

  @Test
  @MainActor
  func removingAProjectAlsoDropsItFromTheAddFolderMenu() async {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: Self.projectA)))
    state.welcome.recentProjects = [Self.projectA, Self.projectB]

    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    // Close keeps it in recents — that's what makes it one click away again.
    await store.send(.projectCloseTapped(Self.projectA.path))
    #expect(store.state.welcome.recentProjects.count == 2)

    await store.send(.projectRemoveTapped(Self.projectA.path))
    #expect(store.state.welcome.recentProjects.map(\.path) == [Self.projectB.path])

    let commands = await sentCommands.all
    #expect(commands.count == 2)
    #expect(commands.first == .closeProject(path: Self.projectA.path))
    #expect(commands.last == .forgetProject(path: Self.projectA.path))
  }

  @Test
  @MainActor
  func aGraphChangedForAnAlreadyOpenProjectUpdatesItInPlace() async {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.daemonEvent(.graphChanged(LoopGraph(project: Self.projectA))))
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    await store.send(
      .daemonEvent(.graphChanged(LoopGraph(project: Self.projectA, nodes: [node]))))
    // The update for an already-open project is forwarded via a `.send(.projects(...))`
    // effect rather than mutated inline — drain it before asserting.
    await store.receive(\.projects)

    #expect(store.state.projects.count == 1)
    #expect(store.state.projects[id: Self.projectA.path]?.graph.nodes.count == 1)
  }

  // The blocked-loop open gate itself — both sides of it, and the refusal notice — is
  // covered in `BlockedLoopGateTests`.

  @Test
  @MainActor
  func timeBasedNodeOpensItsWorkspace() async {
    let timeBasedNode = LoopNode(
      title: "Poll inbox", loopType: .timeBased,
      triggerPrompt: "/loop 1h Check for new reports")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [timeBasedNode])))
    state.selectedProjectPath = Self.projectA.path

    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = makeTerminalLayoutStore()
    }
    store.exhaustivity = .off

    // A time-based loop's recurrence runs inside an ordinary interactive session, so it
    // opens exactly like a turn-based one — that's what makes it steerable mid-run.
    await store.send(
      .projects(.element(id: Self.projectA.path, action: .nodeTapped(timeBasedNode.id))))
    #expect(store.state.openLoop?.node.id == timeBasedNode.id)
    #expect(store.state.openLoop?.node.triggerPrompt == "/loop 1h Check for new reports")
  }

  @Test
  @MainActor
  func openingAnIdleTurnBasedNodeOpensItsWorkspace() async {
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.selectedProjectPath = Self.projectA.path

    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = makeTerminalLayoutStore()
    }
    store.exhaustivity = .off

    await store.send(.projects(.element(id: Self.projectA.path, action: .nodeTapped(node.id))))
    #expect(store.state.openLoop?.node.id == node.id)
    #expect(store.state.openLoop?.layout.tabs.count == 1)
    #expect(store.state.selectedProjectPath == Self.projectA.path)
  }

  /// Issue #24, end to end: confirming the new-loop form opens the loop's workspace as
  /// soon as the daemon's broadcast delivers the node — the human asked for this loop,
  /// so the screen goes to it without a second tap.
  @Test
  @MainActor
  func aLoopCreatedFromTheFormOpensItsWorkspaceWhenTheBroadcastLands() async {
    var project = ProjectFeature.State(graph: LoopGraph(project: Self.projectA))
    project.draftTitle = "Research"
    project.draftGoal = "Say hello"
    project.draftLoopType = .goalBased
    var state = AppFeature.State()
    state.projects.append(project)
    state.selectedProjectPath = Self.projectA.path

    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = makeTerminalLayoutStore()
      $0.orchestratorClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(
      .projects(.element(id: Self.projectA.path, action: .createNodeConfirmed)))
    guard let draftID = store.state.projects[id: Self.projectA.path]?.draftID else {
      return #expect(Bool(false), "the project under test disappeared")
    }
    #expect(store.state.openLoop == nil)

    let created = LoopNode(id: draftID, title: "Research", checkDescription: "Sound?")
    await store.send(
      .daemonEvent(.graphChanged(LoopGraph(project: Self.projectA, nodes: [created]))))
    // The broadcast reaches the project as a forwarded `.daemonEvent`, which answers
    // with the `.nodeTapped` that opens the workspace — drain both.
    await store.receive(\.projects)
    await store.receive(\.projects)

    #expect(store.state.openLoop?.node.id == draftID)
    #expect(store.state.selectedProjectPath == Self.projectA.path)
    await store.finish()
  }

  @Test
  @MainActor
  func aGraphChangedRefreshesTheOpenWorkspacesNodeInPlace() async {
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.projectA.path,
      projectName: Self.projectA.name)

    let store = TestStore(initialState: state) {
      AppFeature()
    }
    store.exhaustivity = .off

    var succeededNode = node
    succeededNode.state = .succeeded
    await store.send(
      .daemonEvent(.graphChanged(LoopGraph(project: Self.projectA, nodes: [succeededNode]))))
    await store.receive(\.projects)

    #expect(store.state.openLoop?.node.state == .succeeded)
  }

  @Test
  @MainActor
  func tappingAProjectHeaderClosesTheOpenWorkspace() async {
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: Self.projectB)))
    state.selectedProjectPath = Self.projectA.path
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.projectA.path,
      projectName: Self.projectA.name)

    let store = TestStore(initialState: state) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.projectHeaderTapped(Self.projectB.path))
    #expect(store.state.openLoop == nil)
    #expect(store.state.selectedProjectPath == Self.projectB.path)
  }

  @Test
  @MainActor
  func aLoopsPrimarySurfaceExitingResolvesItOnTheDaemonWithNoHumanStepNeeded() async {
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.selectedProjectPath = Self.projectA.path
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.projectA.path,
      projectName: Self.projectA.name)

    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    await store.send(.openLoop(.primarySurfaceExited(succeeded: true)))
    #expect(
      await sentCommands.all == [
        .graphCommand(projectPath: Self.projectA.path, command: .nodeCheckApproved(node.id))
      ])
  }

  /// The keypress on the "Process exited. Press any key to close." screen: the dead
  /// workspace closes immediately, and the loop's node is deleted from the graph.
  @Test
  @MainActor
  func acknowledgingAPrimaryExitClosesTheWorkspaceAndDeletesTheNode() async {
    let node = LoopNode(title: "Hello", checkDescription: "Said?")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [node])))
    state.selectedProjectPath = Self.projectA.path
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.projectA.path,
      projectName: Self.projectA.name)

    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    await store.send(.openLoop(.primaryExitAcknowledged))
    #expect(store.state.openLoop == nil)
    #expect(store.state.selectedProjectPath == Self.projectA.path)
    #expect(
      await sentCommands.all == [
        .graphCommand(projectPath: Self.projectA.path, command: .deleteNode(node.id))
      ])
  }

  /// A quick chat's session ending the same way just puts the dead terminal away — a
  /// chat is not a node in any graph, and the chat itself outlives its session.
  @Test
  @MainActor
  func acknowledgingAQuickChatsExitOnlyClosesTheWorkspace() async {
    let chat = QuickChat(title: "Chat")
    var state = AppFeature.State()
    state.quickChats.append(chat)
    let node = LoopNode(id: chat.id, title: chat.title, loopType: .composite)
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "",
      projectName: chat.title)

    let sentCommands = SentCommandsBox()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in await sentCommands.append(command) }
    }
    store.exhaustivity = .off

    await store.send(.openLoop(.primaryExitAcknowledged))
    #expect(store.state.openLoop == nil)
    #expect(await sentCommands.all.isEmpty)
  }

  /// ⇧⌘]/⇧⌘[ walk the same flattened list the sidebar draws — across projects, skipping
  /// loops a tap couldn't open (`opensOnHumanTap`), wrapping at the ends — and go
  /// through `.nodeTapped` rather than a path of their own, so what the shortcut opens
  /// is exactly what a click would. The gated loop here is unattended: a blocked
  /// *turn-based* loop opens on a tap now, so it is no longer skipped.
  @Test
  @MainActor
  func loopCycleShortcutStepsAcrossProjectsSkippingGatedLoops() async {
    let first = LoopNode(title: "First", checkDescription: "c")
    var blocked = LoopNode(
      title: "Blocked", loopType: .goalBased, goal: GoalSpec(summary: "g"))
    blocked.state = .blocked
    let last = LoopNode(title: "Last", checkDescription: "c")
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectA, nodes: [first, blocked])))
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.projectB, nodes: [last])))
    state.selectedProjectPath = Self.projectA.path

    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = makeTerminalLayoutStore()
    }
    store.exhaustivity = .off

    // No workspace open yet: "next" starts at the top of the sidebar.
    await store.send(.selectNextLoop)
    await store.receive(\.projects)
    #expect(store.state.openLoop?.node.id == first.id)

    // Steps over the blocked loop and crosses the project boundary in one move.
    await store.send(.selectNextLoop)
    await store.receive(\.projects)
    #expect(store.state.openLoop?.node.id == last.id)
    #expect(store.state.selectedProjectPath == Self.projectB.path)

    // Off the end wraps back to the beginning.
    await store.send(.selectNextLoop)
    await store.receive(\.projects)
    #expect(store.state.openLoop?.node.id == first.id)

    // And the previous direction wraps the other way.
    await store.send(.selectPreviousLoop)
    await store.receive(\.projects)
    #expect(store.state.openLoop?.node.id == last.id)
  }
}

private actor SentCommandsBox {
  private(set) var all: [DaemonCommand] = []
  func append(_ command: DaemonCommand) { all.append(command) }
}
