import AppKit

/// One copy in every form that something may ask the clipboard for.
struct NodCopy {
  /// For text fields, terminals and agents.
  var text: String
  var html: String?
  var rtf: Data?

  init(_ text: String) { self.text = text }

  /// A whole message, whose tables stay tables.
  init(_ source: String, _ markdown: NodMarkdown, keepsLineBreaks: Bool = false) {
    text = source
    html = NodMarkdownHTML.make(source, keepsLineBreaks: keepsLineBreaks)
    rtf = markdown.plainRichText.nodRTF
  }

  init(_ table: NodTable) {
    text = table.markdown()
    html = NodMarkdownHTML.make(text)
    rtf = table.richText.nodRTF
  }

  /// Cells a person selected. All of them are the table; fewer are what a spreadsheet takes.
  init(
    _ table: NodTable, rows: ClosedRange<Int>, columns: ClosedRange<Int>
  ) {
    let cells = table.cells(rows: rows, columns: columns)
    if cells.rows.count == table.rows.count, cells.columns.count == table.columns.count {
      self.init(table)
      return
    }
    self.init(table.tabSeparated(rows: rows, columns: columns))
    guard cells.rows.count * cells.columns.count > 1 else { return }
    html = NodMarkdownHTML.make(cells.markdown())
    rtf = cells.richText.nodRTF
  }

  func write(to board: NSPasteboard) {
    board.clearContents()
    if let html { board.setString(html, forType: .html) }
    if let rtf { board.setData(rtf, forType: .rtf) }
    board.setString(text, forType: .string)
  }
}

@MainActor
enum NodClipboard {
  /// Tests put one of their own here.
  static var board = NSPasteboard.general

  static func copy(_ text: String) { copy(NodCopy(text)) }
  static func copy(_ copy: NodCopy) { copy.write(to: board) }
}

extension NSAttributedString {
  var nodRTF: Data? { rtf(from: NSRange(location: 0, length: length), documentAttributes: [:]) }

  /// Without the chat's colours, which would be light text on somebody else's white page.
  fileprivate var nodUncoloured: NSMutableAttributedString {
    let result = NSMutableAttributedString(attributedString: self)
    let whole = NSRange(location: 0, length: result.length)
    result.removeAttribute(.foregroundColor, range: whole)
    result.removeAttribute(.backgroundColor, range: whole)
    result.mutableString.replaceOccurrences(of: "\u{2028}", with: "\n", range: whole)
    return result
  }

  /// A selection as Markdown. Within one paragraph it is only the words, so a command copied
  /// out of a sentence runs in a terminal.
  func nodCopiedMarkdown(_ range: NSRange) -> String {
    guard (string as NSString).substring(with: range).contains("\n") else {
      return nodCopied(range).string
    }
    let result = NSMutableAttributedString(attributedString: attributedSubstring(from: range))
    var inserts: [(at: Int, text: String)] = []
    let whole = NSRange(location: 0, length: result.length)
    result.enumerateAttribute(.nodChip, in: whole) { value, piece, _ in
      guard let code = value as? String else { return }
      var chip = NSRange()
      _ = attribute(
        .nodChip, at: range.location + piece.location, longestEffectiveRange: &chip,
        in: NSRange(location: 0, length: length))
      guard chip == NSRange(location: range.location + piece.location, length: piece.length)
      else { return }
      result.addAttribute(.nodCopyAs, value: NodCellSource.code(code), range: piece)
    }
    let source = self.string as NSString
    result.mutableString.enumerateSubstrings(
      in: whole, options: [.byParagraphs, .substringNotRequired]
    ) { _, piece, _, _ in
      let start = range.location + piece.location
      guard piece.length > 0, start == 0 || source.character(at: start - 1) == 10,
        let level = result.attribute(.nodHeadingLevel, at: piece.location, effectiveRange: nil)
          as? Int
      else { return }
      inserts.append((piece.location, String(repeating: "#", count: level) + " "))
    }
    for insert in inserts.reversed() {
      result.insert(NSAttributedString(string: insert.text), at: insert.at)
    }
    return result.nodPlainText.replacingOccurrences(of: "\u{2028}", with: "\n")
  }
}

extension NodMarkdown {
  /// The words with their weights and sizes, and tables as tables.
  var plainRichText: NSAttributedString {
    let all = NSMutableAttributedString()
    for block in blocks {
      if all.length > 0 { all.append(NSAttributedString(string: "\n\n")) }
      switch block.content {
      case .prose(let text): all.append(text.nodUncoloured)
      case .code(let code): all.append(code.text.nodUncoloured)
      case .table(let table): all.append(table.richText)
      case .images, .rule: all.append(NSAttributedString(string: Self.words(block.content)))
      }
    }
    return all
  }

  /// The words alone, with the tables and lists as Markdown.
  var plainText: String {
    blocks.map { Self.words($0.content) }.joined(separator: "\n\n")
  }

  private static func words(_ content: Content) -> String {
    switch content {
    case .prose(let text): text.nodPlainText.replacingOccurrences(of: "\u{2028}", with: "\n")
    case .code(let code): code.source
    case .table(let table): table.markdown(isPlain: true)
    case .images(let images):
      images.map { $0.alt.isEmpty ? $0.name : $0.alt }.joined(separator: "\n")
    case .rule: "———"
    }
  }
}

extension NodTable {
  /// Some of the cells, under an empty header.
  func cells(rows rowRange: ClosedRange<Int>, columns columnRange: ClosedRange<Int>) -> NodTable {
    let kept = columnRange.filter(columns.indices.contains)
    return NodTable(
      columns: kept.map { Column(title: NSAttributedString(), alignment: columns[$0].alignment) },
      rows: rowRange.filter(rows.indices.contains).map { row in kept.map { rows[row][$0] } })
  }

  /// A table as a document holds it, ending its last row.
  var richText: NSAttributedString {
    let grid = NSTextTable()
    grid.numberOfColumns = columns.count
    grid.collapsesBorders = true
    let titles = columns.map(\.title)
    let result = NSMutableAttributedString()
    for (row, cells) in ((titles.allSatisfy { $0.length == 0 } ? [] : [titles]) + rows).enumerated()
    {
      for (column, cell) in cells.enumerated() {
        let block = NSTextTableBlock(
          table: grid, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        block.setWidth(1, type: .absoluteValueType, for: .border)
        block.setWidth(4, type: .absoluteValueType, for: .padding)
        block.setBorderColor(.gray)
        let paragraph = NSMutableParagraphStyle()
        paragraph.textBlocks = [block]
        paragraph.alignment = columns[column].alignment
        let words = cell.nodCopied(NSRange(location: 0, length: cell.length)).nodUncoloured
        words.append(NSAttributedString(string: "\n"))
        words.addAttribute(
          .paragraphStyle, value: paragraph, range: NSRange(location: 0, length: words.length))
        result.append(words)
      }
    }
    return result
  }
}
