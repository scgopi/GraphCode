import CoreGraphics
import Foundation
import GraphcodeKit

/// Where one graph's cards go: the column says how far a loop sits from a beginning, the
/// row says which chain it belongs to.
///
/// Lifted out of the Graph view's lane layout so a folder's own canvas can be placed by the
/// same rules. The two used to disagree about what a graph looks like — the Graph view read
/// the edges and laid chains out left-to-right off a column of beginnings, while a project's
/// canvas handed out grid slots in whatever order nodes arrived from the daemon and never
/// looked at an edge at all. The same three loops therefore read as a chain in one view and
/// as a scatter in the other, with the hand-offs between them running behind the cards.
/// There is one answer to "where does this card go" now, and both canvases ask it.
///
/// Positions are *derived*, never accumulated. Recomputing from the graph is cheaper than
/// reconciling a stored table against the next broadcast, and it is the whole point: a new
/// edge has to re-flow the cards it now relates, which a table of slots handed out at
/// arrival time can never do.
struct LaneLayout: Equatable {
  /// One card's place in the lane, before it becomes a point.
  struct Slot: Hashable {
    /// How many hand-offs from a beginning this loop sits — its level. A loop nothing
    /// hands off to is at level 0, wired or loose.
    let column: Int
    let row: Int
    /// Which column of the loose block the card wrapped into. Only loose loops wrap: a
    /// level is one column, however many rows it holds, so the x axis always reads as
    /// how far from a beginning a loop sits.
    var subColumn = 0
    /// A loop with no edge in either direction has no level to be at. It goes in the
    /// block below the chains, wrapped by the same rule but measured from the lane's own
    /// left edge — never *between* two levels, where the hand-offs crossing from one to
    /// the next would run over it.
    var isLoose = false
  }

  enum Metrics {
    static let card = LoopCardView.Metrics.size
    /// Between two cards on the same depth — the loose grid's pitch.
    static let columnGap: CGFloat = 40
    /// Between one depth and the next, and much wider than `columnGap` on purpose: with
    /// both the same, a lane of packed loose loops and a chain three hand-offs long are
    /// the same picture, and the x axis stops meaning "how far from a beginning". Width
    /// is the cheap axis — the graph is read on a landscape monitor, and a lane that runs
    /// wide is one that never ran tall.
    static let depthGap: CGFloat = 140
    /// The gap *after* a depth that holds more than one row. A level with several chains
    /// leaving it fans several hand-offs into the next one, and they all cross the same
    /// gap: at the ordinary width those curves bunch into a braid you cannot follow a
    /// single strand of.
    static let busyDepthGap: CGFloat = 230
    static let rowGap: CGFloat = 24
    /// The fewest levels a lane's band is drawn wide enough for, so a folder of short
    /// chains still lines up with its neighbours. A deeper chain widens the band; it
    /// never folds back into a level it is not at.
    static let columns = 4
    /// The fewest rows a lane ever packs to, however small the pane. Below this the grid
    /// is wider than it is tall for no gain — the cards start running off the side
    /// instead of the bottom.
    static let minimumRowBudget = 3
    /// The most columns the loose block spreads into.
    static let maximumColumnsPerLevel = 8
    /// The most rows the loose block stacks before it wraps into the column beside it.
    /// The pane's own budget can lower this on a short window; nothing raises it.
    static let maximumRowsPerLevel = 5

    /// How many rows fit in `height` points of pane, at the scale a canvas settles at
    /// when it opens (`CanvasTransform.defaultFitFloor`) and after the lane's own
    /// furniture — caption, padding, the rail's top margin — has taken its share.
    ///
    /// This is what makes the wrap dynamic: the budget is what the pane can actually
    /// show, not a number picked once. A taller display packs fewer, wider columns; a
    /// short window spreads the same loops further across.
    static func rowBudget(forHeight height: CGFloat) -> Int {
      let furniture = laneTop + CanvasBand.captionHeight + CanvasBand.padding * 2
      let usable = height / CanvasTransform.defaultFitFloor - furniture
      return max(minimumRowBudget, Int(usable / rowHeight))
    }

    /// The budget when no pane has been measured yet — what the main display could show.
    /// The graph is opened on a monitor whether or not a `GeometryReader` has run.
    static var displayRowBudget: Int {
      let height = CGDisplayBounds(CGMainDisplayID()).height
      return rowBudget(forHeight: height > 0 ? height : 900)
    }

    static let columnWidth = card.width + columnGap
    static let depthWidth = card.width + depthGap
    static let rowHeight = card.height + rowGap
    /// Where a lane's band begins. On the Graph view that leaves the start node its own
    /// 60pt column plus a gap; a project's canvas has no start node, but it keeps the
    /// margin so a band drawn around its cards lands exactly where a lane's band does.
    static let bandX: CGFloat = 80
    /// Clear of the attention rail, which floats over both canvases' top-left corner.
    static let laneTop: CGFloat = 62
    static let bandWidth = bandWidth(contentWidth: CGFloat(columns - 1) * depthWidth + card.width)

    /// A band around a lane whose cards span `contentWidth`, leading edge to trailing
    /// edge. Taken from the lane rather than from a column count: a lane of packed loose
    /// loops and a lane of chains are different widths for the same number of cards.
    static func bandWidth(contentWidth: CGFloat) -> CGFloat {
      CanvasBand.padding * 2 + CanvasBand.originLane + max(contentWidth, card.width)
    }
    /// The first card's centre, inside the band and clear of the origin lane.
    static let firstLoopX =
      bandX + CanvasBand.padding + CanvasBand.originLane + card.width / 2
    static let firstRowInset = CanvasBand.captionHeight + CanvasBand.padding + card.height / 2
    /// The first card's centre on a canvas showing exactly one graph. The Graph view
    /// stacks several, so it offsets each lane's own top instead — see `GraphOverview`.
    static let origin = CGPoint(x: firstLoopX, y: laneTop + firstRowInset)
  }

  /// Which column and row each node landed in.
  private(set) var slots: [UUID: Slot] = [:]
  /// Each node's card centre, in canvas coordinates.
  private(set) var positions: [UUID: CGPoint] = [:]
  /// How many rows the lane used — never zero, so a band around an empty graph is still
  /// one row tall rather than a caption-height sliver.
  private(set) var rowCount = 1
  /// Where each level's cards start, as an offset from the lane's first card — index by
  /// a slot's column. Not a single pitch: a level is as wide as the columns it wrapped
  /// into, and one holding several rows earns a wider gap after it than one holding a
  /// single hand-off (`Metrics.busyDepthGap`).
  private(set) var depthOffsets: [CGFloat] = [0]
  /// How wide the lane came out, from the first card's leading edge to the last one's
  /// trailing edge — a band has to be drawn around it, and a lane whose levels wrapped is
  /// wider than the levels alone say.
  private(set) var contentWidth = Metrics.card.width

  /// - Parameters:
  ///   - roles: passed in rather than resolved here because both callers already have
  ///     them for their cards, and `CardEntryRole.roles(in:)` walks the whole edge list.
  ///   - rowHeight: the Graph view's pitch unless the caller needs a taller one — see
  ///     `rowHeight(for:)`.
  ///   - order: the sidebar's arrangement of these loops (`sidebarNodeOrder`). Every
  ///     choice the layout makes about what comes first — which beginning, which child of
  ///     a parent, which loose loop — follows it, so the canvas reads top to bottom in the
  ///     order the sidebar lists. Empty means the graph's own order.
  init(
    graph: LoopGraph, roles: [UUID: CardEntryRole], origin: CGPoint = Metrics.origin,
    rowHeight: CGFloat = Metrics.rowHeight, rowBudget: Int = Metrics.displayRowBudget,
    order: [UUID] = []
  ) {
    // Everything nothing hands off to goes in level 0, and each chain flows right into the
    // next level. A level is exactly one column and grows down: wrapping a busy level
    // sideways put its overflow where the next level should be, and the canvas stopped
    // reading as depth from left to right.
    //
    // Rows are a tidy tree: the loops at the end of each chain take one row each, in
    // order, and every parent sits at the vertical middle of the loops it hands off to.
    // A fan then opens evenly about the card it leaves, and a 1:1 hand-off stays level
    // with its parent. A loop with several parents is placed under the first that reaches
    // it; the others' hand-offs are drawn to it where it is.
    //
    // Filling rows left-to-right put all four rootless cards of a real graph side by side,
    // which hid the origin's fan behind them — cards draw over the lines, so the connectors
    // showed only in the gaps and read as one card chained to the next. A column of
    // beginnings is also how the graph reads: down the left is where work starts, across is
    // where it goes.
    let hangsOffOrigin: (LoopNode) -> Bool = {
      roles[$0.id] == .entry || roles[$0.id] == .unwired
    }
    let wired = Set(graph.edges.flatMap { [$0.from, $0.to] })
    // The sidebar's order, with anything it does not list (a loop that arrived since)
    // after everything it does, in graph order. Packing for space never reorders: a card
    // that moved because a neighbour's fan-out was wide is a canvas that disagrees with
    // the list beside it about which loop comes next.
    let rank = Self.rank(order: order, in: graph)
    let ranked: (LoopNode, LoopNode) -> Bool = {
      rank[$0.id, default: .max] < rank[$1.id, default: .max]
    }
    let nodes = graph.nodes.sorted(by: ranked)
    let starts = nodes.filter(hangsOffOrigin)
    let depths = Self.depths(in: graph, from: starts.map(\.id))

    var placed: [UUID: Slot] = [:]
    var centres: [UUID: CGFloat] = [:]
    var nextLeafRow: CGFloat = 0

    func place(_ node: LoopNode) {
      let column = depths[node.id] ?? 0
      placed[node.id] = Slot(column: column, row: 0)
      let children = graph.edges.filter { $0.from == node.id }
        .compactMap { graph.nodes[id: $0.to] }
        .sorted(by: ranked)
      var childRows: [CGFloat] = []
      for next in children where placed[next.id] == nil {
        place(next)
        if let row = centres[next.id] { childRows.append(row) }
      }
      let row: CGFloat
      if let first = childRows.first, let last = childRows.last {
        row = (first + last) / 2
      } else {
        row = nextLeafRow
        nextLeafRow += 1
      }
      centres[node.id] = row
      placed[node.id] = Slot(column: column, row: Int(row.rounded(.down)))
    }

    for node in starts where wired.contains(node.id) && placed[node.id] == nil { place(node) }
    // Whatever a walk from a beginning never reached: a closed cycle, which has none.
    for node in nodes where placed[node.id] == nil && wired.contains(node.id) { place(node) }

    let rows = Self.rowsPerLevel(within: rowBudget)
    var wrapped = placed

    // Everything left has no edge in either direction, so it has no level to be at and no
    // chain to be read along: its own block below the chains, wrapped by the same rule.
    let chainRows = Int(nextLeafRow)
    for (index, node) in nodes.filter({ !wired.contains($0.id) }).enumerated() {
      let slot = Slot(
        column: 0, row: chainRows + index % rows,
        subColumn: min(index / rows, Metrics.maximumColumnsPerLevel - 1), isLoose: true)
      wrapped[node.id] = slot
      centres[node.id] = CGFloat(slot.row)
    }

    slots = wrapped
    depthOffsets = Self.depthOffsets(for: slots)
    var positions: [UUID: CGPoint] = [:]
    for (id, slot) in slots {
      positions[id] = CGPoint(
        x: x(of: slot, from: origin),
        y: origin.y + (centres[id] ?? CGFloat(slot.row)) * rowHeight)
    }
    self.positions = positions
    rowCount = max(slots.values.map(\.row).max().map { $0 + 1 } ?? 1, 1)
    contentWidth = (slots.values.map { x(of: $0, from: .zero) }.max() ?? 0) + Metrics.card.width
  }

  /// How many rows the loose block stacks before it wraps: the pane's own budget, never
  /// more than `Metrics.maximumRowsPerLevel`.
  static func rowsPerLevel(within rowBudget: Int) -> Int {
    max(1, min(rowBudget, Metrics.maximumRowsPerLevel))
  }

  /// Each loop's position in `order`, then everything `order` does not mention in the
  /// graph's own order after it.
  private static func rank(order: [UUID], in graph: LoopGraph) -> [UUID: Int] {
    var rank: [UUID: Int] = [:]
    for id in order where graph.nodes[id: id] != nil && rank[id] == nil {
      rank[id] = rank.count
    }
    for node in graph.nodes where rank[node.id] == nil {
      rank[node.id] = rank.count
    }
    return rank
  }

  /// A card's centre x: where its level starts, or its column of the loose block. Levels
  /// are a table rather than a multiplication because the gap after one depends on how
  /// many rows it holds — see `Metrics.busyDepthGap`.
  func x(of slot: Slot, from origin: CGPoint) -> CGFloat {
    guard !slot.isLoose else { return origin.x + CGFloat(slot.subColumn) * Metrics.columnWidth }
    let depth = max(min(slot.column, depthOffsets.count - 1), 0)
    return origin.x + depthOffsets[depth]
  }

  /// One offset per level, each a card's width past the level before it plus a gap that
  /// widens when that level holds more than one row.
  private static func depthOffsets(for placed: [UUID: Slot]) -> [CGFloat] {
    let levels = Dictionary(grouping: placed.values.filter { !$0.isLoose }, by: \.column)
    let deepest = levels.keys.max() ?? 0
    var offsets: [CGFloat] = [0]
    for depth in stride(from: 1, through: max(deepest, Metrics.columns - 1), by: 1) {
      let previous = levels[depth - 1] ?? []
      let gap = previous.count > 1 ? Metrics.busyDepthGap : Metrics.depthGap
      offsets.append(offsets[depth - 1] + Metrics.card.width + gap)
    }
    return offsets
  }

  /// Every card one canvas can show: this graph's own loops, plus the insides of every
  /// composite on it.
  ///
  /// Drilling into a composite swaps the canvas over to its sub-graph (see
  /// `ProjectFeature.State.canvasGraph`), and those loops need somewhere to be too — a
  /// missing position draws every card of a drilled-in canvas at the same unplaced point.
  /// Node ids are unique across the whole tree, so one flat table serves every level; the
  /// levels are laid out over each other on purpose, since exactly one of them is ever on
  /// screen.
  static func positions(
    forCanvas graph: LoopGraph, rowBudget: Int = Metrics.displayRowBudget, order: [UUID] = []
  ) -> [UUID: CGPoint] {
    var placed = LaneLayout(
      graph: graph, roles: CardEntryRole.roles(in: graph), rowHeight: rowHeight(for: graph),
      rowBudget: rowBudget, order: order
    ).positions
    for node in graph.nodes {
      guard let subGraph = node.subGraph else { continue }
      placed.merge(positions(forCanvas: subGraph, rowBudget: rowBudget)) { current, _ in current }
    }
    return placed
  }

  /// The row pitch a canvas needs: the Graph view's own, unless a composite here is drawn
  /// open. A folder's canvas hangs a composite's insides below its card (`SubGraphLayout`),
  /// and those chips need more room under a card than the Graph view — which expands
  /// nothing — leaves between rows. Taller uniformly rather than only under the composites,
  /// because rows of two different heights is exactly the raggedness this layout is for.
  static func rowHeight(for graph: LoopGraph) -> CGFloat {
    let expandsSomething = graph.nodes.contains { $0.subGraph?.nodes.isEmpty == false }
    return expandsSomething ? max(Metrics.rowHeight, SubGraphLayout.rowPitch) : Metrics.rowHeight
  }

  /// How many hand-offs from a beginning each loop sits — its column.
  ///
  /// Capped by the walk itself rather than by a visited set: a cycle would otherwise raise
  /// its own depth forever, and no loop can sit more hand-offs out than there are loops.
  private static func depths(in graph: LoopGraph, from starts: [UUID]) -> [UUID: Int] {
    var depths = Dictionary(uniqueKeysWithValues: starts.map { ($0, 0) })
    var frontier = starts
    while let current = frontier.popLast() {
      let next = (depths[current] ?? 0) + 1
      guard next < graph.nodes.count else { continue }
      for edge in graph.edges where edge.from == current {
        guard (depths[edge.to] ?? -1) < next else { continue }
        depths[edge.to] = next
        frontier.append(edge.to)
      }
    }
    return depths
  }
}
