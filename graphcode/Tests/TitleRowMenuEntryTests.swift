import AppKit
import SwiftUI
import Testing

@testable import graphcode

/// Nothing should ever get into the » menu. If it does, it has to work from there.
@MainActor
@Suite(.serialized)
struct TitleRowMenuEntryTests {
  @Observable
  final class Seen {
    var columns = NavigationSplitViewVisibility.all
    var chosen: [SidebarTab] = []
  }

  private struct Root: View {
    @Bindable var seen: Seen
    let sidebar: CGFloat

    var body: some View {
      NavigationSplitView(columnVisibility: $seen.columns) {
        Color.gray
          .modifier(
            SidebarTitleRow(
              columns: $seen.columns,
              choices: SidebarTab.allCases.map { tab in
                .init(title: tab.title) { seen.chosen.append(tab) }
              }
            ) {
              SidebarTabsPill(tab: .code, waiting: []) { _ in }
            }
          )
          .navigationSplitViewColumnWidth(sidebar)
      } detail: {
        Color.black
      }
    }
  }

  @Test(arguments: [CGFloat(200), 240])
  func theEntryHasANameAndWorks(_ sidebar: CGFloat) async throws {
    let seen = Seen()
    let window = NSWindow(
      contentViewController: NSHostingController(rootView: Root(seen: seen, sidebar: sidebar)))
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.fullSizeContentView)
    window.titleVisibility = .hidden
    window.alphaValue = 0
    window.setFrame(NSRect(x: 0, y: 0, width: 800, height: 500), display: false)
    window.orderBack(nil)
    defer { window.close() }
    for _ in 0..<16 {
      window.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(50))
    }
    let toolbar = try #require(window.toolbar)
    let item = try #require(toolbar.items.first { $0.menuFormRepresentation?.title == "Sidebar" })
    if #available(macOS 26.0, *) {
      let visible = (toolbar.visibleItems ?? []).contains { $0 === item }
      #expect(visible == (sidebar == 240), "at 200 there is no room")
    }
    let menu = try #require(item.menuFormRepresentation?.submenu)
    #expect(menu.items.map(\.title) == ["Chats", "Graphs", "Hide the sidebar"])
    menu.performActionForItem(at: 0)
    menu.performActionForItem(at: 1)
    #expect(seen.chosen == [.chats, .code])
    menu.performActionForItem(at: 2)
    #expect(seen.columns == .detailOnly)
  }
}
