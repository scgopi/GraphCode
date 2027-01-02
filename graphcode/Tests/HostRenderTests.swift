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

  @Test func aLoopThatAsksBeforeEverythingSaysSo() throws {
    let why = Self.strictReason
    var asking = project(Self.status(.connected))
    asking.graph.strictReasons = ["claudeCode": why]
    let size = CGSize(width: 900, height: 520)
    let plain = try render("canvas-connected", size, canvas(project(Self.status(.connected))))
    let strict = try render("canvas-strict", size, canvas(asking))
    #expect(plain != strict)

    let node = asking.graph.nodes[0]
    #expect(asking.strictReason(for: node) == why)
    var codex = node
    codex.backend = .codex
    #expect(asking.strictReason(for: codex) == nil)
    var done = node
    done.state = .succeeded
    #expect(asking.strictReason(for: done) == nil)
    #expect(LoopCardPresentation(node: node, asksFirst: true).meta[1] == "asks first")
    #expect(!LoopCardPresentation(node: node).meta.contains("asks first"))
    try render("strict-notice", CGSize(width: 760, height: 50), StrictNotice(reason: why))
  }

  private static let strictReason =
    "This loop asks before it acts: the permission setting for Claude Code hasn't reached this "
    + "machine from the Mac, or this graphcode doesn't know it."

  private func canvas(_ state: ProjectFeature.State) -> some View {
    ProjectCanvasView(store: Store(initialState: state) { EmptyReducer() })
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
    state.hosts = [host, HostStatus(host: "ssh://dev@old-box", state: .connected)]
    state.handover.isAvailable = true
    let store = Store(initialState: state) { EmptyReducer<AppFeature.State, AppFeature.Action>() }
    let folders = [project(nil), project(Self.status(.connected)), project(host)].flatMap {
      CodeList(projects: [$0], attention: [], folds: SidebarFolds(), now: Date()).otherComputers
    }
    #expect(folders.count == 3)
    try render(
      "sidebar-rows", CGSize(width: 260, height: 260),
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(folders.enumerated()), id: \.offset) {
          CodeFolderRow(
            folder: $1, look: SidebarRowLook(), store: store, deleteLoops: {}, deleteFolder: {})
        }
        SidebarWithoutRows(store: store)
      })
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

extension HostRenderTests {
  private func progress(
    _ phase: HandoverProgress.Phase, _ words: String, mayCancel: Bool = true,
    trouble: String? = nil
  ) -> HandoverProgress {
    HandoverProgress(
      projectPath: Self.path, direction: .toHost, phase: phase, explanation: words,
      mayCancel: mayCancel, trouble: trouble)
  }

  @Test func everyStageOfAHandover() throws {
    let offer = HandoverOffer(
      projectPath: Self.path,
      otherProjects: ["ssh://dev@build-box/srv/website", "ssh://dev@build-box/srv/docs"],
      warnings: [HandoverOffer.noStartAfterReboot, HandoverOffer.olderMacs])
    let copying = progress(.copy, "Copying 14 loops and comparing them.")
    let sheets: [(String, HandoverState.Sheet, CGFloat)] = [
      ("confirm", .init(path: Self.path, purpose: .handOver, stage: .confirm(offer)), 430),
      (
        "obstacle",
        .init(
          path: Self.path, purpose: .handOver,
          stage: .confirm(
            HandoverOffer(projectPath: Self.path, obstacle: "the host has 40 MB of space left."))),
        230
      ),
      ("asking", .init(path: Self.path, purpose: .handOver, stage: .asking), 150),
      ("running", .init(path: Self.path, purpose: .handOver, stage: .running(copying)), 370),
      (
        "too-late",
        .init(
          path: Self.path, purpose: .handOver,
          stage: .running(
            progress(
              .switchOwner, "Asking the host who runs the project.", mayCancel: false,
              trouble: "The host does not answer."))), 390
      ),
      (
        "undone",
        .init(
          path: Self.path, purpose: .handOver,
          stage: .over(.undone(reason: "The copy on the host differs from the one here."))), 190
      ),
      ("finished", .init(path: Self.path, purpose: .handOver, stage: .over(.finished)), 170),
      ("take-back", .init(path: Self.path, purpose: .takeBack, stage: .confirm(nil)), 190),
      ("remove", .init(path: Self.path, purpose: .remove, stage: .confirm(nil)), 200),
      (
        "remove-refused",
        .init(path: Self.path, purpose: .remove, stage: .failed("The host is not connected.")), 150
      ),
      ("remove-running", .init(path: Self.path, purpose: .remove, stage: .running(nil)), 190),
      (
        "update",
        .init(
          path: Self.path, purpose: .update, stage: .confirm(nil),
          versions: .init(host: "0.1.91", mac: "0.1.92")), 220
      ),
      ("update-running", .init(path: Self.path, purpose: .update, stage: .running(nil)), 190),
    ]
    for (name, sheet, height) in sheets {
      try render(
        "handover-\(name)", CGSize(width: 460, height: height), HandoverSheet(sheet: sheet) { _ in }
      )
    }
  }

  @Test func whatAPersonSeesAfterCallOff() throws {
    let words = "The project is being handed to its host. You can call this off."
    let sheets: [(String, HandoverState.CallOff?, HandoverState.Sheet)] = [
      ("offered", nil, running(progress(.prepare, words))),
      ("asked", .asked, running(progress(.prepare, words))),
      ("unanswered", .unanswered, running(progress(.prepare, words))),
      ("refused", .refused, running(progress(.prepare, words), "It is being undone already.")),
      ("forgotten", nil, running(progress(.prepare, words), HandoverState.mayBeForgotten)),
      (
        "won", .asked,
        running(
          progress(
            .start, "The host owns the project. The last steps are being finished.",
            mayCancel: false))
      ),
      (
        "finished", nil,
        .init(
          path: Self.path, purpose: .handOver, stage: .over(.finished),
          note: HandoverState.tooLate(.toHost))
      ),
      (
        "ended-unseen", nil,
        .init(path: Self.path, purpose: .handOver, stage: .failed(HandoverState.endedUnseen))
      ),
    ]
    for (name, callOff, sheet) in sheets {
      try render(
        "call-off-\(name)", CGSize(width: 460, height: 400),
        HandoverSheet(sheet: sheet, callOff: callOff) { _ in })
    }
    var finished = progress(.start, "")
    finished.outcome = .finished
    try render(
      "call-off-marks", CGSize(width: 200, height: 70),
      VStack(spacing: 10) {
        HandoverMark(progress: progress(.copy, ""), unseen: nil, callOff: .asked) {}
        HandoverMark(progress: nil, unseen: finished) {}
      })
  }

  private func running(_ progress: HandoverProgress, _ note: String? = nil) -> HandoverState.Sheet {
    .init(path: Self.path, purpose: .handOver, stage: .running(progress), note: note)
  }

  @Test func theMarkOnARow() throws {
    let done = HandoverProgress.Outcome.undone(reason: "r")
    var undone = progress(.copy, "")
    undone.outcome = done
    try render(
      "handover-marks", CGSize(width: 200, height: 120),
      VStack(spacing: 10) {
        HandoverMark(progress: progress(.copy, ""), unseen: nil) {}
        HandoverMark(progress: nil, unseen: undone) {}
        HandoverMark(progress: nil, unseen: nil, chore: .init(purpose: .update)) {}
        HandoverMark(
          progress: nil, unseen: nil, chore: .init(purpose: .remove, refusal: "busy")
        ) {}
      })
  }
}
