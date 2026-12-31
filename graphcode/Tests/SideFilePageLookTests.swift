import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// From a link in a chat to the page and back, in the real panel. PNGs are written only when
/// `/tmp/nod-chat-renders` exists, as in `NodChatRenderTests`.
@MainActor
@Suite(.serialized)
struct SideFilePageLookTests {
  private struct Bench {
    let store: StoreOf<LoopWorkspaceFeature>
    let host: NSView
    let window: NSWindow

    @MainActor
    func draw(_ name: String, _ page: SideBrowserPage? = nil) async throws {
      for _ in 0..<6 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
      }
      let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
      guard FileManager.default.fileExists(atPath: folder.path) else { return }
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      if let web = page?.webView {
        // A web view draws in a process of its own, which a picture of the window leaves out.
        let picture = try await web.takeSnapshot(configuration: nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        var place = web.convert(web.bounds, to: host)
        if host.isFlipped { place.origin.y = host.bounds.height - place.maxY }
        picture.draw(in: place)
        NSGraphicsContext.restoreGraphicsState()
      }
      try #require(rep.representation(using: .png, properties: [:]))
        .write(to: folder.appendingPathComponent("page-\(name).png"))
    }
  }

  private static let report = """
    <!doctype html><title>Report</title><link rel=stylesheet href=style.css>
    <h1 id=top>Spending this month</h1><p>Every paid route enforces the cap.</p>
    <table><tr><th>Route<th>Cents<tr><td>/chat<td>1,240<tr><td>/images<td>310</table>
    <p><a href="http://localhost:9/x">Open the live page</a></p>
    """

  private func bench(_ folder: URL, width: CGFloat, besideSideChat: Bool = false) throws -> Bench {
    let node = LoopNode(title: "Notes", loopType: .turnBased, backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: folder.path,
      projectName: "notes")
    func chat(_ id: UUID) -> NodChatFeature.State {
      var chat = NodChatFeature.State(
        nodeID: id, stateDirectory: folder, loopTitle: "Notes", loopType: .turnBased)
      chat.transcript = NodLog.monetization.transcript
      return chat
    }
    state.nodChat = chat(node.id)
    if besideSideChat {
      let side = SidePanelTab(kind: .chat, title: "Why cents?")
      state.layout.side.splitChat = side
      state.isSideFocused = true
      state.sideChats = [chat(side.id)]
    }
    let store = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.nodClient = .replaying(NodLog.monetization.records)
      $0.continuousClock = ContinuousClock()
      $0.uuid = UUIDGenerator { UUID() }
      $0.sideFileClient = SideFileClient { SideFileClient.content(of: $0) }
      $0.sideServersClient = SideServersClient { [] }
      $0.date.now = Date()
    }
    let host = NSHostingView(
      rootView: SidePanelView(store: store) { _ in
        Color.black
      } loop: {
        Color.clear
      }
      .frame(width: width, height: 520)
      .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    let window = NSWindow(
      contentRect: CGRect(x: -3000, y: -3000, width: width, height: 520),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // The closing animation holds a thread for as long as the display is off.
    window.animationBehavior = .none
    window.contentView = host
    window.orderFrontRegardless()
    return Bench(store: store, host: host, window: window)
  }

  private func site(_ name: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-look-\(UUID())/\(name)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(Self.report.utf8).write(to: folder.appendingPathComponent("report.html"))
    try Data(
      """
      body { font: 15px -apple-system; margin: 32px; color: #123; background: #f4f7fb }
      h1 { color: #0b5 } th, td { text-align: left; padding: 6px 24px 6px 0 }
      """.utf8
    ).write(to: folder.appendingPathComponent("style.css"))
    return folder
  }

  private func page(_ store: StoreOf<LoopWorkspaceFeature>) async throws -> SideBrowserPage {
    #expect(
      await eventually { store.sideFiles?.page?.content != nil }, "the file was not read")
    store.send(.sideFiles(.pageOpened))
    let id = try #require(store.sideFiles?.page?.livePage)
    #expect(await eventually { SideBrowserStore.shared.liveIDs.contains(id) }, "nothing shows it")
    let page = SideBrowserStore.shared.page(for: id, file: "", pictures: URL(fileURLWithPath: "/"))
    #expect(await eventually { page.title == "Report" && !page.isLoading })
    return page
  }

  @Test(arguments: [540, 380])
  func fromTheMainChat(width: Int) async throws {
    let folder = try site("notes")
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    let bench = try bench(folder, width: CGFloat(width))
    defer { bench.window.close() }
    let store = bench.store
    let file = folder.appendingPathComponent("report.html").path
    store.send(.side(.linkOpened(.file(path: file, lines: nil, section: nil))))
    #expect(await eventually { store.sideFiles?.page?.content != nil })
    #expect(store.sideFiles?.page?.livePage == nil, "a link shows the text only")
    try await bench.draw("source-\(width)")

    let page = try await page(store)
    #expect(page.address == "report.html")
    #expect(page.file?.readsFolder == true)
    try await bench.draw("open-\(width)", page)

    page.onWebLink?(try #require(URL(string: "http://localhost:9/x")))
    let opened = try #require(store.layout.side.selectedTab)
    #expect(opened.kind == .browser)
    #expect(opened.url == "http://localhost:9/x")
    #expect(store.sideFiles?.page?.livePage != nil, "the page is still there in its tab")
    let files = try #require(store.layout.side.tabs.first { $0.kind == .files })
    #expect(files.url == nil, "nothing about the page is kept on disk")

    store.send(.side(.tabSelected(files.id)))
    let live = try #require(store.sideFiles?.page?.livePage)
    store.send(.sideFiles(.pageClosed))
    #expect(store.sideFiles?.page?.path == file)
    #expect(store.sideFiles?.page?.livePage == nil)
    SideBrowserStore.shared.retire([live, opened.id])
  }

  @Test
  func fromASideChat() async throws {
    let folder = try site("notes")
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    let bench = try bench(folder, width: 540, besideSideChat: true)
    defer { bench.window.close() }
    let store = bench.store
    let file = folder.appendingPathComponent("report.html").path
    store.send(.side(.linkOpened(.file(path: file, lines: nil, section: nil))))
    #expect(Set(store.layout.side.tabs.map(\.kind)) == [.files, .chat])
    let page = try await page(store)
    try await bench.draw("side-chat", page)
    SideBrowserStore.shared.retire([try #require(store.sideFiles?.page?.livePage)])
  }

  @Test
  func fromAHiddenFolder() async throws {
    let folder = try site(".notes")
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    let bench = try bench(folder, width: 540)
    defer { bench.window.close() }
    let store = bench.store
    let file = folder.appendingPathComponent("report.html").path
    store.send(.side(.linkOpened(.file(path: file, lines: nil, section: nil))))
    let page = try await page(store)
    #expect(page.file?.readsFolder == false)
    try await bench.draw("alone", page)
    SideBrowserStore.shared.retire([try #require(store.sideFiles?.page?.livePage)])
  }
}
