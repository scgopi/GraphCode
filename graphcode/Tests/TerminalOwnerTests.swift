import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// An open terminal when its project goes to another machine, or comes back. Both of its
/// dials were fixed when it was built, so it has to be built again.
@MainActor
@Suite
struct TerminalOwnerTests {
  private static let path = "ssh://dev@box.example/srv/app"
  private static let other = "ssh://dev@box.example/srv/other"

  private func terminal() -> GhosttyTerminalNSView {
    GhosttyTerminalNSView(command: ["/bin/cat"], workingDirectory: nil, environment: [:])
  }

  private func add(
    _ id: UUID, to store: TerminalSurfaceStore, _ path: String = path, host: Bool
  ) -> GhosttyTerminalNSView {
    store.surface(for: id, origin: TerminalOrigin(projectPath: path, isRunByHost: host)) {
      terminal()
    }
  }

  // MARK: - Which terminals are closed

  @Test(arguments: [false, true])
  func onlyTheTerminalsOfAProjectWithAnotherOwnerAreClosed(toHost: Bool) {
    let store = TerminalSurfaceStore()
    let (agent, shell, else1, local) = (UUID(), UUID(), UUID(), UUID())
    for id in [agent, shell] { _ = add(id, to: store, host: !toHost) }
    _ = add(else1, to: store, Self.other, host: false)
    _ = store.surface(for: local) { terminal() }
    let owners = [Self.path: toHost, Self.other: false]

    #expect(store.retireForNewOwner { owners[$0] } == [agent, shell])
    #expect(!store.isRetained(agent) && !store.isRetained(shell))
    #expect(store.isRetained(else1) && store.isRetained(local))

    _ = add(agent, to: store, host: toHost)
    #expect(store.retireForNewOwner { owners[$0] }.isEmpty)
    #expect(store.isRetained(agent))
    store.retireAll()
  }

  @Test
  func aListThatCannotBeReadClosesNothing() {
    let store = TerminalSurfaceStore()
    let id = UUID()
    _ = add(id, to: store, host: false)
    #expect(store.retireForNewOwner { _ in nil }.isEmpty)
    #expect(store.isRetained(id))
    store.retireAll()
  }

  @Test
  func theListSaysWhoRunsAProject() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-owner-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let list = DelegatedProjects(directory: directory)
    #expect(list.isRunByHost(Self.path) == false)
    try list.add(macName: Self.path)
    #expect(list.isRunByHost(Self.path) == true)
    #expect(list.isRunByHost(Self.other) == false)
    #expect(list.isRunByHost("/tmp/app") == false)
    try Data("{".utf8).write(to: list.fileURL)
    #expect(list.isRunByHost(Self.path) == nil)
  }

  /// Its attach ending would otherwise read as the loop finishing.
  @Test
  func aClosedTerminalReportsNothingAnyMore() {
    let store = TerminalSurfaceStore()
    let id = UUID()
    let old = add(id, to: store, host: false)
    var reports = 0
    func listen() {
      old.onProcessExited = { _ in reports += 1 }
      old.onExitAcknowledged = { reports += 1 }
    }
    listen()
    old.handleSurfaceClosed(processAlive: true)
    #expect(reports == 1)
    _ = store.retireForNewOwner { _ in true }
    // A view that has not been taken down yet still hands its callbacks over.
    listen()
    old.handleSurfaceClosed(processAlive: false)
    #expect(reports == 1)
    #expect(!old.processHasExited)
  }

  // MARK: - When

  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  private func app(
    _ node: LoopNode, closing ids: Set<UUID>, asked: Calls, sent: Calls, ended: Calls
  ) -> StoreOf<AppFeature> {
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: Self.path, name: "app"), nodes: [node])))
    state.selectedProjectPath = Self.path
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.path,
      projectName: "app")
    return Store(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { _ in sent.add() }
      $0.orchestratorClient.connect = { AsyncStream { $0.finish() } }
      $0.gitClient.listWorktrees = { _ in [] }
      $0.gitClient.inspectWorktrees = { _ in [] }
      $0.terminalSurfaceClient.killSessions = { _, _ in ended.add() }
      $0.terminalSurfaceClient.retireForNewOwner = {
        asked.add()
        return ids
      }
    }
  }

  private func progress(_ outcome: HandoverProgress.Outcome?) -> DaemonEvent {
    .handover(
      .changed(
        HandoverProgress(
          projectPath: Self.path, direction: .toHost, phase: .start, explanation: "",
          mayCancel: false, outcome: outcome)))
  }

  @Test
  func theOpenLoopIsBuiltAgainOnlyWhenItsOwnTerminalWasClosed() async {
    let node = LoopNode(title: "Look", loopType: .turnBased)
    for (ids, generation) in [([node.id], 1), ([UUID()], 0), ([], 0)] as [(Set<UUID>, Int)] {
      let (asked, sent, ended) = (Calls(), Calls(), Calls())
      let store = app(node, closing: ids, asked: asked, sent: sent, ended: ended)
      store.send(.daemonEvent(.hostsChanged([])))
      #expect(asked.value == 1)
      #expect(store.withState { $0.openLoop?.terminalGeneration } == generation)
      #expect(store.withState { $0.openLoop?.node.state } == .idle)
      try? await Task.sleep(for: .milliseconds(60))
      #expect(sent.value == 0)
      #expect(ended.value == 0)
    }
  }

  @Test
  func aHandoverCountsOnceItIsDecided() {
    let node = LoopNode(title: "Look", loopType: .turnBased)
    let asked = Calls()
    let store = app(node, closing: [node.id], asked: asked, sent: Calls(), ended: Calls())
    store.send(.daemonEvent(progress(nil)))
    store.send(.daemonEvent(.handover(.underWay([]))))
    #expect(asked.value == 0)
    store.send(.daemonEvent(progress(.finished)))
    #expect(asked.value == 1)
    #expect(store.withState { $0.openLoop?.terminalGeneration } == 1)
  }

  // MARK: - On screen

  /// The new terminal is put in the store before the view asks, so nothing is dialled.
  @Test
  func theLoopOnScreenShowsTheNewTerminalAndKeepsTheKeyboard() async throws {
    let node = LoopNode(title: "Look", loopType: .turnBased)
    let shared = TerminalSurfaceStore.shared
    let old = add(node.id, to: shared, host: false)
    defer { shared.retire([node.id]) }
    let store = Store(
      initialState: LoopWorkspaceFeature.State(
        node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.path,
        projectName: "app")
    ) {
      Reduce<LoopWorkspaceFeature.State, LoopWorkspaceFeature.Action> { state, action in
        if case .workspaceLeft = action { state.terminalGeneration += 1 }
        return .none
      }
    }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: LoopWorkspaceView(store: store))
    defer { window.close() }
    func settle(_ done: () -> Bool) async {
      for _ in 0..<100 where !done() {
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(20))
      }
    }
    await settle { window.firstResponder === old }
    #expect(old.window === window)
    #expect(window.firstResponder === old)

    #expect(shared.retireForNewOwner { $0 == Self.path ? true : nil } == [node.id])
    let new = add(node.id, to: shared, host: true)
    store.send(.workspaceLeft)
    await settle { window.firstResponder === new }
    #expect(new !== old)
    #expect(old.window == nil)
    #expect(new.window === window)
    #expect(window.firstResponder === new)
  }
}
