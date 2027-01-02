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
    let window = WindowWithoutATitle(contentViewController: controller)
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
    let row = toolbar.items.map { item in
      let frame = item.view.map { $0.convert($0.bounds, to: nil) }
      let place = frame.map { "\(Int($0.minX)) to \(Int($0.maxX))" } ?? item.itemIdentifier.rawValue
      let isLost = item.view != nil && !visible.contains(item.itemIdentifier)
      return isLost
        ? "LOST \(place) \(item.itemIdentifier.rawValue) \(item.title) \(item.label)" : place
    }
    #expect(
      !row.contains { $0.hasPrefix("LOST") },
      "in the » menu: \(row), title \(window.title) \(window.titleVisibility.rawValue)")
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
    // In the active program macOS takes the first click on a window behind another for itself.
    if NSApp.isActive { window.makeKey() }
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

  @Test func aClickBetweenTheIconsAndTheButtonDoesNothing() async throws {
    var state = Bench.state()
    state.sidebar.tab = .code
    let store = store(state)
    let window = try await open(store, CGSize(width: 1000, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    let item = try sidebarItem(in: window)
    let middle = SidebarTabsPill.size.width + SidebarTabsPill.gap / 2
    try click(item, at: middle / item.bounds.width)
    try await settle(window)
    #expect(store.sidebar.tab == .code)
    #expect(!pane.isCollapsed)
  }

  @Test(.needsUnlockedScreen)
  func theIconsAndTheButtonAreSpokenApart() async throws {
    var state = Bench.state()
    state.sidebar.tab = .code
    let window = try await open(state, CGSize(width: 1000, height: 700))
    defer { window.close() }
    let spoken = try await SidebarBench.spoken(window)
    for words in ["Chats, something needs you", "Graphs", "Hide the sidebar"] {
      #expect(spoken.contains { $0.contains(words) }, "nothing says \(words)")
    }
  }

  /// An earlier version let the sidebar be 200 wide, and macOS keeps the width.
  @Test(arguments: [CGFloat(200), 212, 223, 300])
  func aWidthSavedByAnEarlierVersionHasRoomForTheIcons(_ saved: CGFloat) async throws {
    let window = try await open(Bench.state(), CGSize(width: 1000, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    // A name of its own, and read from a domain that is never written: the test host shares its
    // settings with the app.
    let name = "left-sidebar-test-\(UUID().uuidString)"
    let key = "NSSplitView Subview Frames \(name)"
    let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    var with = before
    with[key] = [
      "0.000000, 0.000000, \(saved), 700.000000, NO, NO",
      "\(saved + 1), 0.000000, \(999 - saved), 700.000000, NO, NO",
    ]
    UserDefaults.standard.setVolatileDomain(with, forName: UserDefaults.argumentDomain)
    defer {
      split.autosaveName = nil
      UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.argumentDomain)
      UserDefaults.standard.removeObject(forKey: key)
    }
    split.autosaveName = name
    try await settle(window)
    let width = pane.viewController.view.frame.width
    // macOS 26 counts the 8 points around the sidebar, or leaves them out.
    let more = width - max(saved, LeftSidebarStyle.least)
    #expect((-9...9).contains(more), "\(more): 300 shows that it is read")
    _ = try sidebarItem(in: window)
  }
}

// MARK: Beside an open loop

extension LeftSidebarWindowTests {
  private func openLoop(_ isChat: Bool) -> LoopWorkspaceFeature.State {
    let path = "/tmp/left/graphcode"
    var node = Bench.loop("SearchContents", .running, hours: 1)
    if isChat {
      node = LoopNode(
        title: "Monetization", loopType: .goalBased, checkDescription: "", backend: .nod)
    }
    var loop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: path,
      projectName: "graphcode")
    if isChat {
      var chat = NodChatFeature.State(
        nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"),
        loopTitle: "Monetization", loopType: .goalBased, goal: "Every paid route")
      chat.transcript = NodLog.monetization.transcript
      loop.nodChat = chat
    }
    return loop
  }

  @Test(arguments: ["name", "plus"], [false, true])
  func probeWhatOpensAPopover(_ which: String, _ isKeyBefore: Bool) async throws {
    for round in 1...3 {
      var state = Bench.state()
      state.openLoop = openLoop(which == "plus")
      let window = try await open(store(state), CGSize(width: 1000, height: 700))
      let other = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
        backing: .buffered, defer: false)
      other.isReleasedWhenClosed = false
      other.orderBack(nil)
      (isKeyBefore ? window : other).makeKey()
      try await settle(window)
      let views = (window.toolbar?.items ?? []).compactMap(\.view).map {
        (view: $0, frame: $0.convert($0.bounds, to: nil))
      }
      let wanted = try #require(
        views.first {
          which == "name" ? $0.frame.width > 300 : (910...930).contains($0.frame.minX)
        })
      func popovers() -> Int {
        NSApp.windows.filter { String(describing: type(of: $0)).contains("Popover") && $0.isVisible }
          .count
      }
      let before = popovers()
      try click(wanted.view, at: which == "name" ? 0.2 : 0.5)
      var seen: [Int] = []
      for _ in 0..<10 {
        try await Task.sleep(for: .milliseconds(80))
        seen.append(popovers() - before)
      }
      print("PROBE4 \(which) key before \(isKeyBefore) round \(round) \(wanted.frame): \(seen)")
      other.close()
      window.close()
      try await Task.sleep(for: .milliseconds(300))
    }
  }

  @Test(.needsUnlockedScreen)
  func voiceOverPressesTheIconsAndTheButton() async throws {
    var state = Bench.state()
    state.sidebar.tab = .code
    let store = store(state)
    let window = try await open(store, CGSize(width: 1000, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    try await SidebarBench.pressSpoken("Chats, something needs you", in: window)
    try await settle(window)
    #expect(store.sidebar.tab == .chats)
    try await SidebarBench.pressSpoken("Graphs, something needs you", in: window)
    try await settle(window)
    #expect(store.sidebar.tab == .code)
    try await SidebarBench.pressSpoken("Hide the sidebar", in: window)
    try await settle(window)
    #expect(isGone(pane))
  }

  enum Press: String, CaseIterable { case chats, graphs, toggle }

  /// macOS 26 builds the sidebar's item anew when the window becomes the key one, in the middle of
  /// this click. Proof only where the tests are the active program, as on GitHub's Mac.
  @Test(arguments: [false, true], Press.allCases)
  func theClickThatBringsTheWindowToTheFrontArrivesOnce(
    _ isChat: Bool, _ press: Press
  ) async throws {
    let loop = openLoop(isChat)
    let surfaces = isChat ? [] : loop.layout.tabs.flatMap(\.surfaces).map(\.id)
    for surface in surfaces {
      _ = TerminalSurfaceStore.shared.surface(for: surface) {
        GhosttyTerminalNSView(
          command: ["/bin/sh", "-c", "exec cat"], workingDirectory: nil, environment: [:])
      }
    }
    defer { TerminalSurfaceStore.shared.retire(surfaces) }
    var state = Bench.state()
    state.openLoop = loop
    state.sidebar.tab = press == .chats ? .code : .chats
    var chosen: [SidebarTab] = []
    let store: StoreOf<AppFeature> = Store(initialState: state) {
      Reduce<AppFeature.State, AppFeature.Action> { _, action in
        if case .sidebar(.tabTapped(let tab)) = action { chosen.append(tab) }
        return .none
      }
    }
    let window = try await open(store, CGSize(width: 1000, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    let other = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
      backing: .buffered, defer: false)
    other.isReleasedWhenClosed = false
    other.orderBack(nil)
    defer { other.close() }
    for round in 1...4 {
      other.makeKey()
      try await settle(window)
      let part = [Press.chats: Self.chats, .graphs: Self.graphs][press] ?? Self.toggle
      try click(try sidebarItem(in: window), at: part)
      try await settle(window)
      switch press {
      case .chats: #expect(chosen == Array(repeating: .chats, count: round))
      case .graphs: #expect(chosen == Array(repeating: .code, count: round))
      case .toggle:
        #expect(chosen.isEmpty)
        #expect(pane.isCollapsed == !round.isMultiple(of: 2), "click \(round)")
      }
    }
  }

  /// Beside what takes the keyboard for itself, slowly and with quick clicks.
  @Test(arguments: [false, true])
  func theSidebarHidesOnEveryClickBesideAnOpenLoop(_ isChat: Bool) async throws {
    let loop = openLoop(isChat)
    let surfaces = loop.layout.tabs.flatMap(\.surfaces).map(\.id)
    for surface in surfaces where !isChat {
      _ = TerminalSurfaceStore.shared.surface(for: surface) {
        GhosttyTerminalNSView(
          command: ["/bin/sh", "-c", "exec cat"], workingDirectory: nil, environment: [:])
      }
    }
    defer { TerminalSurfaceStore.shared.retire(surfaces) }
    var state = Bench.state()
    state.openLoop = loop
    let window = try await open(state, CGSize(width: 766, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    for round in 1...10 {
      try click(try sidebarItem(in: window), at: Self.toggle)
      try await settle(window)
      #expect(isGone(pane) == !round.isMultiple(of: 2), "click \(round)")
    }
    for _ in 1...5 {
      try click(try sidebarItem(in: window), at: Self.toggle)
      try await Task.sleep(for: .milliseconds(30))
    }
    try await settle(window)
    #expect(isGone(pane), "after five quick clicks")
  }

  /// At the sidebar's right edge, and beside the window's own three while it is hidden.
  @Test func theIconsFollowTheSidebarsEdge() async throws {
    guard #available(macOS 26.0, *) else { return }
    let window = try await open(Bench.state(), CGSize(width: 1000, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    for width in [CGFloat(320), 280, 240, LeftSidebarStyle.least] {
      split.setPosition(width, ofDividerAt: 0)
      try await settle(window)
      let item = try sidebarItem(in: window)
      let side = pane.viewController.view
      let edge = side.convert(side.bounds, to: nil).maxX
      let gap = edge - item.convert(item.bounds, to: nil).maxX
      #expect((0...12).contains(gap), "\(gap) to the edge at \(width)")
    }
    try click(try sidebarItem(in: window), at: Self.toggle)
    try await settle(window)
    let item = try sidebarItem(in: window)
    #expect(item.convert(item.bounds, to: nil).minX < 110)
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
    // GitHub's screen has no room for 1200.
    #expect(window.frame.width == min(width, window.screen?.frame.width ?? width))
    let controller = try #require(split.delegate as? NSSplitViewController)
    let pane = try #require(controller.splitViewItems.first)
    #expect(isGone(pane) == row.rawValue.contains("hidden"))
    try write(window, row.rawValue)
  }
}

/// The app's window style keeps the title hidden. In a window made here macOS 26 shows it again, and
/// then it takes its room from the title row.
private final class WindowWithoutATitle: ReleasingWindow {
  override var titleVisibility: NSWindow.TitleVisibility {
    get { super.titleVisibility }
    set { super.titleVisibility = .hidden }
  }
}

/// Nothing of the title row may be in the » menu, whatever is shown and however wide it all is.
extension LeftSidebarWindowTests {
  enum Shown: String, CaseIterable { case loop, chatLoop, canvas, quietCanvas, newChat, newLoop }

  @Test(arguments: Shown.allCases, [CGFloat(640), 700, 766, 860, 1000])
  func nothingIsInTheMenuOfTheTitleRow(_ shown: Shown, _ width: CGFloat) async throws {
    let window = try await open(try state(shown), CGSize(width: width, height: 700))
    defer { window.close() }
    let split = try #require(splitView(in: window.contentView))
    let pane = try #require((split.delegate as? NSSplitViewController)?.splitViewItems.first)
    for sidebar in [LeftSidebarStyle.least, 240, 320] {
      split.setPosition(sidebar, ofDividerAt: 0)
      try await settle(window)
      _ = try sidebarItem(in: window)
      try click(try sidebarItem(in: window), at: Self.toggle)
      try await settle(window)
      #expect(isGone(pane))
      _ = try sidebarItem(in: window)
      try click(try sidebarItem(in: window), at: Self.toggle)
      try await settle(window)
      #expect(!pane.isCollapsed)
    }
  }

  private func state(_ shown: Shown) throws -> AppFeature.State {
    var state = Bench.state()
    state.sidebar.tab = shown == .newChat ? .chats : .code
    let path = "ssh://dev@build-box/srv/graphcode"
    switch shown {
    case .canvas: state.detailSelection = .project("/tmp/left/looping")
    case .quietCanvas:
      state.projects = [Bench.folder("looping", [(Bench.loop("One", hours: 2), nil)])]
      state.quickChats = []
      state.detailSelection = .project("/tmp/left/looping")
    case .newChat: state.detailSelection = .quickChats
    case .newLoop:
      var form = try #require(state.projects[id: "/tmp/left/looping"])
      form.showingNewNodeForm = true
      state.projects[id: form.id] = form
    case .loop:
      var away = Bench.folder(
        "graphcode", [(Bench.loop("SearchContents", .running, hours: 1), nil)], path: path)
      away.host = HostStatus(
        host: "ssh://dev@build-box", state: .away(since: Bench.now, reason: "cannot be reached"),
        projects: [.init(path: path, asOf: Bench.now)])
      state.projects.append(away)
      let node = try #require(away.graph.nodes.first)
      state.openLoop = LoopWorkspaceFeature.State(
        node: node, layout: .defaultLayout(forNode: node.id), projectPath: path,
        projectName: "graphcode")
    case .chatLoop:
      let node = LoopNode(
        title: "Monetization", loopType: .goalBased, checkDescription: "", backend: .nod)
      var loop = LoopWorkspaceFeature.State(
        node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/left/graphcode",
        projectName: "graphcode")
      var chat = NodChatFeature.State(
        nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"),
        loopTitle: "Monetization", loopType: .goalBased, goal: "Every paid route")
      chat.transcript = NodLog.monetization.transcript
      loop.nodChat = chat
      state.openLoop = loop
    }
    return state
  }
}
