import AppKit

/// A table out of a reply, with what drawing it needs already decided.
struct NodTable: Equatable {
  struct Column: Equatable {
    var title: NSAttributedString
    var alignment: NSTextAlignment
  }

  var columns: [Column]
  var rows: [[NSAttributedString]]
  var isOpen = false

  /// More rows than this and only the first few are shown.
  static let foldAbove = 12
  static let foldedRows = 8

  /// Tells it from the other tables of an answer.
  var name: String {
    let titles = columns.map { plain($0.title) }.filter { !$0.isEmpty }
    return titles.isEmpty ? "\(rows.count) rows" : titles.prefix(3).joined(separator: ", ")
  }

  // MARK: Copying

  private func plain(_ text: NSAttributedString) -> String {
    text.nodPlainText.replacingOccurrences(of: "\u{2028}", with: "\n")
  }

  /// `isPlain` leaves out the marks of links, weights and code in the cells.
  func markdown(isPlain: Bool = false) -> String {
    let line = { (cells: [NSAttributedString]) in
      let words = cells.map {
        isPlain ? NodCellSource.escapingBars(plain($0)) : $0.nodCellMarkdown
      }
      return "| " + words.joined(separator: " | ") + " |"
    }
    let rule = columns.map { column -> String in
      switch column.alignment {
      case .right: return "---:"
      case .center: return ":---:"
      default: return "---"
      }
    }
    return
      ([line(columns.map(\.title)), "| " + rule.joined(separator: " | ") + " |"]
      + rows.map(line)).joined(separator: "\n")
  }

  func csv() -> String {
    separated(by: ",") { text in
      guard text.contains(where: { ",\"\n".contains($0) }) else { return text }
      return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
  }

  func tabSeparated() -> String {
    separated(by: "\t") {
      $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
  }

  private func separated(by separator: String, _ escape: (String) -> String) -> String {
    ([columns.map { plain($0.title) }] + rows.map { $0.map(plain) })
      .map { $0.map(escape).joined(separator: separator) }.joined(separator: "\n")
  }

  /// The cells of a selection, as a spreadsheet takes them.
  func tabSeparated(rows rowRange: ClosedRange<Int>, columns columnRange: ClosedRange<Int>)
    -> String
  {
    rowRange.filter(rows.indices.contains).map { row in
      columnRange.filter(columns.indices.contains).map { column in
        plain(rows[row][column]).replacingOccurrences(of: "\n", with: " ")
      }.joined(separator: "\t")
    }.joined(separator: "\n")
  }

  // MARK: Sorting and finding

  static func number(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard trimmed.contains(where: \.isNumber) else { return nil }
    let bare = trimmed.filter { !",$€£%+ ".contains($0) }.replacingOccurrences(of: "−", with: "-")
    return Double(bare)
  }

  func isNumeric(_ column: Int) -> Bool {
    let values = rows.map { $0[column].string }.filter {
      !$0.trimmingCharacters(in: .whitespaces).isEmpty
    }
    return !values.isEmpty && values.allSatisfy { Self.number($0) != nil }
  }

  func sorted(by column: Int, ascending: Bool) -> NodTable {
    guard columns.indices.contains(column) else { return self }
    var table = self
    let isNumeric = isNumeric(column)
    let keyed = rows.enumerated().map { ($0.offset, plain($0.element[column]), $0.element) }
    table.rows = keyed.sorted { one, other in
      if one.1.isEmpty != other.1.isEmpty { return other.1.isEmpty }
      if isNumeric, let left = Self.number(one.1), let right = Self.number(other.1), left != right {
        return ascending ? left < right : left > right
      }
      let order = one.1.localizedStandardCompare(other.1)
      if order == .orderedSame { return one.0 < other.0 }
      return (order == .orderedAscending) == ascending
    }.map(\.2)
    return table
  }

  func matching(_ query: String) -> NodTable {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return self }
    var table = self
    table.rows = rows.filter { row in
      row.contains { $0.string.localizedCaseInsensitiveContains(query) }
    }
    return table
  }
}
