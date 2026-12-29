import AppKit
import GraphcodeKit
import Testing

@testable import graphcode

/// What a copy out of Nod puts on a clipboard, by type. Never the person's own clipboard.
@Suite @MainActor
struct NodCopyTests {
  private static let answer = """
    ## Plans

    Some `code` and **weight**.

    | Plan | Limit | See |
    |:---|---:|---|
    | **Free** | 10 | [prices](https://x.app/a?b=1&c=2) |
    | `a\\|b` | 200 | one<br>two |
    | snake_case <T> |  | ~~old~~ *new* |

    - first
    - second
    """

  private func markdown(_ text: String) -> NodMarkdown {
    NodMarkdown(text, style: NodMarkdownStyle())
  }

  private func table(_ text: String = answer) throws -> NodTable {
    try #require(
      markdown(text).blocks.lazy.compactMap {
        if case .table(let table) = $0.content { return table } else { return nil }
      }.first)
  }

  private func withBoard(_ body: (NSPasteboard) throws -> Void) rethrows {
    let board = NSPasteboard(name: .init("nod-copy-\(Foundation.UUID().uuidString)"))
    defer { board.releaseGlobally() }
    try body(board)
  }

  /// Rows and columns that the rich text holds, with the words of each cell.
  private func cells(rtf data: Data?) throws -> [[String]] {
    let text = try NSAttributedString(
      data: try #require(data), options: [.documentType: NSAttributedString.DocumentType.rtf],
      documentAttributes: nil)
    var cells: [[String]] = []
    text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) {
      value, range, _ in
      guard let block = (value as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock
      else { return }
      while cells.count <= block.startingRow { cells.append([]) }
      while cells[block.startingRow].count <= block.startingColumn {
        cells[block.startingRow].append("")
      }
      cells[block.startingRow][block.startingColumn] += text.attributedSubstring(from: range).string
        .trimmingCharacters(in: .newlines)
    }
    return cells
  }

  private func cells(html: String) throws -> [[String]] {
    let start = try #require(html.range(of: "<table"))
    let end = try #require(html.range(of: "</table>"))
    let document = try XMLDocument(
      xmlString: html[start.lowerBound..<end.upperBound]
        .replacingOccurrences(
          of: "<br style=\"mso-data-placement:same-cell\">", with: "<br/>"))
    return try document.nodes(forXPath: "//tr").map { row in
      try row.nodes(forXPath: "td|th").map { $0.stringValue ?? "" }
    }
  }

  @Test
  func aMessageIsCopiedWithItsTableInEveryForm() throws {
    try withBoard { board in
      NodCopy(Self.answer, markdown(Self.answer)).write(to: board)
      #expect(board.string(forType: .string) == Self.answer)

      let html = try #require(board.string(forType: .html))
      let expected = [
        ["Plan", "Limit", "See"], ["Free", "10", "prices"], ["a|b", "200", "onetwo"],
        // `XMLDocument` drops the space between two tags; the text of it is checked below.
        ["snake_case <T>", "", "oldnew"],
      ]
      try #expect(cells(html: html) == expected)
      for piece in [
        "<h2>Plans</h2>", "<code>code</code>", "<b>weight</b>", "<td align=\"right\">10</td>",
        "<b>Free</b>", "<a href=\"https://x.app/a?b=1&amp;c=2\">prices</a>",
        "<code>a|b</code>", "<s>old</s> <i>new</i>", "<ul><li>first</li><li>second</li></ul>",
      ] {
        #expect(html.contains(piece), "\(piece) is missing in \(html)")
      }

      let rich = try cells(rtf: board.data(forType: .rtf))
      #expect(rich.map(\.count) == [3, 3, 3, 3])
      #expect(rich[0] == ["Plan", "Limit", "See"])
      #expect(rich[1] == ["Free", "10", "prices"])
      #expect(rich[2][0] == "a|b")
    }
  }

  @Test
  func theRichTextKeepsLinksAndWeightsInCells() throws {
    let copy = NodCopy(try table())
    let text = try NSAttributedString(
      data: try #require(copy.rtf), options: [.documentType: NSAttributedString.DocumentType.rtf],
      documentAttributes: nil)
    let words = text.string as NSString
    let link = text.attribute(.link, at: words.range(of: "prices").location, effectiveRange: nil)
    #expect((link as? URL)?.absoluteString == "https://x.app/a?b=1&c=2")
    let font =
      text.attribute(.font, at: words.range(of: "Free").location, effectiveRange: nil) as? NSFont
    #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
  }

  @Test
  func aTableAsMarkdownReadsBackAsTheSameTable() throws {
    let table = try table()
    let text = table.markdown()
    #expect(
      text == """
        | Plan | Limit | See |
        | --- | ---: | --- |
        | **Free** | 10 | [prices](https://x.app/a?b=1&c=2) |
        | `a\\|b` | 200 | one<br>two |
        | snake_case \\<T> |  | ~~old~~ *new* |
        """)
    try #expect(self.table(text).markdown() == text)
  }

  @Test(arguments: [
    "**see** [**x**](https://a.b/c) now", "[a \\| b](https://a.b/c%7Cd)", "https://a.b/c",
    "``a`b``", "2 * 3 * 4", "a_b_c", "\\*not\\* \\_this\\_", "***both*** ~~gone~~",
    "**a `b` c**", "\\[x\\](y)", "C:\\\\dir", "x<br><br>y", "a &amp;amp; b",
  ])
  func aCellKeepsItsMarks(_ cell: String) throws {
    let first = try table("| h | k |\n|---|---|\n| \(cell) | 1 |\n| other | 2 |")
    let again = try table(first.markdown())
    #expect(again.markdown() == first.markdown())
    #expect(NodMarkdownHTML.make(again.markdown()) == NodMarkdownHTML.make(first.markdown()))
    #expect(again.rows.map { $0.map(\.nodPlainText) } == first.rows.map { $0.map(\.nodPlainText) })
    let original = NodMarkdownHTML.make("| h | k |\n|---|---:|\n| \(cell) | 1 |\n| other | 2 |")
    #expect(NodMarkdownHTML.make(first.markdown()) == original)
  }

  @Test
  func plainTextHasTheTableAsMarkdownWithoutOtherMarks() {
    #expect(
      markdown(Self.answer).plainText == """
        Plans
        Some code and weight.

        | Plan | Limit | See |
        | --- | ---: | --- |
        | Free | 10 | prices |
        | a\\|b | 200 | one<br>two |
        | snake_case <T> |  | old new |

        - first
        - second
        """)
  }

  @Test
  func allCellsAreTheTableAndSomeAreForASpreadsheet() throws {
    let table = try table()
    try withBoard { board in
      NodCopy(table, rows: 0...2, columns: 0...2).write(to: board)
      #expect(board.string(forType: .string) == table.markdown())
      try #expect(cells(html: board.string(forType: .html) ?? "").count == 4)

      NodCopy(table, rows: 0...1, columns: 0...1).write(to: board)
      #expect(board.string(forType: .string) == "Free\t10\na|b\t200")
      try #expect(
        cells(html: board.string(forType: .html) ?? "") == [["Free", "10"], ["a|b", "200"]])
      try #expect(cells(rtf: board.data(forType: .rtf)) == [["Free", "10"], ["a|b", "200"]])

      NodCopy(table, rows: 0...0, columns: 0...0).write(to: board)
      #expect(board.string(forType: .string) == "Free")
      #expect(board.types?.contains(.html) == false, "one cell is words, and no table")
    }
  }

  @Test
  func nodsOwnBoxTakesWhatNodCopied() throws {
    let table = try table()
    try withBoard { board in
      NodCopy(table).write(to: board)
      #expect(NodPastedTable.markdown(board) == nil, "it is Markdown already, and pasted as it is")
      NodCopy(table, rows: 0...1, columns: 0...1).write(to: board)
      #expect(NodPastedTable.markdown(board) == "| Free | 10 |\n| --- | --- |\n| a\\|b | 200 |\n")
    }
  }

  @Test
  func aSelectionOfTextKeepsItsHeadingsListsAndCode() throws {
    let source = "# One\n## Two\n## Three\nRun `git status` now.\n\n- a\n- b"
    guard case .prose(let text) = markdown(source).blocks[0].content else {
      Issue.record("not prose")
      return
    }
    let view = NodTextView.make()
    view.set(text)
    try withBoard { board in
      view.setSelectedRange(NSRange(location: 0, length: text.length))
      #expect(view.writeSelection(to: board, types: [.string]))
      #expect(
        board.string(forType: .string)
          == "# One\n## Two\n## Three\nRun `git status` now.\n- a\n- b")
      #expect(board.data(forType: .rtf) != nil)

      let line = (text.string as NSString).range(of: "git status")
      view.setSelectedRange(NSRange(location: line.location - 1, length: line.length + 2))
      #expect(view.writeSelection(to: board, types: [.string]))
      #expect(board.string(forType: .string) == "git status", "a terminal would run backticks")

      let middle = NSRange(location: 1, length: 6)
      view.setSelectedRange(middle)
      #expect(view.writeSelection(to: board, types: [.string]))
      #expect(board.string(forType: .string) == "ne\n## Two")
    }
  }

  @Test
  func theHTMLHoldsNothingThatRuns() throws {
    let html = try #require(
      NodMarkdownHTML.make(
        """
        <script>alert(1)</script>

        [a](javascript:alert(1)) <img src=x onerror=alert(1)> `</code><script>`

        | <script>x</script> | b |
        |---|---|
        | [c](file:///etc/passwd) | <b onclick=x>d</b> |
        """))
    #expect(!html.contains("<script") && !html.contains("<img") && !html.contains("javascript:"))
    #expect(!html.contains("onclick") && !html.contains("file:"))
  }

  @Test
  func listsAndQuotesNestInTheHTML() {
    #expect(
      NodMarkdownHTML.make("3. a\n   - b\n\n     more\n4. [x] c\n\n> q\n\n```sh\na < b\n```\n\n---")
        == "<meta charset=\"utf-8\"><ol><li value=\"3\">a<ul><li>b<p>more</p></li></ul></li>"
        + "<li value=\"4\">☑ c</li></ol><blockquote><p>q</p></blockquote>"
        + "<pre><code>a &lt; b</code></pre><hr>")
  }
}
