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
      rootView: AppView(store: store).environment(\.colorScheme, .dark))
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

  private func splitView(in view: NSView?) -> NSSplitView? {
    guard let view else { return nil }
    if let split = view as? NSSplitView { return split }
    return view.subviews.lazy.compactMap { splitView(in: $0) }.first
  }

  /// The tabs and the button of the sidebar, beside the window's own three.
  private func sidebarItems(in window: NSWindow) throws -> (tabs: NSView, toggle: NSView) {
    let left = (window.toolbar?.visibleItems ?? []).compactMap(\.view).filter {
      let frame = $0.convert($0.bounds, to: nil)
      return frame.width > 20 && frame.midX < 320
    }
    .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    try #require(left.count == 2, "none of them is in the » menu")
    let (tabs, toggle) = (left[0], left[1])
    let (one, other) = (tabs.convert(tabs.bounds, to: nil), toggle.convert(toggle.bounds, to: nil))
    print("title row, width \(window.frame.width): tabs \(one), sidebar button \(other)")
    #expect(one.minX >= 76, "clear of the window's three")
    #expect(one.maxX <= other.minX + 1)
    return (tabs, toggle)
  }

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
    try click(try sidebarItems(in: window).toggle)
    try await settle(window)
    #expect(pane.isCollapsed)
    try write(window, "20-window-\(tab)-hidden")
    try click(try sidebarItems(in: window).toggle)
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
      try click(try sidebarItems(in: window).toggle)
    } else {
      split.setPosition(LeftSidebarStyle.least, ofDividerAt: 0)
    }
    try await settle(window)
    let tabs = try sidebarItems(in: window).tabs
    #expect(abs(tabs.frame.width - SidebarTabsPill.size.width) <= 8)
    try click(tabs, at: 0.25)
    try await settle(window)
    #expect(store.sidebar.tab == .chats)
    try write(window, "21-tabs-\(Int(width))-\(hidesSidebar ? "hidden" : "shown")")
    try click(try sidebarItems(in: window).tabs, at: 0.75)
    try await settle(window)
    #expect(store.sidebar.tab == .code)
    #expect(store.detailSelection == .project("/tmp/left/looping"))
    #expect(pane.isCollapsed == hidesSidebar, "a tab opens no sidebar")
  }
}
