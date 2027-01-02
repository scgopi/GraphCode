import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// The app's whole window, as `GraphcodeApp` opens it.
@MainActor
@Suite(.serialized)
struct LeftSidebarWindowTests {
  typealias Bench = LeftSidebarBench

  private func store(_ state: AppFeature.State) -> StoreOf<AppFeature> {
    Store(initialState: state) {
      Reduce<AppFeature.State, AppFeature.Action> { state, action in
        if case .sidebar(.tabTapped(let tab)) = action {
          state.sidebar.tab = tab
          state.detailSelection = tab == .chats ? .quickChats : .project("/tmp/left/looping")
        }
        return .none
      }
    }
  }

  private func open(_ state: AppFeature.State, _ size: CGSize) async throws -> NSWindow {
    return try await open(store(state), size)
  }

  private func open(_ store: StoreOf<AppFeature>, _ size: CGSize) async throws -> NSWindow {
    let controller = NSHostingController(
      rootView: AppView(store: store).environment(\.colorScheme, .dark)
        // Behind a locked screen nothing moves, and the sidebar would stay where it is.
        .transaction { $0.animation = nil })
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.appearance = NSAppearance(named: .darkAqua)
    window.alphaValue = 0
    window.setFrame(NSRect(origin: .zero, size: size), display: false)
    window.orderBack(nil)
    try await settle(window)
    return window
  }

  private func settle(_ window: NSWindow) async throws {
    for _ in 0..<12 {
      window.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  /// A pane that is still on its way out says that it is collapsed too.
  private func isGone(_ pane: NSSplitViewItem) -> Bool {
    pane.isCollapsed && pane.viewController.view.isHiddenOrHasHiddenAncestor
  }

  private func splitView(in view: NSView?) -> NSSplitView? {
    guard let view else { return nil }
    if let split = view as? NSSplitView { return split }
    return view.subviews.lazy.compactMap { splitView(in: $0) }.first
  }

  /// The tabs and the button of the sidebar, beside the window's own three. They are one item.
  private func sidebarItem(in window: NSWindow) throws -> NSView {
    let toolbar = try #require(window.toolbar)
    let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
    #expect(
      toolbar.items.allSatisfy { $0.view == nil || visible.contains($0.itemIdentifier) },
      "something is in the » menu")
    let left = (toolbar.visibleItems ?? []).compactMap(\.view).filter {
      let frame = $0.convert($0.bounds, to: nil)
      return frame.width > 20 && frame.midX < 260
    }
    try #require(left.count == 1)
    let frame = left[0].convert(left[0].bounds, to: nil)
    print("title row, width \(window.frame.width): sidebar item \(frame)")
    #expect(frame.minX >= 76, "clear of the window's three")
    return left[0]
  }

  /// Where in the item each of the three is.
  private static let (chats, graphs, toggle): (CGFloat, CGFloat, CGFloat) = (0.17, 0.48, 0.86)

  private func click(_ view: NSView, at part: CGFloat = 0.5) throws {
    let window = try #require(view.window)
    let place = CGPoint(x: view.bounds.minX + view.bounds.width * part, y: view.bounds.midY)
    let point = view.convert(place, to: nil)
    func event(_ kind: NSEvent.EventType) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: kind, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }
    // A button follows the mouse in a loop of its own until this arrives.
    NSApp.postEvent(try event(.leftMouseUp), atStart: false)
    window.sendEvent(try event(.leftMouseDown))
  }

  private func write(_ window: NSWindow, _ name: String) throws {
    let all = try #require(window.contentView?.superview)
    let picture = try #require(all.bitmapImageRepForCachingDisplay(in: all.bounds))
    all.cacheDisplay(in: all.bounds, to: picture)
    let folder = NodSetupRenderTests.directory.appending(path: "left-sidebar")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(picture.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
  }

  @Test(arguments: SidebarTab.allCases)
  func theSidebarCanBeHiddenAndComesBack(_ tab: SidebarTab) async throws {
    var state = Bench.state()
    state.sidebar.tab = tab
    state.detailSelection = tab == .chats ? .quickChats : .project("/tmp/left/looping")
    let window = try await open(state, CGSize(width: 1200, height: 800))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let controller = try #require(split.delegate as? NSSplitViewController)
    let pane = try #require(controller.splitViewItems.first)
    #expect(!pane.isCollapsed)
    #expect((LeftSidebarStyle.least...320).contains(pane.viewController.view.frame.width))

    try write(window, "20-window-\(tab)-shown")
    try click(try sidebarItem(in: window), at: Self.toggle)
    try await settle(window)
    #expect(isGone(pane))
    try write(window, "20-window-\(tab)-hidden")
    try click(try sidebarItem(in: window), at: Self.toggle)
    try await settle(window)
    #expect(!pane.isCollapsed)
  }

  /// The narrowest window and the narrowest sidebar too.
  @Test(arguments: [CGFloat(640), 760, 1200], [false, true])
  func theIconsChangeTheTab(_ width: CGFloat, _ hidesSidebar: Bool) async throws {
    var state = Bench.state()
    state.sidebar.tab = .code
    state.detailSelection = .project("/tmp/left/looping")
    let store = store(state)
    let window = try await open(store, CGSize(width: width, height: 800))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let controller = try #require(split.delegate as? NSSplitViewController)
    let pane = try #require(controller.splitViewItems.first)
    if hidesSidebar {
      try click(try sidebarItem(in: window), at: Self.toggle)
    } else {
      split.setPosition(LeftSidebarStyle.least, ofDividerAt: 0)
    }
    try await settle(window)
    let item = try sidebarItem(in: window)
    #expect(abs(item.frame.width - 126) <= 2)
    try click(item, at: Self.chats)
    try await settle(window)
    #expect(store.sidebar.tab == .chats)
    try write(window, "21-tabs-\(Int(width))-\(hidesSidebar ? "hidden" : "shown")")
    try click(try sidebarItem(in: window), at: Self.graphs)
    try await settle(window)
    #expect(store.sidebar.tab == .code)
    #expect(store.detailSelection == .project("/tmp/left/looping"))
    #expect(isGone(pane) == hidesSidebar, "a tab opens no sidebar")
  }

  enum TitleRow: String, CaseIterable {
    case open15 = "15-open-1200"
    case hidden16 = "16-hidden-1200"
    case small17 = "17-hidden-760"
    case smallest = "x-hidden-640"
    case narrowSidebar = "x-open-760"
  }

  /// The title row over a loop, as in the design's pictures 15 to 17.
  @Test(arguments: TitleRow.allCases)
  func drawTheTitleRow(_ row: TitleRow) async throws {
    var state = Bench.state()
    let path = "ssh://dev@build-box/srv/graphcode"
    // Of a machine that is away: it starts no terminal.
    var away = Bench.folder(
      "graphcode", [(Bench.loop("SearchContents", .running, hours: 1), nil)], path: path)
    away.host = HostStatus(
      host: "ssh://dev@build-box", state: .away(since: Bench.now, reason: "cannot be reached"),
      projects: [.init(path: path, asOf: Bench.now)])
    state.projects.append(away)
    let node = try #require(away.graph.nodes.first)
    var loop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: path,
      projectName: "graphcode")
    loop.graph.edges = [LoopEdge(from: node.id, to: UUID(), kind: .handoff)]
    loop.isRailVisible = false
    state.openLoop = loop
    let width: CGFloat =
      switch row {
      case .open15, .hidden16: 1200
      case .small17, .narrowSidebar: 760
      case .smallest: 640
      }
    let window = try await open(state, CGSize(width: width, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    switch row {
    case .open15: split.setPosition(280, ofDividerAt: 0)
    case .narrowSidebar: split.setPosition(LeftSidebarStyle.least, ofDividerAt: 0)
    case .hidden16, .small17, .smallest:
      try click(try sidebarItem(in: window), at: Self.toggle)
    }
    try await settle(window)
    _ = try sidebarItem(in: window)
    #expect(window.frame.width == width)
    let controller = try #require(split.delegate as? NSSplitViewController)
    let pane = try #require(controller.splitViewItems.first)
    #expect(isGone(pane) == row.rawValue.contains("hidden"))
    try write(window, row.rawValue)
  }
}
