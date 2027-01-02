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

  private func open(_ state: AppFeature.State, _ size: CGSize) async throws -> NSWindow {
    let store = Store(initialState: state) {
      EmptyReducer<AppFeature.State, AppFeature.Action>()
    }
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

  /// The one button at the window's own three.
  private func toggle(in window: NSWindow) throws -> NSView {
    let left = (window.toolbar?.visibleItems ?? []).compactMap(\.view).filter {
      let frame = $0.convert($0.bounds, to: nil)
      return frame.width > 20 && frame.midX < 320
    }
    #expect(left.count == 1)
    return try #require(left.first)
  }

  private func click(_ view: NSView) throws {
    let window = try #require(view.window)
    let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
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
    #expect((200...320).contains(pane.viewController.view.frame.width))

    try write(window, "20-window-\(tab)-shown")
    try click(try toggle(in: window))
    try await settle(window)
    #expect(pane.isCollapsed)
    try write(window, "20-window-\(tab)-hidden")
    try click(try toggle(in: window))
    try await settle(window)
    #expect(!pane.isCollapsed)
  }
}
