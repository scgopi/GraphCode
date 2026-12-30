import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// A chat in a window of its own, and a hand that presses, drags and lets go in it with the
/// events a mouse sends.
@MainActor
final class NodDragHand {
  static let answer = """
    ## Two gates

    Every paid request is **counted once**, in `UsageGate`. See [the rule](https://graphcode.app/rule).

    | Route | Gate | Status |
    |---|---|---:|
    | /export | `UsageGate` | 12 |
    | /import | [the gate](https://graphcode.app/gate) | 7 |
    | /share | none | 0 |

    Words under the table.

    ```swift
    let used = 1
    let cap = 2
    ```

    Words under the code.

    ---

    - first point
      - a deeper point
    - second point

    The last words.
    """

  let model = NodListModel()
  let controller: NodMessageListController
  let window: NSWindow
  private(set) var opened: [String] = []
  private var log = NodLog()

  init(_ answers: [String] = [answer], ending: Bool = true, height: CGFloat = 1000) {
    controller = NodMessageListController(model: model)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: height), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = controller.scroll
    controller.scroll.frame = NSRect(x: 0, y: 0, width: 800, height: height)
    let store = Store(
      initialState: NodChatFeature.State(nodeID: UUID(), loopTitle: "Gates", loopType: .goalBased)
    ) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying([])
      $0.nodFiles.list = { _ in [] }
    }
    let links = NodLinkHandler()
    links.show = { [weak self] target in
      if case .page(let url) = target { self?.opened.append(url.absoluteString) }
    }
    controller.links = links
    var actions = NodContentActions()
    actions.links = links
    controller.makeRow = { [model] row in
      AnyView(
        NodRowView(row: row, store: store, list: model, projectName: "p")
          .environment(\.nodContentActions, actions))
    }
    log.session()
    for (index, answer) in answers.enumerated() {
      let turn = index + 1
      log.user("Question \(turn)", id: "u\(turn)")
      log.turn(turn)
      let isLast = turn == answers.count
      log.say(answer, turn: turn, id: "m\(turn)", final: ending || !isLast)
      if ending || !isLast { log.endTurn(turn) }
    }
    controller.setSize(width: 800, scale: 1)
    window.orderBack(nil)
    submit()
  }

  func say(_ more: String, turn: Int) {
    log.say(more, turn: turn, id: "m\(turn)", final: false)
    submit()
  }

  func end(turn: Int) {
    log.say("", turn: turn, id: "m\(turn)", final: true)
    log.endTurn(turn)
    submit()
  }

  private func submit() {
    controller.submit(
      NodRowInput(
        transcript: log.transcript, showsCompacted: false, hasAfterTurn: false,
        style: NodMarkdownStyle()))
  }

  /// Until every view of the page is made and has its place.
  func settle() async throws {
    #expect(
      await eventually {
        controller.table.layoutSubtreeIfNeeded()
        return controller.rows.contains { $0.isProse }
          && controller.rows.indices.allSatisfy {
            guard
              let cell = controller.table.view(atColumn: 0, row: $0, makeIfNecessary: false)
            else { return true }
            return switch controller.rows[$0].content {
            case .table: view(NodTableGrid.self, in: cell)?.layoutPlan.cells.isEmpty == false
            case .code: view(NodTextView.self, in: cell) != nil
            default: true
            }
          }
      })
    try await Task.sleep(for: .milliseconds(100))
  }

  // MARK: Finding

  func index(_ part: Int, answer: Int = 1) throws -> Int {
    try #require(controller.rows.firstIndex { $0.id == "\(answer).m\(answer).\(part)" })
  }

  private func view<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
    if let found = view as? View { return found }
    return view.subviews.lazy.compactMap { self.view(type, in: $0) }.first
  }

  func view<View: NSView>(_ type: View.Type, _ part: Int, answer: Int = 1) throws -> View {
    let row = try index(part, answer: answer)
    let cell = try #require(
      controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NodRowCell)
    return try #require(view(type, in: cell))
  }

  func text(_ part: Int, answer: Int = 1) throws -> String {
    let view = try view(NodTextView.self, part, answer: answer)
    return (view.string as NSString).substring(with: view.selectedRange())
  }

  /// The rows of the table in which every cell is selected.
  func wholeRows(_ part: Int = 1, answer: Int = 1) throws -> [Int] {
    let grid = try view(NodTableGrid.self, part, answer: answer)
    return grid.layoutPlan.cells.indices.filter { row in
      grid.layoutPlan.columns.indices.allSatisfy { grid.isSelected(row: row, column: $0) }
    }
  }

  /// The left edge of a word, as a point of the window.
  func word(_ word: String, _ part: Int, answer: Int = 1) throws -> NSPoint {
    let view = try view(NodTextView.self, part, answer: answer)
    let manager = try #require(view.layoutManager)
    let range = (view.string as NSString).range(of: word)
    try #require(range.location != NSNotFound)
    let glyphs = manager.glyphRange(
      forCharacterRange: NSRange(location: range.location, length: 1), actualCharacterRange: nil)
    let box = manager.boundingRect(forGlyphRange: glyphs, in: try #require(view.textContainer))
    return view.convert(
      NSPoint(
        x: box.minX + 1 + view.textContainerOrigin.x, y: box.midY + view.textContainerOrigin.y),
      to: nil)
  }

  /// A point in a cell. Row -1 is the header.
  func cell(_ row: Int, _ column: Int, _ part: Int = 1, answer: Int = 1) throws -> NSPoint {
    let grid = try view(NodTableGrid.self, part, answer: answer)
    let plan = grid.layoutPlan
    let y = row < 0 ? plan.headerHeight / 2 : plan.y(of: row) + plan.heights[row] / 2
    let x = plan.x(of: column) + NodTableLayout.insets(column, of: plan.columns.count).left + 6
    return grid.convert(NSPoint(x: x, y: y), to: nil)
  }

  // MARK: The hand

  func event(
    _ type: NSEvent.EventType, _ place: NSPoint, clicks: Int = 1,
    flags: NSEvent.ModifierFlags = []
  ) throws -> NSEvent {
    try #require(
      NSEvent.mouseEvent(
        with: type, location: place, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
  }

  func drag(
    from: NSPoint, to: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = [],
    holding seconds: Double = 0
  ) throws {
    let content = try #require(window.contentView)
    let view = try #require(content.hitTest(content.superview?.convert(from, from: nil) ?? from))
    if from != to {
      for step in 1...6 {
        let part = CGFloat(step) / 6
        let here = NSPoint(
          x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)
        NSApp.postEvent(
          try event(.leftMouseDragged, here, clicks: clicks, flags: flags), atStart: false)
      }
    }
    let up = try event(.leftMouseUp, to, clicks: clicks, flags: flags)
    if seconds > 0 {
      let timer = Timer(timeInterval: seconds, repeats: false) { _ in
        MainActor.assumeIsolated { NSApp.postEvent(up, atStart: false) }
      }
      RunLoop.main.add(timer, forMode: .common)
    } else {
      NSApp.postEvent(up, atStart: false)
    }
    if view.acceptsFirstResponder { window.makeFirstResponder(view) }
    view.mouseDown(with: try event(.leftMouseDown, from, clicks: clicks, flags: flags))
    // A view without a loop of its own is sent the rest by the window.
    while let next = NSApp.nextEvent(
      matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true)
    {
      if next.type == .leftMouseUp {
        view.mouseUp(with: next)
      } else {
        view.mouseDragged(with: next)
      }
    }
    controller.table.layoutSubtreeIfNeeded()
  }

  func click(_ place: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
    try drag(from: place, to: place, clicks: clicks, flags: flags)
  }

  func picture() throws -> NSBitmapImageRep {
    let view = try #require(window.contentView)
    let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: picture)
    return picture
  }
}
