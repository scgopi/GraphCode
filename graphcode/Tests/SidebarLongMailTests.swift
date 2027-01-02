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

  /// How far the text went down between two pictures, in points. Compared line by line, as the
  /// scroll bar and the smoothing of letters may differ although nothing moved. macOS 26 does
  /// not tell VoiceOver's places again after a scroll, so those cannot be asked.
  private func shift(_ old: Data, _ new: Data) throws -> CGFloat {
    func lines(_ data: Data) throws -> [Double] {
      let rep = try #require(NSBitmapImageRep(data: data))
      let scale = rep.pixelsWide / Int(Self.size.width)
      return (0..<rep.pixelsHigh).map { line in
        stride(from: 36 * scale, to: 380 * scale, by: 2).reduce(0) {
          $0 + Double(rep.colorAt(x: $1, y: line)?.brightnessComponent ?? 0)
        }
      }
    }
    let (old, new) = (try lines(old), try lines(new))
    let reach = old.count / 3
    func difference(_ by: Int) -> Double {
      let common = max(0, -by)..<min(old.count, old.count - by)
      return common.reduce(0) { $0 + abs(old[$1] - new[$1 + by]) } / Double(common.count)
    }
    let best = try #require((-reach...reach).min { difference($0) < difference($1) })
    return CGFloat(best) * 500 / CGFloat(old.count)
  }

  enum Arrival: String, CaseIterable {
    case oneByOne, tenAtOnce
    /// As macOS 26 does by itself. Receipts are not in the list, so nothing moves for them.
    case withAJumpOfTheSystem
  }

  @Test(arguments: Arrival.allCases)
  func mailThatArrivesDoesNotMoveWhatIsRead(_ arrival: Arrival) async throws {
    let (state, arrivals, graph) = bench()
    let store = SidebarBench.store(state)
    let window = SidebarBench.window(
      SidebarBenchView(store: store, width: 420, arrived: arrivals), Self.size)
    defer { window.close() }
    try await settle(window)
    let list = try list(window)
    func scroll(to offset: CGFloat) async throws {
      list.contentView.scroll(to: CGPoint(x: 0, y: offset))
      list.reflectScrolledClipView(list.contentView)
      try await settle(window)
    }
    try await scroll(to: 1950)
    let earlier = try picture(window)
    try await scroll(to: 2000)
    let before = try picture(window)
    #expect(abs(try shift(earlier, before) + 50) <= 1, "a list that moves is noticed")

    let place = list.contentView.bounds.minY
    var moves: [String] = []
    var last = before
    let steps = arrival == .tenAtOnce ? [601...610] : (601...605).map { $0...$0 }
    for ids in steps {
      arrivals.posts += posts(graph, ids)
      if arrival == .withAJumpOfTheSystem, ids.lowerBound % 3 != 1 {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(5))
        list.contentView.scroll(to: CGPoint(x: 0, y: list.contentView.bounds.minY + 74))
        list.reflectScrolledClipView(list.contentView)
      }
      try await settle(window)
      try await settle(window)
      let now = try picture(window)
      let moved = try shift(last, now)
      if abs(moved) > 1 {
        moves.append("\(ids.lowerBound): \(moved)")
        Attachment.record(now, named: "after-\(ids.lowerBound).tiff")
      }
      last = now
    }
    if !moves.isEmpty { Attachment.record(before, named: "before.tiff") }
    #expect(moves.isEmpty, "by points, after each message: \(moves)")
    #expect(list.contentView.bounds.minY > place + 100, "the new messages are over what is read")
    #expect(window.frame.size == Self.size)
  }

  /// A wheel does not turn in a window that is not on screen, so this asks the hold itself.
  @Test(arguments: [true, false])
  func mailIsMadeUpForOnceWhileThePersonScrolls(isScrolling: Bool) {
    let list = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
    let document = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 5000))
    list.documentView = document
    list.contentView.scroll(to: CGPoint(x: 0, y: 2000))
    let reading = SidebarReading()
    reading.anchor = document
    reading.followsNew = false
    func row(_ top: CGFloat, _ newest: Int) {
      reading.row("read", isAt: SidebarReading.Place(top: top, newest: newest))
    }
    row(10, 1)
    reading.isScrolling = isScrolling
    row(84, 2)
    #expect(list.contentView.bounds.minY == 2074, "the new message is made up for")
    row(-2, 2)
    #expect(list.contentView.bounds.minY == (isScrolling ? 2074 : 2062))
  }

  @Test
  func anOpenMessageStaysWhereItIsAtTheVeryTop() async throws {
    var (state, arrivals, graph) = bench()
    state.sidebar.openMessage = 600
    state.sidebar.opened = [600]
    let store = SidebarBench.store(state)
    let window = SidebarBench.window(
      SidebarBenchView(store: store, width: 420, arrived: arrivals), Self.size)
    defer { window.close() }
    try await settle(window)
    let before = try picture(window)
    for id in [602, 603] {
      arrivals.posts += posts(graph, id...id)
      try await settle(window)
      try await settle(window)
      let now = try picture(window)
      let moved = try shift(before, now)
      #expect(abs(moved) <= 1, "message \(id) moved the open one by \(moved) points")
      if abs(moved) > 1 { Attachment.record(now, named: "open-\(id).tiff") }
    }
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
