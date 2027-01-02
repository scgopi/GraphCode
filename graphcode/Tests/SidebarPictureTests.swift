import AppKit
import ComposableArchitecture
import GraphcodeKit
import IdentifiedCollections
import MailroomKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the sidebar in the sizes and with the words of the design's pictures 12 to 19.
@MainActor
@Suite(.serialized)
struct SidebarPictureTests {
  enum Picture: String, CaseIterable {
    case children12 = "12-with-child-loops"
    case mail13 = "13-only-mail"
    case open14 = "14-a-message-open"
    case note15 = "15-writing-a-note"
    case goal16 = "16-a-goal-loop"
    case narrow17 = "17-narrow-280"
    case search18 = "18-search"
    case nothing19 = "19-nothing-found"
    case noMail = "x-no-mail-yet"
    case least = "x-least-width-212"
    case short = "x-short-window"
    case longNote = "x-a-long-note"
  }

  private func state(_ picture: Picture) -> LoopWorkspaceFeature.State {
    var state = SidebarBench.state(
      SidebarBench.graph(
        loops: picture != .mail13, mail: picture != .noMail, goal: picture == .goal16))
    switch picture {
    case .open14:
      state.sidebar.openMessage = 10
      state.sidebar.opened = [10]
    case .note15:
      state.sidebar.note = SidebarNote(
        text: "Nobody publishes before the title row was looked at on a real Mac.")
      state.sidebar.note.topic = "release"
      state.sidebar.note.isOpen = true
    case .longNote:
      state.sidebar.note = SidebarNote(text: String(repeating: "A long note. ", count: 74))
      state.sidebar.note.isOpen = true
    case .search18:
      state.sidebar.search.text = "release"
      state.sidebar.search.choice = state.graph.nodes.first { $0.title == "Release" }
        .map { .loop($0.id) }
    case .nothing19: state.sidebar.search.text = "sidebard"
    default: break
    }
    return state
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    let width: CGFloat =
      switch picture {
      case .narrow17: 280
      case .least: 212
      default: 420
      }
    let height: CGFloat = picture == .nothing19 ? 340 : picture == .short ? 420 : 940
    let size = CGSize(width: width, height: height)
    let window = SidebarBench.window(
      SidebarBenchView(store: SidebarBench.store(state(picture)), width: width), size)
    defer { window.close() }
    try await write(window, picture.rawValue)
  }

  @Test
  func drawQuickSearch() async throws {
    var supacode = LoopGraph(
      project: ProjectRef(path: "/tmp/supacode", name: "supacode"),
      nodes: [LoopNode(title: "Release notes", state: .succeeded)])
    supacode.mailroom = []
    var looping = LoopGraph(
      project: ProjectRef(path: "/tmp/looping", name: "looping"),
      nodes: [
        LoopNode(title: "looper", state: .running), LoopNode(title: "Nesting", state: .running),
      ])
    looping.mailroom = [
      MailroomPost(
        id: 1, at: SidebarBench.now.addingTimeInterval(-86_400 * 2),
        authorID: looping.nodes[0].id, author: "looper", topic: "direct",
        body: "@Nesting: wait for the next release before you start.", kind: .letter,
        wasWritten: true)
    ]
    var state = AppFeature.State()
    for graph in [SidebarBench.graph(), supacode, looping] {
      state.projects.append(ProjectFeature.State(graph: graph))
    }
    state.jumpQuery = "release"
    let store = Store(initialState: state) { AppFeature() }
    let size = CGSize(width: 640, height: 386)
    let window = SidebarBench.window(
      JumpPaletteView(store: store, now: SidebarBench.now)
        .frame(width: size.width, height: size.height, alignment: .top), size)
    defer { window.close() }
    try await write(window, "21-quick-search")
  }

  private func write(_ window: NSWindow, _ name: String) async throws {
    let size = window.frame.size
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
    let folder = NodSetupRenderTests.directory.appending(path: "sidebar")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
  }
}
