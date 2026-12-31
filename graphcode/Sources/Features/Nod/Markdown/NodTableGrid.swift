import AppKit
import SwiftUI

/// Draws some of a table's columns. A drag selects cells, and Command-C copies them the way
/// a spreadsheet takes them.
final class NodTableCanvas: NSView {
  weak var grid: NodTableGrid?
  var columns: Range<Int> = 0..<0
  /// The copy of the header that stays in view draws nothing else.
  var isHeaderOnly = false
  private var pressed: NSEvent?
  private var hasMoved = false

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { !isHeaderOnly }

  private var offset: CGFloat {
    guard let grid else { return 0 }
    return grid.layoutPlan.x(of: columns.lowerBound)
  }

  override func draw(_ dirty: NSRect) {
    guard let grid, !columns.isEmpty else { return }
    let plan = grid.layoutPlan
    let count = plan.columns.count
    if isHeaderOnly {
      NodInk.ground.setFill()
      bounds.fill()
    }
    if grid.lines != nil {
      NodInk.selected.setFill()
      NSRect(x: 0, y: 0, width: bounds.width, height: plan.headerHeight - 1).fill()
    }
    NodInk.line.setFill()
    NSRect(x: 0, y: plan.headerHeight - 1, width: bounds.width, height: 1).fill()
    for column in columns {
      let insets = NodTableLayout.insets(column, of: count)
      plan.header[column].draw(
        at: NSPoint(x: plan.x(of: column) - offset + insets.left, y: NodTableLayout.padY))
    }
    guard !isHeaderOnly else { return }

    var y = plan.headerHeight
    for row in plan.cells.indices {
      let height = plan.heights[row]
      defer { y += height }
      guard y < dirty.maxY, y + height > dirty.minY else { continue }
      if row < plan.cells.count - 1 {
        NodInk.line.setFill()
        NSRect(x: 0, y: y + height - 1, width: bounds.width, height: 1).fill()
      }
      for column in columns {
        let x = plan.x(of: column) - offset
        if grid.isSelected(row: row, column: column) {
          (grid.lines == nil ? NodInk.selectedCell : NodInk.selected).setFill()
          NSRect(x: x, y: y, width: plan.columns[column], height: height - 1).fill()
        }
        let insets = NodTableLayout.insets(column, of: count)
        let cell = plan.cells[row][column]
        cell.draw(at: NSPoint(x: x + insets.left, y: y + NodTableLayout.padY))
      }
    }
  }

  private func hit(_ event: NSEvent) -> (row: Int, column: Int, point: NSPoint)? {
    guard let grid else { return nil }
    let point = convert(event.locationInWindow, from: nil)
    let plan = grid.layoutPlan
    guard let row = plan.row(at: point.y), let column = plan.column(at: point.x + offset) else {
      return nil
    }
    let insets = NodTableLayout.insets(column, of: plan.columns.count)
    return (
      row, column,
      NSPoint(
        x: point.x + offset - plan.x(of: column) - insets.left,
        y: point.y - plan.y(of: row) - NodTableLayout.padY)
    )
  }

  override func mouseDown(with event: NSEvent) {
    guard let grid else { return }
    window?.makeFirstResponder(self)
    grid.select(nil, nil)
    if let selection = NodSelection.owner(of: self) {
      selection.track(event, in: self)
    } else {
      pressed = event
      hasMoved = false
    }
  }

  override func mouseDragged(with event: NSEvent) {
    guard let grid, let pressed else { return }
    let start = pressed.locationInWindow
    let here = event.locationInWindow
    hasMoved = hasMoved || hypot(here.x - start.x, here.y - start.y) > 3
    guard hasMoved, let cell = grid.cell(at: start), let head = grid.cell(at: here) else { return }
    grid.select(cell, head)
  }

  override func mouseUp(with event: NSEvent) {
    if let pressed, !hasMoved { click(pressed) }
    pressed = nil
  }

  /// A link opens when the button is up, so a drag can begin on one.
  func click(_ event: NSEvent) {
    guard let grid, let hit = hit(event) else { return }
    let cell = grid.layoutPlan.cells[hit.row][hit.column]
    if let address = cell.address(at: hit.point) {
      grid.links.open(address)
    } else if cell.isCut {
      grid.onOpenRow(hit.row)
    } else {
      grid.select((hit.row, hit.column), nil)
    }
  }

  override func resetCursorRects() {
    guard let grid, !isHeaderOnly else { return }
    let plan = grid.layoutPlan
    for row in plan.cells.indices {
      for column in columns {
        let cell = plan.cells[row][column]
        let insets = NodTableLayout.insets(column, of: plan.columns.count)
        cell.storage.enumerateAttributes(
          in: NSRange(location: 0, length: cell.storage.length)
        ) { attributes, range, _ in
          guard attributes[.link] != nil || attributes[.nodFile] != nil else { return }
          let glyphs = cell.manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
          let box = cell.manager.boundingRect(forGlyphRange: glyphs, in: cell.container)
          addCursorRect(
            box.offsetBy(
              dx: plan.x(of: column) - offset + insets.left,
              dy: plan.y(of: row) + NodTableLayout.padY), cursor: .pointingHand)
        }
      }
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    guard !isHeaderOnly else { return }
    addTrackingArea(
      NSTrackingArea(
        rect: .zero,
        options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
        owner: self))
  }

  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    let found = hit(event).flatMap { hit in
      grid?.layoutPlan.cells[hit.row][hit.column].address(at: hit.point)
    }
    let point = convert(event.locationInWindow, from: nil)
    grid?.links.rest(
      on: found, at: NSRect(x: point.x - 4, y: point.y - 10, width: 8, height: 20), in: self)
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    grid?.links.leave(self)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let grid else { return super.menu(for: event) }
    let hit = hit(event)
    if let hit, let address = grid.layoutPlan.cells[hit.row][hit.column].address(at: hit.point),
      let menu = grid.links.menu(for: address)
    {
      return menu
    }
    if let selection = NodSelection.around(self), selection.covers(self) { return selection.menu() }
    guard let hit, grid.isSelected(row: hit.row, column: hit.column) else {
      return super.menu(for: event)
    }
    let menu = NSMenu()
    let item = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
    item.target = self
    menu.addItem(item)
    return menu
  }

  @objc func copy(_ sender: Any?) { _ = grid?.copySelection() }

  override func cancelOperation(_ sender: Any?) { grid?.select(nil, nil) }

  // MARK: VoiceOver

  override func isAccessibilityElement() -> Bool { !isHeaderOnly }
  override func accessibilityRole() -> NSAccessibility.Role? { .table }
  override func accessibilityLabel() -> String? {
    grid.map { "Table, \($0.layoutPlan.cells.count) rows" }
  }

  override func accessibilityChildren() -> [Any]? {
    guard let grid, !isHeaderOnly else { return nil }
    let plan = grid.layoutPlan
    var children: [NSAccessibilityElement] = []
    for row in plan.cells.indices {
      for column in columns {
        let cell = plan.cells[row][column]
        let text = (cell.whole ?? cell.storage).nodPlainText
        let title = plan.header[column].storage.string
        let frame = NSRect(
          x: plan.x(of: column) - offset, y: plan.y(of: row), width: plan.columns[column],
          height: plan.heights[row])
        let element = NSAccessibilityElement()
        element.setAccessibilityRole(.staticText)
        element.setAccessibilityParent(self)
        element.setAccessibilityLabel("\(title), \(text.isEmpty ? "empty" : text)")
        element.setAccessibilitySelected(grid.isSelected(row: row, column: column))
        element.setAccessibilityFrame(window?.convertToScreen(convert(frame, to: nil)) ?? frame)
        children.append(element)
      }
    }
    return children
  }
}

/// A whole table: one canvas when it fits, and a fixed first column beside a sideways
/// scrolling rest when it does not. Its header follows the page down past long tables.
final class NodTableGrid: NSView {
  private(set) var layoutPlan = NodTableLayout(NodTable(columns: [], rows: []), width: 0)
  private var table = NodTable(columns: [], rows: [])
  private let first = NodTableCanvas()
  private let rest = NodTableCanvas()
  private let scroll = NodSidewaysScrollView()
  private let edge = NSView()
  private let stickyFirst = NodTableCanvas()
  private let stickyRest = NodTableCanvas()
  private let stickyClip = NSView()
  private var marks = NodMarks()
  private var anchor: (row: Int, column: Int)?
  private var head: (row: Int, column: Int)?
  private var observers: [NSObjectProtocol] = []

  var links = NodLinkHandler()
  var onOpenRow: (Int) -> Void = { _ in }
  /// How many columns are out of view to the right.
  var onHiddenColumns: (Int) -> Void = { _ in }

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    for canvas in [first, rest, stickyFirst, stickyRest] { canvas.grid = self }
    stickyFirst.isHeaderOnly = true
    stickyRest.isHeaderOnly = true
    scroll.documentView = rest
    edge.wantsLayer = true
    edge.layer?.backgroundColor = NodInk.line.cgColor
    stickyClip.clipsToBounds = true
    stickyClip.addSubview(stickyRest)
    [first, scroll, edge, stickyFirst, stickyClip].forEach(addSubview)
    scroll.contentView.postsBoundsChangedNotifications = true
    observe(scroll.contentView)
  }

  required init?(coder: NSCoder) { nil }

  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  func set(_ table: NodTable, plan: NodTableLayout, marks: NodMarks = NodMarks()) {
    if marks != self.marks || !marks.query.isEmpty {
      var before = 0
      for cell in plan.header + plan.cells.flatMap(\.self) {
        marks.after(before).paint(cell.manager)
        before += NodMarks.ranges(of: marks.query, in: (cell.whole ?? cell.storage).string).count
      }
      self.marks = marks
    }
    if table != self.table {
      anchor = nil
      head = nil
    }
    self.table = table
    layoutPlan = plan
    needsLayout = true
    for canvas in [first, rest, stickyFirst, stickyRest] {
      canvas.needsDisplay = true
      window?.invalidateCursorRects(for: canvas)
    }
  }

  override func layout() {
    super.layout()
    let count = layoutPlan.columns.count
    let height = layoutPlan.height
    let isWide = layoutPlan.isWide && count > 1
    let split = isWide ? layoutPlan.columns[0] : layoutPlan.width
    first.columns = 0..<(isWide ? 1 : count)
    stickyFirst.columns = first.columns
    first.frame = NSRect(x: 0, y: 0, width: split, height: height)
    scroll.isHidden = !isWide
    edge.isHidden = !isWide
    stickyClip.isHidden = !isWide
    if isWide {
      rest.columns = 1..<count
      stickyRest.columns = rest.columns
      scroll.frame = NSRect(x: split, y: 0, width: max(bounds.width - split, 0), height: height)
      rest.setFrameSize(
        NSSize(width: max(layoutPlan.width - split, scroll.frame.width), height: height))
      edge.frame = NSRect(x: split - 1, y: 0, width: 1, height: height)
    }
    follow()
  }

  // MARK: The header that stays

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    observers.dropFirst().forEach(NotificationCenter.default.removeObserver)
    observers = Array(observers.prefix(1))
    if let page = pageClip {
      page.postsBoundsChangedNotifications = true
      observe(page)
    }
  }

  private var pageClip: NSClipView? {
    var view = superview
    while let next = view {
      if let clip = next as? NSClipView { return clip }
      view = next.superview
    }
    return nil
  }

  private func observe(_ clip: NSClipView) {
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
      ) { [weak self] _ in MainActor.assumeIsolated { self?.follow() } })
  }

  private func follow() {
    let top = pageClip.map { convert($0.bounds, from: $0).minY } ?? 0
    let headerHeight = layoutPlan.headerHeight
    let isStuck = top > 0 && top < layoutPlan.height - 2 * headerHeight
    stickyFirst.isHidden = !isStuck
    stickyClip.isHidden = !isStuck || !layoutPlan.isWide
    if isStuck {
      stickyFirst.frame = NSRect(x: 0, y: top, width: first.frame.width, height: headerHeight)
      stickyClip.frame = NSRect(
        x: scroll.frame.minX, y: top, width: scroll.frame.width, height: headerHeight)
      stickyRest.frame = NSRect(
        x: -scroll.contentView.bounds.minX, y: 0, width: rest.frame.width, height: headerHeight)
    }
    if layoutPlan.isWide {
      let end = first.frame.width + scroll.contentView.bounds.maxX
      onHiddenColumns(layoutPlan.hiddenColumns(after: end))
    } else {
      onHiddenColumns(0)
    }
  }

  // MARK: Selecting

  func select(_ start: (row: Int, column: Int)?, _ end: (row: Int, column: Int)?) {
    if start == nil, end == nil { anchor = nil }
    if let start { anchor = start }
    head = end ?? start
    first.needsDisplay = true
    rest.needsDisplay = true
  }

  private var selection: (rows: ClosedRange<Int>, columns: ClosedRange<Int>)? {
    guard let anchor, let head else { return nil }
    return (
      min(anchor.row, head.row)...max(anchor.row, head.row),
      min(anchor.column, head.column)...max(anchor.column, head.column)
    )
  }

  /// The lines that a selection reaching past this table covers. The header is line 0.
  var lines: Range<Int>? {
    didSet {
      guard lines != oldValue else { return }
      for canvas in [first, rest, stickyFirst, stickyRest] { canvas.needsDisplay = true }
    }
  }

  /// The cell at a point of the window, or the nearest one beside the table. Nil on the
  /// header, and above and below the table.
  func cell(at place: NSPoint) -> (row: Int, column: Int)? {
    let point = convert(place, from: nil)
    guard let row = layoutPlan.row(at: point.y), !layoutPlan.columns.isEmpty else { return nil }
    let isInRest = !scroll.isHidden && point.x >= first.frame.width
    let x = isInRest ? point.x + scroll.contentView.bounds.minX : point.x
    return (row, layoutPlan.column(at: min(max(x, 0), layoutPlan.width - 1)) ?? 0)
  }

  func isSelected(row: Int, column: Int) -> Bool {
    if let lines { return lines.contains(row + 1) }
    guard let selection else { return false }
    return selection.rows.contains(row) && selection.columns.contains(column)
  }

  func copySelection() -> Bool {
    guard let selection else { return false }
    NodClipboard.copy(NodCopy(table, rows: selection.rows, columns: selection.columns))
    return true
  }
}

struct NodTableGridView: NSViewRepresentable {
  let table: NodTable
  /// Column widths kept from when the table began to arrive, so none of them moves.
  var fixed: [CGFloat]?
  var opened: Set<Int> = []
  var onOpenRow: (Int) -> Void = { _ in }
  var onHiddenColumns: (Int) -> Void = { _ in }
  var links = NodLinkHandler()

  final class Coordinator {
    private struct Key: Equatable {
      var table: NodTable
      var width: CGFloat
      var opened: Set<Int>
      var fixed: [CGFloat]?
    }

    private var key: Key?
    private var plan: NodTableLayout?

    func plan(_ view: NodTableGridView, width: CGFloat) -> NodTableLayout {
      let asked = Key(table: view.table, width: width, opened: view.opened, fixed: view.fixed)
      if let plan, key == asked { return plan }
      let plan = NodTableLayout(view.table, width: width, opened: view.opened, fixed: view.fixed)
      self.plan = plan
      key = asked
      return plan
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NodTableGrid { NodTableGrid() }

  func updateNSView(_ grid: NodTableGrid, context: Context) {
    grid.links = links
    grid.lines = context.environment.nodSelected
    grid.onOpenRow = onOpenRow
    grid.onHiddenColumns = { count in
      // Told during layout, and SwiftUI state cannot change then.
      DispatchQueue.main.async { onHiddenColumns(count) }
    }
    if grid.bounds.width > 0 {
      grid.set(
        table, plan: context.coordinator.plan(self, width: grid.bounds.width),
        marks: context.environment.nodMarks)
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NodTableGrid, context: Context) -> CGSize?
  {
    let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 600
    let plan = context.coordinator.plan(self, width: width)
    nsView.set(table, plan: plan, marks: context.environment.nodMarks)
    return CGSize(width: width, height: plan.height)
  }
}
