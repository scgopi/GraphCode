import AppKit
import SwiftUI

/// What the rows share and the list does not: which of them a person opened, and what they
/// can ask of the pane. Rows read it as they draw, so opening one touches only that one.
@MainActor
@Observable
final class NodListModel {
  var tables: [String: NodTableState] = [:]
  var wrapped: Set<String> = []
  var opened: Set<String> = []
  /// Column widths chosen while a table was arriving. They stay once it is whole.
  @ObservationIgnored var tableWidths: [String: [CGFloat]] = [:]
  @ObservationIgnored var heightChanged: (String, CGFloat, CGFloat) -> Void = { _, _, _ in }

  /// The graph layer's views. Rows that show one follow it as the graph changes.
  var slots = NodGraphSlots()

  /// Whether the newest text is in view. The pane offers a way back to it when it is not.
  var isAtBottom = true
  /// The turn at the top of the view, once its question has scrolled out of it.
  var pinnedTurn: Int?

  @ObservationIgnored var scrollToBottom: () -> Void = {}
  @ObservationIgnored var scrollToRow: (String) -> Void = { _ in }
}

/// The chat's messages: a table with one row for each block or card. Only rows on screen
/// have views, the others keep their measured height, and rows are built off the main thread.
struct NodMessageList<RowView: View>: NSViewRepresentable {
  let input: NodRowInput
  let slots: NodGraphSlots
  let model: NodListModel
  let width: CGFloat
  let onLink: (String) -> Void
  @ViewBuilder let row: (NodRow) -> RowView

  func makeCoordinator() -> NodMessageListController { NodMessageListController(model: model) }

  func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    let controller = context.coordinator
    if model.slots.revision != slots.revision { model.slots = slots }
    controller.onLink = onLink
    controller.makeRow = { AnyView(row($0)) }
    controller.setWidth(width)
    controller.submit(input)
  }
}

@MainActor
final class NodMessageListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  /// A chat is painted from its newest turns first; the rest joins above them.
  static let firstTurns = 24

  let scroll = NSScrollView()
  let table = NodListTableView()
  private let model: NodListModel

  var onLink: (String) -> Void = { _ in }
  var makeRow: (NodRow) -> AnyView = { _ in AnyView(EmptyView()) }

  private(set) var rows: [NodRow] = []
  private var paneWidth: CGFloat = 0
  private var heights: [String: (row: NodRow, height: CGFloat)] = [:]
  private let ruler = NodTextLayout()
  private let hostRuler = NSHostingView(rootView: AnyView(EmptyView()))

  private let queue = DispatchQueue(label: "nod.rows", qos: .userInitiated)
  private nonisolated(unsafe) let builder = NodRowBuilder()
  private var shown: NodRowInput?
  private var waiting: NodRowInput?
  private var isBuilding = false
  private var followsEnd = true
  private var isAdjusting = false

  init(model: NodListModel) {
    self.model = model
    super.init()
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("messages"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.headerView = nil
    table.style = .plain
    table.selectionHighlightStyle = .none
    table.backgroundColor = .clear
    table.intercellSpacing = .zero
    table.rowSizeStyle = .custom
    table.refusesFirstResponder = true
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    table.dataSource = self
    table.delegate = self
    table.setAccessibilityLabel("Chat")
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.contentView.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0)
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
      object: scroll.contentView)
    model.heightChanged = { [weak self] id, width, height in
      self?.heightChanged(id, width: width, height: height)
    }
    model.scrollToBottom = { [weak self] in self?.goToEnd() }
    model.scrollToRow = { [weak self] in self?.go(toRow: $0) }
  }

  // MARK: Building rows

  func submit(_ input: NodRowInput) {
    guard input != shown, paneWidth > 0 else {
      if paneWidth <= 0 { waiting = input }
      return
    }
    if shown == nil || rows.isEmpty {
      shown = input
      apply(builder.update(input, lastTurns: Self.firstTurns), isWhole: true)
      if input.transcript.turns.count > Self.firstTurns { build(input) }
      return
    }
    guard !isBuilding else {
      waiting = input
      return
    }
    build(input)
  }

  private func build(_ input: NodRowInput) {
    isBuilding = true
    shown = input
    nonisolated(unsafe) let builder = builder
    queue.async { [weak self] in
      nonisolated(unsafe) let update = builder.update(input)
      DispatchQueue.main.async {
        guard let self else { return }
        self.isBuilding = false
        self.apply(update, isWhole: false)
        if let next = self.waiting {
          self.waiting = nil
          self.submit(next)
        }
      }
    }
  }

  private func apply(_ update: NodRowBuilder.Update, isWhole: Bool) {
    let anchor = anchor()
    let old = rows
    rows = Array(rows.prefix(update.keep)) + update.rows
    if isWhole || old.isEmpty {
      table.reloadData()
      settle(anchor)
      return
    }
    let start = update.keep + zip(old[update.keep...], update.rows).prefix { $0 == $1 }.count
    let oldTail = old[start...]
    let newTail = rows[start...]
    let ending = zip(oldTail.reversed(), newTail.reversed()).prefix { $0.id == $1.id }.count
    let oldMiddle = oldTail.dropLast(ending)
    let newMiddle = newTail.dropLast(ending)
    let shared = zip(oldMiddle, newMiddle).prefix { $0.id == $1.id }.count

    withoutAnimation {
      table.beginUpdates()
      let removed = (oldMiddle.startIndex + shared)..<oldMiddle.endIndex
      let inserted = (newMiddle.startIndex + shared)..<newMiddle.endIndex
      if !removed.isEmpty { table.removeRows(at: IndexSet(removed)) }
      if !inserted.isEmpty { table.insertRows(at: IndexSet(inserted)) }
      table.endUpdates()

      var changed = IndexSet()
      let updated = Array(start..<(start + shared)) + Array((rows.count - ending)..<rows.count)
      for index in updated {
        let earlier = index < start + shared ? old[index] : old[old.count - (rows.count - index)]
        guard earlier != rows[index] else { continue }
        changed.insert(index)
        refresh(index)
      }
      if !changed.isEmpty { table.noteHeightOfRows(withIndexesChanged: changed) }
    }
    settle(anchor)
  }

  /// Redraws a row that is on screen, in the view it already has.
  private func refresh(_ index: Int) {
    let row = rows[index]
    guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? NodRowCell
    else {
      return
    }
    _ = exactHeight(row)
    fill(cell, with: row)
  }

  // MARK: Place on the page

  private struct Anchor {
    var id: String
    var offset: CGFloat
  }

  /// The row a reader is looking at, unless they are at the end, which has its own rule.
  private func anchor() -> Anchor? {
    guard !followsEnd, !rows.isEmpty else { return nil }
    let top = scroll.contentView.bounds.minY
    let index = table.row(at: NSPoint(x: 1, y: top))
    guard rows.indices.contains(index) else { return nil }
    return Anchor(id: rows[index].id, offset: top - table.rect(ofRow: index).minY)
  }

  private func settle(_ anchor: Anchor?) {
    table.layoutSubtreeIfNeeded()
    if followsEnd {
      goToEnd()
    } else if let anchor, let index = rows.firstIndex(where: { $0.id == anchor.id }) {
      scroll(to: table.rect(ofRow: index).minY + anchor.offset)
    }
    updatePlace()
  }

  private func scroll(to y: CGFloat) {
    isAdjusting = true
    defer { isAdjusting = false }
    let most = max(
      table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height, 0)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, 0), most)))
    scroll.reflectScrolledClipView(scroll.contentView)
  }

  private func goToEnd() {
    followsEnd = true
    // Rows that come on screen are measured then, which can move the end once more.
    for _ in 0..<3 {
      scroll(to: .greatestFiniteMagnitude)
      table.layoutSubtreeIfNeeded()
    }
    updatePlace()
  }

  private func go(toRow id: String) {
    guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
    followsEnd = false
    scroll(to: table.rect(ofRow: index).minY)
    table.layoutSubtreeIfNeeded()
    scroll(to: table.rect(ofRow: index).minY)
    updatePlace()
  }

  @objc private func scrolled() {
    guard !isAdjusting else { return }
    followsEnd = distanceToEnd < 24
    updatePlace()
  }

  private var distanceToEnd: CGFloat {
    table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY
  }

  private func updatePlace() {
    let isAtBottom = followsEnd || distanceToEnd < 24
    if model.isAtBottom != isAtBottom { set { $0.isAtBottom = isAtBottom } }
    var pinned: Int?
    let top = scroll.contentView.bounds.minY
    let index = table.row(at: NSPoint(x: 1, y: top + 1))
    if rows.indices.contains(index), top > 0 {
      let turn = rows[index].turn
      if case .prompt = rows[index].content {} else if turn > 0, turn != .max { pinned = turn }
    }
    if model.pinnedTurn != pinned { set { $0.pinnedTurn = pinned } }
  }

  /// SwiftUI may be in the middle of an update when the list learns where it is.
  private func set(_ change: @escaping (NodListModel) -> Void) {
    DispatchQueue.main.async { [model] in change(model) }
  }

  // MARK: Sizes

  func setWidth(_ width: CGFloat) {
    guard width > 0, abs(width - paneWidth) > 0.5 else { return }
    let isFirst = paneWidth == 0
    let anchor = anchor()
    paneWidth = width
    table.setFrameSize(NSSize(width: width, height: table.frame.height))
    heights = [:]
    if isFirst {
      if let input = waiting {
        waiting = nil
        submit(input)
      }
      return
    }
    guard !rows.isEmpty else { return }
    withoutAnimation { table.reloadData() }
    settle(anchor)
  }

  private var columnWidth: CGFloat { NodTokens.Width.column(forPane: paneWidth) }

  private func contentWidth(_ row: NodRow) -> CGFloat {
    let width = columnWidth - row.indent
    return row.isProse ? min(width, NodTokens.Width.paragraph) : width
  }

  private func exactHeight(_ row: NodRow) -> CGFloat {
    if let hit = heights[row.id], hit.row == row { return hit.height }
    let height: CGFloat
    if case .prose(let text) = row.content {
      ruler.set(text, width: contentWidth(row))
      height = ruler.size.height
    } else {
      hostRuler.rootView = AnyView(
        hosted(row).frame(width: contentWidth(row)).fixedSize(horizontal: false, vertical: true))
      height = ceil(hostRuler.fittingSize.height)
    }
    heights[row.id] = (row, height)
    return height
  }

  private func hosted(_ row: NodRow) -> some View {
    makeRow(row).environment(\.colorScheme, .dark)
  }

  /// Good enough for a row nobody has seen: it is measured when it comes on screen.
  private func estimate(_ row: NodRow) -> CGFloat {
    let width = max(contentWidth(row), 100)
    switch row.content {
    case .prose(let text):
      return CGFloat(1 + text.length * 8 / Int(width)) * 26
    case .code(let code): return CGFloat(code.source.utf8.count { $0 == 10 } + 1) * 21 + 52
    case .table(let table):
      return CGFloat(min(table.rows.count, NodTable.foldAbove) + 1) * 40
    case .prompt(let message, _, _):
      return CGFloat(1 + message.text.count * 8 / Int(width)) * 26 + 22
    case .rule: return 1
    case .work, .note, .turnSummary, .answerActions, .status: return 24
    default: return 60
    }
  }

  private func heightChanged(_ id: String, width: CGFloat, height: CGFloat) {
    guard let index = rows.firstIndex(where: { $0.id == id }),
      abs(width - contentWidth(rows[index])) < 1, let known = heights[id],
      abs(known.height - height) > 0.5
    else { return }
    let anchor = anchor()
    heights[id] = (rows[index], ceil(height))
    withoutAnimation { table.noteHeightOfRows(withIndexesChanged: [index]) }
    settle(anchor)
  }

  private func withoutAnimation(_ change: () -> Void) {
    isAdjusting = true
    NSAnimationContext.beginGrouping()
    NSAnimationContext.current.duration = 0
    NSAnimationContext.current.allowsImplicitAnimation = false
    change()
    NSAnimationContext.endGrouping()
    isAdjusting = false
  }

  // MARK: Table

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(_ tableView: NSTableView, heightOfRow index: Int) -> CGFloat {
    guard rows.indices.contains(index) else { return 1 }
    let row = rows[index]
    let height: CGFloat
    if let hit = heights[row.id], hit.row == row {
      height = hit.height
    } else if index >= rows.count - 40 {
      height = exactHeight(row)
    } else {
      height = estimate(row)
    }
    return max(height + row.gap, 1)
  }

  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int)
    -> NSView?
  {
    guard rows.indices.contains(index) else { return nil }
    let row = rows[index]
    if heights[row.id]?.row != row {
      let guess = estimate(row)
      if abs(exactHeight(row) - guess) > 0.5 { correct(row.id) }
    }
    let identifier = NSUserInterfaceItemIdentifier(row.isProse ? "prose" : "card")
    let cell =
      tableView.makeView(withIdentifier: identifier, owner: nil) as? NodRowCell
      ?? NodRowCell(identifier: identifier)
    fill(cell, with: row)
    return cell
  }

  /// A wrong guess is put right after the table has finished asking.
  private var corrections: Set<String> = []

  private func correct(_ id: String) {
    corrections.insert(id)
    guard corrections.count == 1 else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let ids = corrections
      corrections = []
      let anchor = anchor()
      let indexes = IndexSet(rows.indices.filter { ids.contains(self.rows[$0].id) })
      withoutAnimation { self.table.noteHeightOfRows(withIndexesChanged: indexes) }
      settle(anchor)
    }
  }

  private func fill(_ cell: NodRowCell, with row: NodRow) {
    cell.gap = row.gap
    cell.contentWidth = contentWidth(row)
    cell.leading = max((paneWidth - columnWidth) / 2, 0) + row.indent
    cell.alphaValue = row.isDimmed ? 0.6 : 1
    if case .prose(let text) = row.content {
      cell.showText(text, onLink: onLink)
    } else {
      let id = row.id
      let width = contentWidth(row)
      cell.showCard(
        AnyView(
          hosted(row)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) {
              $0.size.height
            } action: { [model] height in
              DispatchQueue.main.async { model.heightChanged(id, width, height) }
            }
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            .id(id)))
    }
    cell.needsLayout = true
  }
}

/// Text in a row can be selected and its buttons pressed with the first click.
final class NodListTableView: NSTableView {
  override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?)
    -> Bool
  {
    true
  }

  override var acceptsFirstResponder: Bool { false }
}

final class NodRowCell: NSView {
  var gap: CGFloat = 0
  var leading: CGFloat = 0
  var contentWidth: CGFloat = 0
  private var text: NodTextView?
  private var host: NSHostingView<AnyView>?

  override var isFlipped: Bool { true }

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
  }

  required init?(coder: NSCoder) { nil }

  func showText(_ string: NSAttributedString, onLink: @escaping (String) -> Void) {
    let view =
      text
      ?? {
        let view = NodTextView.make()
        addSubview(view)
        text = view
        return view
      }()
    view.onLink = onLink
    view.set(string)
  }

  func showCard(_ card: AnyView) {
    if let host {
      host.rootView = card
    } else {
      let view = NSHostingView(rootView: card)
      view.sizingOptions = []
      addSubview(view)
      host = view
    }
  }

  override func layout() {
    super.layout()
    let frame = NSRect(
      x: leading, y: gap, width: contentWidth, height: max(bounds.height - gap, 0))
    text?.frame = frame
    host?.frame = frame
  }
}
