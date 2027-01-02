import AppKit
import GraphcodeKit
import MailroomKit
import SwiftUI
import Testing

@testable import graphcode

/// The most mail a project keeps, and more of it arriving while the person reads.
@MainActor
@Suite(.serialized)
struct SidebarLongMailTests {
  private static let size = CGSize(width: 420, height: 940)
  /// Under the heading of the mail, whose count changes, and over the note.
  private static let listTop: CGFloat = 340

  private func posts(_ graph: LoopGraph, _ ids: ClosedRange<Int>) -> [MailroomPost] {
    let loops = graph.nodes.map { ($0.id, $0.title) }
    return ids.map { id in
      let (sender, name) = loops[id % loops.count]
      let to = loops[(id + 3) % loops.count].1
      return MailroomPost(
        id: id, at: SidebarBench.now.addingTimeInterval(Double(id - ids.upperBound) * 600),
        authorID: sender, author: name, topic: id % 3 == 0 ? "build" : "direct",
        body: (id % 3 == 0 ? "" : "@\(to): ") + "Message \(id). "
          + String(repeating: "Words of a message. ", count: id % 50),
        kind: id % 3 == 0 ? .notice : .letter, wasWritten: id % 3 != 1)
    }
  }

  private func settle(_ window: NSWindow) async throws {
    for _ in 0..<5 {
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(40))
    }
  }

  private func list(_ window: NSWindow) throws -> NSScrollView {
    func all(_ view: NSView) -> [NSScrollView] {
      (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(all)
    }
    let views = all(try #require(window.contentView))
    return try #require(views.max { $0.frame.height < $1.frame.height })
  }

  private func picture(_ window: NSWindow) throws -> Data {
    let view = try #require(window.contentView)
    let part = CGRect(x: 0, y: Self.listTop, width: Self.size.width, height: 500)
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: part))
    view.cacheDisplay(in: part, to: rep)
    return try #require(rep.tiffRepresentation)
  }

  private func bench() -> (LoopWorkspaceFeature.State, SidebarArrivals, LoopGraph) {
    let graph = SidebarBench.graph(mail: false)
    var full = graph
    full.mailroom = posts(graph, 1...600)
    return (SidebarBench.state(full, seen: 0), SidebarArrivals(full.mailroom), graph)
  }

  @Test
  func mailThatArrivesDoesNotMoveWhatIsRead() async throws {
    let (state, arrivals, graph) = bench()
    let store = SidebarBench.store(state)
    let window = SidebarBench.window(
      SidebarBenchView(store: store, width: 420, arrived: arrivals), Self.size)
    defer { window.close() }
    try await settle(window)
    let list = try list(window)
    let atTheTop = try picture(window)
    list.contentView.scroll(to: CGPoint(x: 0, y: 2000))
    list.reflectScrolledClipView(list.contentView)
    try await settle(window)
    let before = try picture(window)
    #expect(before != atTheTop)
    let place = list.contentView.bounds.minY
    for id in 601...605 {
      arrivals.posts += posts(graph, id...id)
      try await settle(window)
    }
    #expect(try picture(window) == before)
    #expect(list.contentView.bounds.minY > place + 100, "the new messages are over what is read")
    #expect(window.frame.size == Self.size)
  }

  @Test
  func aMessageFromQuickSearchComesIntoViewFromFarDown() async throws {
    let (state, arrivals, _) = bench()
    let store = SidebarBench.store(state)
    let window = SidebarBench.window(
      SidebarBenchView(store: store, width: 420, arrived: arrivals), Self.size)
    defer { window.close() }
    try await settle(window)
    let list = try list(window)
    #expect(list.contentView.bounds.minY <= 4)
    store.send(.sidebar(.messageShown(302)))
    try await settle(window)
    #expect(list.contentView.bounds.minY > 2000)
    #expect(store.sidebar.openMessage == 302)
  }

  @Test
  func newMailShowsAtOnceAtTheTop() async throws {
    let (state, arrivals, graph) = bench()
    let window = SidebarBench.window(
      SidebarBenchView(store: SidebarBench.store(state), width: 420, arrived: arrivals),
      Self.size)
    defer { window.close() }
    try await settle(window)
    let before = try picture(window)
    arrivals.posts += posts(graph, 602...602)
    try await settle(window)
    #expect(try picture(window) != before)
    #expect(try list(window).contentView.bounds.minY <= 4)
  }

  /// A debug build is several times slower than a release, so this only catches a slip into
  /// something that grows with the square of the mail. The times go beside the pictures.
  @Test
  func sixHundredEntriesStayQuick() async throws {
    let (state, arrivals, graph) = bench()
    let store = SidebarBench.store(state)
    let clock = ContinuousClock()
    var window = NSWindow()
    let opened = clock.measure {
      window = SidebarBench.window(
        SidebarBenchView(store: store, width: 420, arrived: arrivals), Self.size)
      window.contentView?.layoutSubtreeIfNeeded()
    }
    defer { window.close() }
    try await settle(window)
    func layout() { window.contentView?.layoutSubtreeIfNeeded() }
    let arrival = clock.measure {
      arrivals.posts += posts(graph, 601...601)
      layout()
    }
    var letters: [Duration] = []
    for end in 1...7 {
      letters.append(
        clock.measure {
          store.send(.sidebar(.search(.changed(String("message".prefix(end))))))
          layout()
        })
      try await Task.sleep(for: .milliseconds(20))
    }
    let slowest = letters.max() ?? .zero
    try? "open \(opened)\narrival \(arrival)\nslowest letter \(slowest)\n".write(
      to: NodSetupRenderTests.directory.appending(path: "sidebar-speed.txt"), atomically: true,
      encoding: .utf8)
    #expect(opened < .seconds(3))
    #expect(arrival < .seconds(1))
    #expect(slowest < .seconds(1))
  }
}
