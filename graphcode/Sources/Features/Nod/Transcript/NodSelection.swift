import AppKit
import SwiftUI

/// A place in the chat. In text it is a letter's place, with nothing between the bounds. In a
/// table it is one line, with the header as line 0, and a picture or a rule is one whole.
struct NodPlace: Equatable {
  var row: String
  var lower: Int
  var upper: Int
}

/// A selection that reaches over more than one block. Every block is a view of its own and
/// AppKit's selection ends with the view, so the list keeps both ends and the views show their
/// share. Within one text or among the cells of one table the view keeps its own.
@MainActor
final class NodSelection {
  /// Past this the rich forms would hold up the app, and only the Markdown is copied.
  static let mostRich = 500_000

  unowned let list: NodMessageListController
  private(set) var range: (anchor: NodPlace, head: NodPlace)?
  /// Where the last press was, from which a click with Shift selects.
  private var origin: NodPlace?
  private weak var lastView: NSView?
  private var places: [String: Int]?

  init(list: NodMessageListController) { self.list = list }

  /// The selection that a drag beginning in `view` belongs to. Messages of the person, cards
  /// and tool output are no part of an answer and keep to themselves.
  static func owner(of view: NSView) -> NodSelection? {
    guard let selection = around(view) else { return nil }
    let index = selection.list.table.row(for: view)
    let rows = selection.list.rows
    return rows.indices.contains(index) && rows[index].selectableLength != nil ? selection : nil
  }

  static func around(_ view: NSView) -> NodSelection? {
    var next = view.superview
    while let here = next {
      if let table = here as? NodListTableView { return table.selection }
      next = here.superview
    }
    return nil
  }

  // MARK: What is selected

  func rowsChanged() { places = nil }

  /// Drops a selection whose rows are gone.
  func check() {
    if let range, index(of: range.anchor.row) == nil || index(of: range.head.row) == nil { clear() }
  }

  private func index(of row: String) -> Int? {
    if places == nil {
      places = Dictionary(
        list.rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    return places?[row]
  }

  private struct Ends {
    var first: Int
    var from: Int
    var last: Int
    var to: Int
  }

  private var ends: Ends? {
    guard let range, let anchor = index(of: range.anchor.row), let head = index(of: range.head.row)
    else { return nil }
    if anchor == head {
      return Ends(
        first: anchor, from: min(range.anchor.lower, range.head.lower),
        last: anchor, to: max(range.anchor.upper, range.head.upper))
    }
    return anchor < head
      ? Ends(first: anchor, from: range.anchor.lower, last: head, to: range.head.upper)
      : Ends(first: head, from: range.head.lower, last: anchor, to: range.anchor.upper)
  }

  func part(of row: String) -> Range<Int>? {
    range == nil ? nil : index(of: row).flatMap(part(at:))
  }

  private func part(at index: Int) -> Range<Int>? {
    guard let ends, index >= ends.first, index <= ends.last,
      let length = list.rows[index].selectableLength
    else { return nil }
    let from = index == ends.first ? min(ends.from, length) : 0
    let to = index == ends.last ? min(ends.to, length) : length
    return from < to ? from..<to : nil
  }

  func covers(_ view: NSView) -> Bool {
    let index = list.table.row(for: view)
    return range != nil && list.rows.indices.contains(index) && part(at: index) != nil
  }

  func set(_ anchor: NodPlace, _ head: NodPlace) {
    if let range, range.anchor == anchor, range.head == head { return }
    range = (anchor, head)
    list.showSelection()
  }

  func clear() {
    guard range != nil else { return }
    range = nil
    list.showSelection()
  }

  // MARK: The pointer

  private func place(of event: NSEvent) -> NodPlace? {
    let table = list.table
    let point = table.convert(event.locationInWindow, from: nil)
    let shown = table.visibleRect
    guard !shown.isEmpty, !list.rows.isEmpty else { return nil }
    let y = min(max(point.y, shown.minY), shown.maxY - 1)
    var index = table.row(at: NSPoint(x: 1, y: y))
    if index < 0 { index = list.rows.count - 1 }
    if list.rows[index].selectableLength == nil {
      if let above = list.rows[..<index].last(where: { $0.selectableLength != nil }) {
        return end(of: above)
      }
      return list.rows[index...].first { $0.selectableLength != nil }.map(start(of:))
    }
    let row = list.rows[index]
    let frame = table.rect(ofRow: index)
    if y < frame.minY + row.gap { return start(of: row) }
    guard
      let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NodRowCell
    else { return nil }
    let here = NSPoint(x: point.x, y: y)
    switch row.content {
    case .prose, .code:
      guard let text = cell.descendant(NodTextView.self) else { return nil }
      let local = text.convert(here, from: table)
      if local.y < 0 { return start(of: row) }
      if local.y > text.bounds.maxY { return end(of: row) }
      let place = text.characterIndexForInsertion(at: local)
      return NodPlace(row: row.id, lower: place, upper: place)
    case .table:
      guard let grid = cell.descendant(NodTableGrid.self) else { return nil }
      let local = grid.convert(here, from: table)
      if local.y > grid.bounds.maxY { return end(of: row) }
      let line = (grid.layoutPlan.row(at: local.y) ?? -1) + 1
      return NodPlace(row: row.id, lower: line, upper: line + 1)
    default:
      return NodPlace(row: row.id, lower: 0, upper: 1)
    }
  }

  private func start(of row: NodRow) -> NodPlace { NodPlace(row: row.id, lower: 0, upper: 0) }

  private func end(of row: NodRow) -> NodPlace {
    let length = row.selectableLength ?? 0
    return NodPlace(row: row.id, lower: length, upper: length)
  }

  /// A double click takes words and a triple click takes paragraphs.
  private func grown(_ place: NodPlace, clicks: Int) -> NodPlace {
    guard clicks > 1, let index = index(of: place.row),
      let text = list.rows[index].selectableText, text.length > 0
    else { return place }
    let letter = min(place.lower, text.length - 1)
    let range =
      clicks == 2
      ? text.doubleClick(at: letter)
      : (text.string as NSString).paragraphRange(for: NSRange(location: letter, length: 0))
    return NodPlace(row: place.row, lower: range.location, upper: NSMaxRange(range))
  }

  /// Follows the pointer until the button is up. `view` is what was pressed.
  func track(_ event: NSEvent, in view: NSView) {
    guard let window = view.window, let pressed = place(of: event) else { return }
    let grid = (view as? NodTableCanvas)?.grid
    let isExtending =
      event.modifierFlags.contains(.shift) && origin.map { index(of: $0.row) != nil } == true
    let cell = isExtending ? nil : grid?.cell(at: event.locationInWindow)
    let anchor = isExtending ? origin ?? pressed : grown(pressed, clicks: event.clickCount)
    origin = anchor
    clear()
    if lastView !== view { forgetLastView() }
    lastView = view

    var last = event
    var hasMoved = isExtending || event.clickCount > 1
    if hasMoved {
      extend(from: anchor, to: grown(pressed, clicks: event.clickCount))
    } else {
      (view as? NodTextView)?.setSelectedRange(NSRange(location: pressed.lower, length: 0))
    }
    NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.03)
    defer { NSEvent.stopPeriodicEvents() }
    while let next = window.nextEvent(
      matching: [.leftMouseDragged, .leftMouseUp, .periodic], until: .distantFuture,
      inMode: .eventTracking, dequeue: true), next.type != .leftMouseUp
    {
      if next.type == .leftMouseDragged {
        last = next
        // A click with an unsteady hand is still a click.
        let start = event.locationInWindow
        let now = next.locationInWindow
        hasMoved = hasMoved || hypot(now.x - start.x, now.y - start.y) > 3
      } else if hasMoved {
        if !(view is NodListTableView), view.enclosingScrollView !== list.scroll {
          view.autoscroll(with: last)
        }
        list.table.autoscroll(with: last)
      }
      guard hasMoved else { continue }
      if let grid, let cell, let head = grid.cell(at: last.locationInWindow) {
        clear()
        grid.select(cell, head)
      } else if let head = place(of: last) {
        grid?.select(nil, nil)
        extend(from: anchor, to: grown(head, clicks: event.clickCount))
      }
    }
    if !hasMoved { click(event, in: view) }
    if range != nil {
      window.makeFirstResponder(list.table)
      announce()
    } else if hasMoved {
      window.makeFirstResponder(view is NodListTableView ? nil : view)
    }
  }

  private func extend(from anchor: NodPlace, to head: NodPlace) {
    guard anchor.row == head.row, let index = index(of: head.row),
      list.rows[index].selectableText != nil,
      let cell = list.table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NodRowCell,
      let text = cell.descendant(NodTextView.self)
    else { return set(anchor, head) }
    clear()
    lastView = text
    let from = min(anchor.lower, head.lower)
    text.setSelectedRange(
      NSRange(location: from, length: max(anchor.upper, head.upper) - from))
  }

  private func click(_ event: NSEvent, in view: NSView) {
    if let text = view as? NodTextView {
      if event.clickCount == 1 { text.openAddress(at: event) }
    } else if let canvas = view as? NodTableCanvas {
      canvas.click(event)
    }
  }

  private func forgetLastView() {
    (lastView as? NodTextView)?.setSelectedRange(NSRange(location: 0, length: 0))
    (lastView as? NodTableCanvas)?.grid?.select(nil, nil)
    lastView = nil
  }

  // MARK: Copying

  /// What is selected anywhere in the chat, also while the message box has the keyboard.
  func copy() -> Bool {
    if range != nil {
      guard let copy = content else { return false }
      copy.write(to: NodClipboard.board)
      return true
    }
    guard let view = lastView, view.window != nil else { return false }
    if let text = view as? NodTextView {
      return text.writeSelection(to: NodClipboard.board, types: [])
    }
    return (view as? NodTableCanvas)?.grid?.copySelection() ?? false
  }

  func menu() -> NSMenu {
    let menu = NSMenu()
    let item = NSMenuItem(
      title: "Copy", action: #selector(NodListTableView.copy(_:)), keyEquivalent: "")
    item.target = list.table
    menu.addItem(item)
    return menu
  }

  private var content: NodCopy? {
    let blocks = selectedBlocks
    guard !blocks.isEmpty else { return nil }
    let text = blocks.map(Self.markdown).joined(separator: "\n\n")
    guard text.utf8.count <= Self.mostRich else { return NodCopy(text) }
    var whole = NodMarkdown("", style: NodMarkdownStyle())
    whole.blocks = blocks
    return NodCopy(text, whole)
  }

  private var selectedBlocks: [NodMarkdown.Block] {
    guard let ends else { return [] }
    return (ends.first...ends.last).compactMap { index in
      guard let part = part(at: index) else { return nil }
      let row = list.rows[index]
      switch row.content {
      case .prose(let text):
        return NodMarkdown.Block(
          content: .prose(text.nodCut(NSRange(part))), first: .paragraph, last: .paragraph)
      case .code(var code):
        if part.count < code.text.length {
          code.text = code.text.attributedSubstring(from: NSRange(part))
          code.source = code.text.string
        }
        return NodMarkdown.Block(content: .code(code), first: .code, last: .code)
      case .table(let table):
        var kept = list.model.tables[row.id]?.sorted(table) ?? table
        kept.rows = part.filter { $0 > 0 }.map { kept.rows[$0 - 1] }
        return NodMarkdown.Block(content: .table(kept), first: .table, last: .table)
      case .images(let pictures):
        return NodMarkdown.Block(content: .images(pictures), first: .image, last: .image)
      case .rule:
        return NodMarkdown.Block(content: .rule, first: .rule, last: .rule)
      default: return nil
      }
    }
  }

  private static func markdown(_ block: NodMarkdown.Block) -> String {
    switch block.content {
    case .prose(let text): text.nodSourceMarkdown
    case .code(let code): "```\(code.language ?? "")\n\(code.source)\n```"
    case .table(let table): table.markdown()
    case .images(let pictures): pictures.map(\.markdown).joined(separator: "\n")
    case .rule: "---"
    }
  }

  private func announce() {
    let blocks = selectedBlocks
    let tables = blocks.count { if case .table = $0.content { true } else { false } }
    let words = tables == 0 ? "" : tables == 1 ? ", with a table" : ", with \(tables) tables"
    NSAccessibility.post(
      element: list.table, notification: .announcementRequested,
      userInfo: [
        .announcement: "\(blocks.count) parts selected\(words)",
        .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
  }
}

extension NodRow {
  /// How many places a selection can end at. Nil for a row that is no part of an answer.
  var selectableLength: Int? {
    switch content {
    case .prose(let text): text.length
    case .code(let code): code.text.length
    case .table(let table): table.rows.count + 1
    case .images, .rule: 1
    default: nil
    }
  }

  var selectableText: NSAttributedString? {
    switch content {
    case .prose(let text): text
    case .code(let code): code.text
    default: nil
    }
  }
}

extension NSView {
  func descendant<View: NSView>(_ type: View.Type) -> View? {
    for child in subviews {
      if let found = child as? View ?? child.descendant(type) { return found }
    }
    return nil
  }
}

private struct NodSelectedKey: EnvironmentKey {
  static let defaultValue: Range<Int>? = nil
}

extension EnvironmentValues {
  /// The share of a selection in the chat that falls on this block.
  var nodSelected: Range<Int>? {
    get { self[NodSelectedKey.self] }
    set { self[NodSelectedKey.self] = newValue }
  }
}
