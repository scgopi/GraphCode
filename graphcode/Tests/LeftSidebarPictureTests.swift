import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the sidebar on the left in the sizes of the design's pictures 12 to 23.
@MainActor
@Suite(.serialized)
struct LeftSidebarPictureTests {
  typealias Bench = LeftSidebarBench

  enum Picture: String, CaseIterable {
    case chats12 = "12-chats"
    case graphs13 = "13-graphs"
    case noFolder19 = "19-no-folder"
    case noChats21 = "21-no-chats"
    case folded22 = "22-folded-away-update"
    case narrow23 = "23-narrow-220"
    case narrowChats = "x-narrow-chats-220"
    case groupsFolded = "x-groups-folded"
  }

  private func state(_ picture: Picture) -> AppFeature.State {
    var state = Bench.state()
    let home = URL(fileURLWithPath: NSHomeDirectory())
    state.workspaces.known = ["", "work"].map {
      Workspace(slug: $0, url: home.appending(path: ".graphcode\($0)"))
    }
    switch picture {
    case .chats12, .narrowChats:
      state.sidebar.tab = .chats
      let chat = state.quickChats[2]
      state.openLoop = LoopWorkspaceFeature.State(
        node: LoopNode(id: chat.id, title: chat.title), layout: .defaultLayout(forNode: chat.id),
        projectPath: "/tmp", projectName: "Quick Chats")
    case .graphs13, .narrow23, .groupsFolded: open("SearchContents", &state)
    case .noFolder19: state.projects = [state.projects[0]]
    case .noChats21:
      state.sidebar.tab = .chats
      state.quickChats = []
    case .folded22:
      state.sidebar.folds.openLoops = []
      let failed = state.projects[1].graph.nodes.first { $0.title == "StatusAgnosticSend" }
      if let id = failed?.id { state.projects[1].graph.nodes[id: id]?.state = .failed }
      let path = "ssh://dev@build-box/srv/website"
      var away = Bench.folder("website", [(Bench.loop("Deploy", hours: 9), nil)], path: path)
      away.host = HostStatus(
        host: "ssh://dev@build-box",
        state: .away(since: Bench.now.addingTimeInterval(-3600), reason: "cannot be reached"),
        projects: [.init(path: path, asOf: Bench.now)])
      state.projects.append(away)
      let page = URL(fileURLWithPath: "/tmp")
      state.offeredUpdate = AvailableUpdate(
        version: "0.1.96", currentVersion: "0.1.95", downloadURL: page, releaseNotesURL: page)
      open("NodChatImprovements (2)", &state)
    }
    if picture == .groupsFolded { state.sidebar.folds.groups = [.projects] }
    return state
  }

  private func open(_ title: String, _ state: inout AppFeature.State) {
    guard let node = state.projects[1].graph.nodes.first(where: { $0.title == title }) else {
      return
    }
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id),
      projectPath: state.projects[1].id, projectName: "graphcode")
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    let width: CGFloat =
      switch picture {
      case .narrow23, .narrowChats: LeftSidebarStyle.least
      default: 280
      }
    let size = CGSize(width: width, height: 900)
    let store = Store(initialState: state(picture)) {
      EmptyReducer<AppFeature.State, AppFeature.Action>()
    }
    let window = SidebarBench.window(
      AppSidebarView(store: store, offersCodespaces: false)
        .padding(.top, 52)
        .background(LeftSidebarStyle.Colors.ground)
        .frame(width: size.width, height: size.height), size)
    defer { window.close() }
    let host = try #require(window.contentView)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    #expect(window.frame.size == size)
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory.appending(path: "left-sidebar")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(picture.rawValue).png"))
  }
}

/// 300 loops and 500 chats.
@MainActor
@Suite(.serialized)
struct LeftSidebarSpeedTests {
  typealias Bench = LeftSidebarBench

  private static func full() -> AppFeature.State {
    var state = AppFeature.State()
    for folder in 0..<6 {
      state.projects.append(
        Bench.folder(
          "folder\(folder)",
          (0..<50).map {
            (Bench.loop("Loop \($0)", hours: Double($0)), $0 % 5 == 0 ? nil : "Loop \($0 / 5 * 5)")
          }))
    }
    state.quickChats = IdentifiedArray(
      uniqueElements: (0..<500).map {
        QuickChat(title: "Chat \($0)", createdAt: Bench.now.addingTimeInterval(-Double($0)))
      })
    state.sidebar.folds.openLoops = Set(state.projects.flatMap { $0.graph.nodes.map(\.id) })
    return state
  }

  @Test func oneLoopsStateChangesOneRow() throws {
    var state = Self.full()
    let before = Bench.list(state)
    let id = state.projects[2].graph.nodes[7].id
    state.projects[2].graph.nodes[id: id]?.state = .failed
    let after = Bench.list(state)
    let rows = { (list: CodeList) in list.projects.flatMap(\.loops) }
    let changed = zip(rows(before), rows(after)).filter { $0 != $1 }
    #expect(rows(after).count == 300)
    #expect(changed.map(\.1.id) == [id])
  }

  @Test func aTabAndAStateAreShownAtOnce() async throws {
    let size = CGSize(width: 280, height: 900)
    let store = Store(initialState: Self.full()) {
      Reduce<AppFeature.State, AppFeature.Action> { state, action in
        switch action {
        case .sidebar(.tabTapped(let tab)): state.sidebar.tab = tab
        case .daemonEvent(.graphChanged(let graph)):
          state.projects[id: graph.project.path]?.graph = graph
        default: break
        }
        return .none
      }
    }
    let window = SidebarBench.window(
      AppSidebarView(store: store, offersCodespaces: false)
        .frame(width: size.width, height: size.height), size)
    defer { window.close() }
    let host = try #require(window.contentView)
    func draw() {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
    }
    draw()
    try await Task.sleep(for: .milliseconds(300))

    let clock = ContinuousClock()
    var tabs: [Duration] = []
    var states: [Duration] = []
    var graph = store.projects[0].graph
    for round in 0..<12 {
      tabs.append(
        clock.measure {
          store.send(.sidebar(.tabTapped(round.isMultiple(of: 2) ? .chats : .code)))
          draw()
        })
      await Task.yield()
      let id = graph.nodes[round].id
      graph.nodes[id: id]?.state = .failed
      states.append(
        clock.measure {
          store.send(.daemonEvent(.graphChanged(graph)))
          draw()
        })
      await Task.yield()
    }
    // The middle one: this Mac runs other builds beside the tests.
    let (tab, state) = (tabs.sorted()[6], states.sorted()[6])
    print("left sidebar, 300 loops and 500 chats: tab \(tab), state \(state)")
    // GitHub's Mac is several times slower.
    let limit = Duration.milliseconds(NSUserName() == "runner" ? 100 : 50)
    #expect(tab < limit)
    #expect(state < limit)
  }
}
