import AppKit

/// How a table's cells are placed for one width: every column's width, every row's height.
struct NodTableLayout {
  static let padX: CGFloat = 14
  static let padY: CGFloat = 9
  /// A column is never squeezed under this, unless its content is narrower still.
  static let readable: CGFloat = 96
  /// In a table that scrolls sideways a long cell wraps here.
  static let widestCell: CGFloat = 320
  static let cutAfter = 4

  private(set) var columns: [CGFloat] = []
  private(set) var header: [NodTextLayout] = []
  private(set) var headerHeight: CGFloat = 0
  private(set) var cells: [[NodTextLayout]] = []
  private(set) var heights: [CGFloat] = []
  private(set) var isWide = false

  var width: CGFloat { columns.reduce(0, +) }
  var height: CGFloat { headerHeight + heights.reduce(0, +) }

  func x(of column: Int) -> CGFloat { columns[..<column].reduce(0, +) }
  func y(of row: Int) -> CGFloat { headerHeight + heights[..<row].reduce(0, +) }

  /// The first column starts at the text's edge and the last one ends there.
  static func insets(_ column: Int, of count: Int) -> (left: CGFloat, right: CGFloat) {
    (column == 0 ? 0 : padX, column == count - 1 ? 0 : padX)
  }

  init(_ table: NodTable, width available: CGFloat, opened: Set<Int> = [], fixed: [CGFloat]? = nil)
  {
    let count = table.columns.count
    guard count > 0, available > 0 else { return }
    if let fixed, fixed.count == count {
      let scale = available / max(fixed.reduce(0, +), 1)
      columns = fixed.map { $0 * scale }
    } else {
      (columns, isWide) = Self.widths(table, available: available)
    }
    let columns = columns
    let place = { (text: NSAttributedString, column: Int, lines: Int) -> NodTextLayout in
      let insets = Self.insets(column, of: count)
      let layout = NodTextLayout(
        Self.aligned(text, table.columns[column].alignment),
        width: max(columns[column] - insets.left - insets.right, 1), lines: lines)
      return layout
    }
    header = table.columns.enumerated().map { place($0.element.title, $0.offset, 0) }
    headerHeight = Self.rowHeight(header, minimum: 20)
    cells = table.rows.enumerated().map { row, cells in
      cells.enumerated().map { column, text in
        let cell = place(text, column, opened.contains(row) ? 0 : Self.cutAfter)
        cell.cut()
        return cell
      }
    }
    heights = cells.map { Self.rowHeight($0, minimum: 20) }
  }

  private static func rowHeight(_ cells: [NodTextLayout], minimum: CGFloat) -> CGFloat {
    (cells.map(\.size.height).max() ?? minimum).rounded(.up).clamped(from: minimum) + 2 * padY + 1
  }

  private static func aligned(_ text: NSAttributedString, _ alignment: NSTextAlignment)
    -> NSAttributedString
  {
    guard text.length > 0, alignment != .left, alignment != .natural else { return text }
    let result = NSMutableAttributedString(attributedString: text)
    let whole = NSRange(location: 0, length: text.length)
    let old = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
    if let style = old?.mutableCopy() as? NSMutableParagraphStyle {
      style.alignment = alignment
      result.addAttribute(.paragraphStyle, value: style, range: whole)
    }
    if alignment == .right {
      // Even digits, so a column of numbers lines up.
      text.enumerateAttribute(.font, in: whole) { value, range, _ in
        guard let font = value as? NSFont,
          text.attribute(.nodChip, at: range.location, effectiveRange: nil) == nil,
          !font.isFixedPitch
        else { return }
        let weight: NSFont.Weight =
          font.fontDescriptor.symbolicTraits.contains(.bold) ? .semibold : .regular
        result.addAttribute(
          .font, value: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: weight),
          range: range)
      }
    }
    return result
  }

  // MARK: Widths

  /// Short columns get what they need and long ones share the rest. When even the readable
  /// least does not fit, the table keeps its own width and scrolls.
  static func widths(_ table: NodTable, available: CGFloat) -> (columns: [CGFloat], isWide: Bool) {
    let count = table.columns.count
    var least: [CGFloat] = []
    var natural: [CGFloat] = []
    // The first rows stand for the rest: a very long table is not measured twice over.
    let sample = table.rows.prefix(60)
    for column in 0..<count {
      let insets = insets(column, of: count)
      let pad = insets.left + insets.right
      let texts = [table.columns[column].title] + sample.map { $0[column] }
      let widest = texts.map { NodTextLayout($0, width: 100_000).size.width }.max() ?? 0
      let word = texts.map(longestWord).max() ?? 0
      natural.append(ceil(widest) + pad + 1)
      least.append(ceil(max(word, min(widest, readable))) + pad + 1)
    }
    let leastTotal = least.reduce(0, +)
    if leastTotal > available + 0.5 {
      return (zip(least, natural).map { max($0, min($1, widestCell)) }, count > 1)
    }
    let naturalTotal = natural.reduce(0, +)
    if naturalTotal <= available {
      // What is left over goes to every column, and most to the last, which holds the prose.
      let extra = available - naturalTotal
      let weights = natural.enumerated().map {
        $0.offset == count - 1 ? $0.element * 1.6 : $0.element
      }
      let total = max(weights.reduce(0, +), 1)
      return (zip(natural, weights).map { $0 + extra * $1 / total }, false)
    }
    let room = available - leastTotal
    let wanted = zip(natural, least).map { $0 - $1 }
    let total = max(wanted.reduce(0, +), 1)
    return (zip(least, wanted).map { $0 + room * $1 / total }, false)
  }

  private static func longestWord(_ text: NSAttributedString) -> CGFloat {
    guard text.length > 0 else { return 0 }
    var widest: CGFloat = 0
    let string = text.string as NSString
    text.enumerateAttribute(.nodChip, in: NSRange(location: 0, length: text.length)) {
      chip, range, _ in
      if chip != nil, range.length <= NodLayoutManager.shortChip {
        widest = max(widest, text.attributedSubstring(from: range).size().width)
        return
      }
      string.enumerateSubstrings(in: range, options: .byWords) { _, _, enclosing, _ in
        widest = max(widest, text.attributedSubstring(from: enclosing).size().width)
      }
    }
    return min(widest, widestCell)
  }

  // MARK: Finding

  /// Columns whose text goes past `end`, a partly shown one included.
  func hiddenColumns(after end: CGFloat) -> Int {
    columns.indices.count {
      x(of: $0) + columns[$0] - Self.insets($0, of: columns.count).right > end + 0.5
    }
  }

  func row(at y: CGFloat) -> Int? {
    var top = headerHeight
    for (index, height) in heights.enumerated() {
      if y >= top, y < top + height { return index }
      top += height
    }
    return nil
  }

  func column(at x: CGFloat) -> Int? {
    var left: CGFloat = 0
    for (index, width) in columns.enumerated() {
      if x >= left, x < left + width { return index }
      left += width
    }
    return nil
  }
}

extension CGFloat {
  fileprivate func clamped(from minimum: CGFloat) -> CGFloat { Swift.max(self, minimum) }
}

extension NSFont {
  fileprivate var isFixedPitch: Bool { fontDescriptor.symbolicTraits.contains(.monoSpace) }
}
