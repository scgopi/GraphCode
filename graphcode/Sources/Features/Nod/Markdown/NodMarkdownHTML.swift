import Foundation

/// Markdown as the HTML that documents, mail and spreadsheets take from the clipboard.
struct NodMarkdownHTML {
  private typealias Run = AttributedString.Runs.Run
  private typealias Intent = PresentationIntent.IntentType

  private struct Table {
    var id: Int
    var alignments: [String]
    var rows: [Int: [Int: String]] = [:]
  }

  private var html = ""
  private var open: [(id: Int, close: String)] = []
  private var paragraphID: Int?
  /// The list items that have their first line, and stand their others apart.
  private var begunItems: Set<Int> = []
  private var table: Table?

  static func make(_ text: String, keepsLineBreaks: Bool = false) -> String? {
    let source = NodMarkdownSource.prepare(text, keepsLineBreaks: keepsLineBreaks)
    guard
      let parsed = try? AttributedString(
        markdown: source,
        options: .init(
          allowsExtendedAttributes: false, interpretedSyntax: .full,
          failurePolicy: .returnPartiallyParsedIfPossible))
    else { return nil }
    var writer = NodMarkdownHTML()
    for run in parsed.runs { writer.add(String(parsed[run.range].characters), run) }
    writer.closeTable()
    writer.close(to: 0)
    // Without it the bytes are read as Latin 1.
    return "<meta charset=\"utf-8\">" + writer.html
  }

  static func escaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
  }

  // MARK: Blocks

  private mutating func add(_ text: String, _ run: Run) {
    let intents = run.presentationIntent?.components ?? []
    if let index = intents.firstIndex(where: { if case .table = $0.kind { true } else { false } }) {
      addCell(text, run, intents, tableAt: index)
      return
    }
    closeTable()
    guard let first = intents.first else {
      close(to: 0)
      let words = NodMarkdownBuilder.words(ofHTML: text)
      if !words.isEmpty {
        html += "<p>\(Self.escaped(words).replacingOccurrences(of: "\n", with: "<br>"))</p>"
      }
      return
    }
    if case .thematicBreak = first.kind {
      enter(Array(intents.dropFirst()))
      html += "<hr>"
      return
    }
    if case .codeBlock = first.kind {
      enter(Array(intents.dropFirst()))
      html +=
        "<pre><code>\(Self.escaped(text.hasSuffix("\n") ? String(text.dropLast()) : text))</code></pre>"
      return
    }
    let begins = paragraphID != first.identity
    paragraphID = first.identity
    enter(intents)
    var words = inline(text, run, lineBreak: "<br>")
    if begins, intents.contains(where: { if case .listItem = $0.kind { true } else { false } }) {
      if words.lowercased().hasPrefix("[x] ") { words = "☑ " + words.dropFirst(4) }
      if words.hasPrefix("[ ] ") { words = "☐ " + words.dropFirst(4) }
    }
    html += words
  }

  /// Closes what these blocks are not in, and opens what they are.
  private mutating func enter(_ intents: [Intent]) {
    let wanted = Array(intents.reversed())
    let same = zip(open, wanted).prefix { $0.id == $1.identity }.count
    close(to: same)
    for (index, intent) in wanted.enumerated().dropFirst(same) {
      let (start, end) = tags(intent, in: index > 0 ? wanted[index - 1] : nil)
      html += start
      open.append((intent.identity, end))
    }
  }

  private mutating func close(to count: Int) {
    while open.count > count { html += open.removeLast().close }
  }

  private mutating func tags(_ intent: Intent, in parent: Intent?) -> (String, String) {
    switch intent.kind {
    case .header(let level): return ("<h\(level)>", "</h\(level)>")
    case .orderedList: return ("<ol>", "</ol>")
    case .unorderedList: return ("<ul>", "</ul>")
    case .blockQuote: return ("<blockquote>", "</blockquote>")
    case .listItem(let ordinal):
      if case .orderedList = parent?.kind { return ("<li value=\"\(ordinal)\">", "</li>") }
      return ("<li>", "</li>")
    case .paragraph:
      if case .listItem = parent?.kind, let parent,
        begunItems.insert(parent.identity).inserted
      {
        return ("", "")
      }
      return ("<p>", "</p>")
    default: return ("", "")
    }
  }

  // MARK: Tables

  private mutating func addCell(_ text: String, _ run: Run, _ intents: [Intent], tableAt index: Int)
  {
    if table?.id != intents[index].identity {
      closeTable()
      enter(Array(intents[(index + 1)...]))
      guard case .table(let columns) = intents[index].kind else { return }
      table = Table(
        id: intents[index].identity,
        alignments: columns.map {
          $0.alignment == .right ? "right" : $0.alignment == .center ? "center" : "left"
        })
    }
    var row = 0
    var column = 0
    for intent in intents[..<index] {
      if case .tableCell(let place) = intent.kind { column = place }
      if case .tableRow(let place) = intent.kind { row = place }
    }
    // A spreadsheet starts a new row at any other line break.
    let words = inline(text, run, lineBreak: "<br style=\"mso-data-placement:same-cell\">")
    table?.rows[row, default: [:]][column, default: ""] += words
  }

  private mutating func closeTable() {
    guard let table else { return }
    self.table = nil
    paragraphID = nil
    html +=
      "<table border=\"1\" cellspacing=\"0\" cellpadding=\"4\" style=\"border-collapse:collapse\">"
    let last = table.rows.keys.max() ?? 0
    for row in 0...last {
      let cells = table.rows[row] ?? [:]
      // Cells copied without their header have an empty one, as Markdown has no other way.
      if row == 0, cells.values.allSatisfy(\.isEmpty) { continue }
      let tag = row == 0 ? "th" : "td"
      html += "<tr>"
      for (column, alignment) in table.alignments.enumerated() {
        html +=
          "<\(tag) align=\"\(alignment)\">\(cells[column] ?? "")</\(tag)>"
      }
      html += "</tr>"
    }
    html += "</table>"
  }

  // MARK: Inline

  private func inline(_ text: String, _ run: Run, lineBreak: String) -> String {
    let intent = run.inlinePresentationIntent ?? []
    if intent.contains(.softBreak) { return " " }
    if intent.contains(.lineBreak) { return lineBreak }
    if intent.contains(.inlineHTML) {
      switch NodMarkdownBuilder.meaning(ofTag: text) {
      case .lineBreak: return lineBreak
      case .nothing: return ""
      case .words: break
      }
    }
    var text = text
    if let image = run.imageURL, text == "\u{FFFC}" || text.isEmpty {
      text = image.lastPathComponent
    }
    var html = Self.escaped(text)
    if intent.contains(.code) { html = "<code>\(html)</code>" }
    if intent.contains(.strikethrough) { html = "<s>\(html)</s>" }
    if intent.contains(.emphasized) { html = "<i>\(html)</i>" }
    if intent.contains(.stronglyEmphasized) { html = "<b>\(html)</b>" }
    if let address = run.link?.relativeString ?? run.imageURL?.relativeString {
      switch NodLink(address) {
      case .web, .mail, .app: html = "<a href=\"\(Self.escaped(address))\">\(html)</a>"
      default: break
      }
    }
    return html
  }
}
