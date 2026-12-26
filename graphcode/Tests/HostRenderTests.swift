import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws how a machine that is away looks, in both appearances, for review. PNGs land in
/// the repo's `.build/host-renders`.
@MainActor
@Suite
struct HostRenderTests {
  private static let path = "ssh://dev@build-box/srv/app"
  private static let outputDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/host-renders", isDirectory: true)

  private static func status(
    _ state: HostStatus.State, waiting: Int = 0, refusal: String? = nil, also: [String] = []
  ) -> HostStatus {
    let asOf = Date().addingTimeInterval(-900)
    return HostStatus(
      host: "ssh://dev@build-box", state: state, waitingMessages: waiting,
      projects: [.init(path: path, asOf: asOf, refusal: refusal)]
        + also.map { .init(path: $0, asOf: asOf) })
  }

  private static var away: HostStatus.State {
    .away(since: Date().addingTimeInterval(-840), reason: "cannot be reached")
  }

  private func project(_ host: HostStatus?) -> ProjectFeature.State {
    let lead = LoopNode(title: "Release", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
    let worker = LoopNode(title: "Tests", loopType: .goalBased, goal: GoalSpec(summary: "green"))
    let graph = LoopGraph(
      project: ProjectRef(path: Self.path, name: "app @ build-box"), nodes: [lead, worker],
      edges: [LoopEdge(from: lead.id, to: worker.id, kind: .handoff)])
    var state = ProjectFeature.State(graph: graph)
    state.host = host
    return state
  }

  private func store(_ host: HostStatus?) -> StoreOf<ProjectFeature> {
    Store(initialState: project(host)) { EmptyReducer() }
  }

  @discardableResult
  private func render(_ name: String, _ size: CGSize, _ view: some View) throws -> [Data] {
    try ["dark", "light"].map { mode in
      let host = NSHostingView(
        rootView: view.frame(width: size.width, height: size.height)
          .background(Color(nsColor: .windowBackgroundColor))
          .environment(\.colorScheme, mode == "dark" ? .dark : .light))
      host.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
      host.frame = CGRect(origin: .zero, size: size)
      host.layoutSubtreeIfNeeded()
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      var colours = Set<String>()
      for x in stride(from: 0, to: rep.pixelsWide, by: 7) {
        for y in stride(from: 0, to: rep.pixelsHigh, by: 7) {
          if let colour = rep.colorAt(x: x, y: y) { colours.insert(colour.description) }
        }
      }
      #expect(colours.count > 3, "\(name) rendered blank")
      let png = try #require(rep.representation(using: .png, properties: [:]))
      try FileManager.default.createDirectory(
        at: Self.outputDirectory, withIntermediateDirectories: true)
      try png.write(to: Self.outputDirectory.appendingPathComponent("\(name)-\(mode).png"))
      return png
    }
  }

  @Test func theNoticeInEveryState() throws {
    let states = [
      Self.status(Self.away, waiting: 2), Self.status(.connecting),
      Self.status(.refused(reason: "its GraphCode is too old")),
      Self.status(.connected, refusal: "the folder is gone"),
    ]
    try render(
      "notice", CGSize(width: 760, height: 260),
      VStack(spacing: 8) {
        ForEach(states.indices, id: \.self) { HostNotice(status: states[$0], path: Self.path) }
      })
  }

  @Test func theCanvasWhileTheHostIsAway() throws {
    try render(
      "canvas-away", CGSize(width: 900, height: 520),
      ProjectCanvasView(store: store(Self.status(Self.away, waiting: 2))))
  }

  @Test func aCanvasLooksTheSameWithAHostThatAnswersAsWithNone() throws {
    let size = CGSize(width: 900, height: 520)
    let shared = project(nil)
    var live = shared
    live.host = Self.status(.connected)
    let none = try render(
      "canvas-none", size, ProjectCanvasView(store: Store(initialState: shared) { EmptyReducer() }))
    let answering = try render(
      "canvas-connected", size,
      ProjectCanvasView(store: Store(initialState: live) { EmptyReducer() }))
    #expect(none == answering)
  }

  @Test func theWorkspaceWhileTheHostIsAwayDialsNothing() throws {
    let project = project(Self.status(Self.away))
    let node = project.graph.nodes[0]
    let store = Store(
      initialState: LoopWorkspaceFeature.State(
        node: node, layout: .defaultLayout(forNode: node.id), projectPath: Self.path,
        projectName: "app @ build-box")
    ) { EmptyReducer<LoopWorkspaceFeature.State, LoopWorkspaceFeature.Action>() }
    try render(
      "terminal-away", CGSize(width: 900, height: 460),
      LoopWorkspaceView(store: store, host: project.host))
    #expect(!TerminalSurfaceStore.shared.isRetained(node.id))
  }

  @Test func theNoticeOverATerminalThatIsStillOpen() throws {
    try render(
      "notice-open-terminal", CGSize(width: 760, height: 80),
      HostNotice(status: Self.status(Self.away), path: Self.path, hasOpenTerminal: true))
  }

  @Test func theSidebar() throws {
    let other = "ssh://dev@build-box/srv/website"
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: LoopGraphScope.globalPath, name: "Graph"))))
    let host = Self.status(Self.away, waiting: 2, also: [other])
    state.projects.append(project(host))
    state.hosts = [host]
    // Its rows without the `List`, which draws nothing offscreen.
    let sidebar = AppSidebarView(
      store: Store(initialState: state) { EmptyReducer() }, offersCodespaces: false)
    try render(
      "sidebar-rows", CGSize(width: 260, height: 170),
      VStack(alignment: .leading, spacing: 10) {
        sidebar.projectHeaderRow(for: project(nil))
        sidebar.projectHeaderRow(for: project(Self.status(.connected)))
        sidebar.projectHeaderRow(for: project(host))
        sidebar.withoutRowGroup
      }
      .padding(12))
  }

  @Test func theFormSaysWhyItCannotCreate() throws {
    var state = project(Self.status(Self.away))
    state.showingNewNodeForm = true
    state.draftGoal = "All tests pass on Linux"
    try render(
      "form-away", CGSize(width: 620, height: 720),
      NodeDraftForm(store: Store(initialState: state) { EmptyReducer() }))
  }
}
