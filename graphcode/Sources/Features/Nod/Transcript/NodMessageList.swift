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
  var pinnedHeight: CGFloat = 0

  /// The message under the pointer.
  var hovered: NodMessagePart?
  /// The message the arrow keys are on. The message box keeps the keyboard itself.
  var keyRow: String?
  /// The message box has the keyboard, so an open card can be answered with a key.
  var hasKeys = false
  var query = ""
  var match: (row: String, occurrence: Int)?

  func tableState(_ id: String) -> Binding<NodTableState> {
    Binding(get: { self.tables[id] ?? NodTableState() }, set: { self.tables[id] = $0 })
  }

  func marks(for row: String) -> NodMarks {
    NodMarks(query: query, current: match?.row == row ? match?.occurrence : nil)
  }

  /// Grows with each change of a selection that reaches over several rows.
  var selectionChanges = 0
  @ObservationIgnored var selectedPart: (String) -> Range<Int>? = { _ in nil }
  @ObservationIgnored var copySelection: () -> Bool = { false }

  func selected(in row: String) -> Range<Int>? {
    _ = selectionChanges
    return selectedPart(row)
  }

  @ObservationIgnored var scrollToBottom: () -> Void = {}
  /// Puts a row this far under the top, once there is such a row.
  @ObservationIgnored var scrollToRow: (String, CGFloat) -> Void = { _, _ in }
  /// Goes to a heading of the newest reply that has it.
  @ObservationIgnored var scrollToHeading: (String) -> Void = { _ in }
  /// Goes to a message, and marks it for two seconds.
  @ObservationIgnored var goToMessage: (String) -> Void = { _ in }
  /// The next file, link or picture of the message the keyboard is on, or of the newest one.
  @ObservationIgnored var quickLook: () -> Bool = { false }
  @ObservationIgnored var moveKey: (Int) -> Void = { _ in }
  @ObservationIgnored var moveQuestion: (Int) -> Void = { _ in }
  @ObservationIgnored var keyedRow: () -> NodRow? = { nil }
}

/// The chat's messages: a table with one row for each block or card. Only rows on screen
/// have views, the others keep their measured height, and rows are built off the main thread.
struct NodMessageList<RowView: View, Bar: View>: NSViewRepresentable {
  let input: NodRowInput
  let slots: NodGraphSlots
  let model: NodListModel
  let width: CGFloat
  let links: NodLinkHandler
  /// The message `/fork` asks about.
  var forking: String?
  @ViewBuilder let row: (NodRow) -> RowView
  @ViewBuilder let bar: (NodRow) -> Bar

  func makeCoordinator() -> NodMessageListController { NodMessageListController(model: model) }

  func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    let controller = context.coordinator
    if model.slots.revision != slots.revision { model.slots = slots }
    controller.links = links
    controller.makeRow = { AnyView(row($0)) }
    controller.bar.make = { AnyView(bar($0)) }
    controller.bar.forking = forking
    controller.setSize(width: width, scale: input.style.scale)
    controller.submit(input)
    controller.placeBar()
  }
}

@MainActor
final class NodMessageListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  /// A chat is painted from its newest turns first; the rest joins above them.
  static let firstTurns = 24

  let scroll = NSScrollView()
  let table = NodListTableView()
  let bar = NodFloatingBar()
  let model: NodListModel

  var links = NodLinkHandler()
  var makeRow: (NodRow) -> AnyView = { _ in AnyView(EmptyView()) }

  private(set) var rows: [NodRow] = [] { didSet { selection.rowsChanged() } }
  private(set) lazy var selection = NodSelection(list: self)
  private var paneWidth: CGFloat = 0
  private var scale: CGFloat = 1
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
  private var looked: Look?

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
    table.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: table)
    scroll.contentView.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(resized), name: NSView.frameDidChangeNotification,
      object: scroll.contentView)
    model.heightChanged = { [weak self] id, width, height in
      self?.heightChanged(id, width: width, height: height)
    }
    model.scrollToBottom = { [weak self] in self?.goToEnd() }
    model.scrollToRow = { [weak self] in self?.go(toRow: $0, below: $1) }
    model.scrollToHeading = { [weak self] in self?.go(toHeading: $0) }
    model.goToMessage = { [weak self] in self?.go(toMessage: $0) }
    model.quickLook = { [weak self] in self?.quickLook() ?? false }
    model.moveKey = { [weak self] in self?.moveKey(by: $0) }
    model.moveQuestion = { [weak self] in self?.moveQuestion(by: $0) }
    model.keyedRow = { [weak self] in
      guard let self, let id = self.model.keyRow else { return nil }
      return self.rows.first { $0.id == id }
    }
    table.selection = selection
    model.selectedPart = { [weak self] in self?.selection.part(of: $0) }
    model.copySelection = { [weak self] in self?.selection.copy() ?? false }
    followMarks()
    addBar()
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
    if let wanted { go(toRow: wanted.id, below: wanted.below) }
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
    selection.check()
    table.layoutSubtreeIfNeeded()
    if followsEnd {
      goToEnd()
    } else if let anchor, let index = rows.firstIndex(where: { $0.id == anchor.id }) {
      scroll(to: table.rect(ofRow: index).minY + anchor.offset)
      table.layoutSubtreeIfNeeded()
    }
    table.alignRowViews()
    updatePlace()
  }

  private func scroll(to y: CGFloat) {
    isAdjusting = true
    defer { isAdjusting = false }
    let most = contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.height
    // A short chat sits at the bottom, next to the message box.
    let slack = max(-most, 0)
    if scroll.contentInsets.top != slack { scroll.contentInsets.top = slack }
    scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, -slack), max(most, -slack))))
    scroll.reflectScrolledClipView(scroll.contentView)
    knownHeight = table.frame.height
    knownRoom = scroll.contentView.bounds.height
  }

  private var contentHeight: CGFloat {
    rows.isEmpty ? 0 : table.rect(ofRow: rows.count - 1).maxY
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

  /// A row asked for before it was built: a fold that is opening, or an earlier turn.
  private var wanted: (id: String, below: CGFloat)?

  private func go(toRow id: String, below: CGFloat) {
    guard let index = rows.firstIndex(where: { $0.id == id }) else {
      wanted = (id, below)
      return
    }
    wanted = nil
    followsEnd = false
    for _ in 0..<2 {
      scroll(to: table.rect(ofRow: index).minY - below)
      table.layoutSubtreeIfNeeded()
    }
    updatePlace()
  }

  private func go(toHeading name: String) {
    let wanted = NodDocument.anchor(name)
    for row in rows.reversed() {
      guard case .prose(let text) = row.content, let place = text.nodHeading(wanted) else {
        continue
      }
      let layout = NodTextLayout(text, width: contentWidth(row))
      go(toRow: row.id, below: NodTokens.Space.xl - layout.top(of: place))
      return
    }
  }

  private func go(toMessage row: String) {
    go(toRow: row, below: 70)
    guard let index = rows.firstIndex(where: { $0.id == row }),
      let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NodRowCell
    else { return }
    cell.mark()
  }

  /// The height the last scroll was made for. AppKit measures rows late and moves the page
  /// by itself then, which must not be taken for a person scrolling away from the end.
  private var knownHeight: CGFloat = 0
  private var knownRoom: CGFloat = 0

  @objc private func resized() {
    defer { placeBar() }
    guard !isAdjusting, followsEnd else { return }
    scroll(to: .greatestFiniteMagnitude)
  }

  @objc private func scrolled() {
    defer { barFollowsPage() }
    guard !isAdjusting else { return }
    if followsEnd,
      table.frame.height != knownHeight
        || scroll.contentView.bounds.height != knownRoom
    {
      scroll(to: .greatestFiniteMagnitude)
      return
    }
    followsEnd = distanceToEnd < 24
    updatePlace()
  }

  private var distanceToEnd: CGFloat {
    contentHeight + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY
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
    if cell.row != row.id { cell.forgetSelection() }
    cell.row = row.id
    cell.gap = row.gap
    cell.contentWidth = contentWidth(row)
    cell.leading = max((paneWidth - columnWidth) / 2, 0) + row.indent
    if case .prose(let text) = row.content {
      cell.showText(text, links: links)
      cell.showMarks(model.marks(for: row.id))
      cell.showSelection(selection.part(of: row.id))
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

extension NodMessageListController {
  /// Prose rows are not SwiftUI, so they are told of a search by hand.
  private func followMarks() {
    withObservationTracking {
      _ = model.query
      _ = model.match
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        self?.paintMarks()
        self?.followMarks()
      }
    }
  }

  private func paintMarks() {
    table.enumerateAvailableRowViews { [weak self] _, index in
      guard let self, rows.indices.contains(index), rows[index].isProse,
        let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? NodRowCell
      else { return }
      cell.showMarks(model.marks(for: rows[index].id))
    }
  }

  /// Prose rows are told of a selection by hand too.
  func showSelection() {
    model.selectionChanges += 1
    table.enumerateAvailableRowViews { [weak self] _, index in
      guard let self, rows.indices.contains(index), rows[index].isProse,
        let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? NodRowCell
      else { return }
      cell.showSelection(selection.part(of: rows[index].id))
    }
  }

  // MARK: Keys

  private func moveKey(by step: Int) {
    let stops = rows.indices.filter { rows[$0].isStop }
    guard !stops.isEmpty else { return }
    let here = model.keyRow.flatMap { id in stops.firstIndex { rows[$0].id == id } }
    let next = here.map { min(max($0 + step, 0), stops.count - 1) } ?? stops.count - 1
    let index = stops[next]
    model.keyRow = rows[index].id
    model.hovered = nil
    let frame = table.rect(ofRow: index)
    let shown = scroll.contentView.bounds
    if frame.minY < shown.minY + 70 {
      go(toRow: rows[index].id, below: 70)
    } else if frame.maxY > shown.maxY - 12 {
      go(toRow: rows[index].id, below: max(shown.height - frame.height - 12, 0))
    }
  }

  private func moveQuestion(by step: Int) {
    let questions = rows.indices.filter { rows[$0].id.hasSuffix(".prompt") }
    let top = scroll.contentView.bounds.minY
    let target =
      step < 0
      ? questions.last { table.rect(ofRow: $0).minY < top - 2 }
      : questions.first { table.rect(ofRow: $0).minY > top + 2 }
    if let target {
      go(toRow: rows[target].id, below: 0)
    } else if step > 0 {
      goToEnd()
    }
  }

  /// Where the last look was, so that the next one goes on from there.
  private struct Look: Equatable {
    var row: String
    var place: Int
  }

  private func quickLook() -> Bool {
    let turn =
      model.keyRow.flatMap { id in rows.first { $0.id == id }?.turn }
      ?? rows.last { $0.turn != .max }?.turn
    var places: [Look] = []
    for row in rows where row.turn == turn {
      switch row.content {
      case .prose(let text):
        places += text.nodAddresses.map { Look(row: row.id, place: $0) }
      case .images(let pictures):
        places += pictures.indices.map { Look(row: row.id, place: $0) }
      default: break
      }
    }
    guard !places.isEmpty else { return false }
    let next = looked.flatMap(places.firstIndex(of:)).map { ($0 + 1) % places.count } ?? 0
    let look = places[next]
    looked = look
    guard let index = rows.firstIndex(where: { $0.id == look.row }) else { return false }
    let frame = table.rect(ofRow: index)
    if !scroll.contentView.bounds.intersects(frame) || frame.height > 200 {
      go(toRow: look.row, below: 120)
    }
    if case .images(let pictures) = rows[index].content {
      links.showPicture(pictures[look.place])
    } else if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NodRowCell {
      cell.look(at: look.place)
    }
    return true
  }

  // MARK: Sizes

  func setSize(width: CGFloat, scale: CGFloat) {
    guard width > 0, abs(width - paneWidth) > 0.5 || scale != self.scale else { return }
    self.scale = scale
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

  /// Where the messages end at the right.
  var trailingEdge: CGFloat { max((paneWidth - columnWidth) / 2, 0) + columnWidth }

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
      return CGFloat(1 + text.length * 7 / Int(width)) * 22
    case .code(let code): return CGFloat(code.source.utf8.count { $0 == 10 } + 1) * 19 + 52
    case .table(let table):
      return CGFloat(min(table.rows.count, NodTable.foldAbove) + 1) * 40
    case .prompt(let message, _, _, _, _):
      return CGFloat(1 + message.text.count * 7 / Int(width)) * 22 + 22 + NodPromptBand.barHeight
    case .sent(let message, _, _):
      return CGFloat(1 + message.text.count * 7 / Int(width)) * 22 + 22
    case .rule: return 1
    case .activity, .note, .stopped, .status, .divider, .sources: return 22
    case .changedFiles(let changes):
      return NodChangedFilesView.headerHeight
        + CGFloat(changes.files.count) * NodChangedFilesView.rowHeight
    case .document: return 72
    case .images: return 300
    case .answerActions: return 22
    case .step: return 34
    case .checklist(let list, let isFinished, _):
      return isFinished ? 22 : 24 + CGFloat(list.items.count) * 26
    case .review(let hunks):
      let diff = hunks.first?.staged.diff ?? ""
      return CGFloat(diff.split(separator: "\n").count) * 21 + 130
    case .item(let item): return Self.estimate(item)
    default: return 60
    }
  }

  private static func estimate(_ item: NodTranscript.Item) -> CGFloat {
    switch item {
    case .permission: return 190
    case .conflict: return 170
    case .question(let card) where card.isUnasked: return 22
    case .question(let card):
      guard let first = card.asked.questions.first else { return 22 }
      return 150 + CGFloat(first.options.count) * 58
    case .plan(let card): return card.isOpen ? 180 + CGFloat(card.plan.steps.count) * 60 : 22
    case .helpers(let group): return 60 + CGFloat(group.helpers.count) * 37
    case .goalCheck: return 22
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
}

/// Text in a row can be selected and its buttons pressed with the first click.
final class NodListTableView: NSTableView {
  override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?)
    -> Bool
  {
    true
  }

  weak var selection: NodSelection?

  /// The table itself takes the keyboard only for a selection over several rows.
  override var acceptsFirstResponder: Bool { selection?.range != nil }

  override func mouseDown(with event: NSEvent) { selection?.track(event, in: self) }

  override func keyDown(with event: NSEvent) { interpretKeyEvents([event]) }

  @objc func copy(_ sender: Any?) { _ = selection?.copy() }

  override func selectAll(_ sender: Any?) {}

  override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(copy(_:)) { return selection?.range != nil }
    if item.action == #selector(selectAll(_:)) { return false }
    return super.validateUserInterfaceItem(item)
  }

  override func cancelOperation(_ sender: Any?) {
    selection?.clear()
    window?.makeFirstResponder(nil)
  }

  /// In a long table AppKit estimates unmeasured rows from a running average; inserting a row
  /// updates that average and shifts `rect(ofRow:)` for rows above the insertion without moving
  /// their already-materialized row views.
  override func layout() {
    super.layout()
    alignRowViews()
  }

  func alignRowViews() {
    enumerateAvailableRowViews { rowView, index in
      let expected = rect(ofRow: index)
      if !Self.matches(rowView.frame, expected) { rowView.frame = expected }
    }
  }

  private static func matches(_ frame: NSRect, _ expected: NSRect) -> Bool {
    abs(frame.minX - expected.minX) <= 0.01 && abs(frame.minY - expected.minY) <= 0.01
      && abs(frame.width - expected.width) <= 0.01 && abs(frame.height - expected.height) <= 0.01
  }
}

final class NodRowCell: NSView {
  var row: String?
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

  func showMarks(_ marks: NodMarks) { text?.marks = marks }

  func showSelection(_ part: Range<Int>?) { text?.share(part) }

  /// The view goes on to show another row, where other words stand in its place.
  func forgetSelection() {
    text?.share(nil)
    text?.setSelectedRange(NSRange(location: 0, length: 0))
  }

  func look(at character: Int) { text?.look(at: character) }

  /// Two seconds, for somebody who followed a link here.
  func mark() {
    let view = NodMarkView(frame: marked)
    addSubview(view)
    NSAccessibility.post(element: self, notification: .layoutChanged)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { view.removeFromSuperview() }
  }

  private var marked: NSRect {
    NSRect(
      x: leading - 8, y: gap - 4, width: contentWidth + 16, height: max(bounds.height - gap, 0) + 8)
  }

  func showText(_ string: NSAttributedString, links: NodLinkHandler) {
    let view =
      text
      ?? {
        let view = NodTextView.make()
        addSubview(view)
        text = view
        return view
      }()
    view.links = links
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

private final class NodMarkView: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NodInk.selected.withAlphaComponent(0.45).cgColor
    layer?.cornerRadius = NodTokens.Radius.panel
  }

  required init?(coder: NSCoder) { nil }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
