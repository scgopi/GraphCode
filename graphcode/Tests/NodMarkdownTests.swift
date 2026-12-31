import AppKit
import Testing

@testable import graphcode

@Suite
struct NodMarkdownTests {
  private func parse(_ text: String, isLive: Bool = false) -> [NodMarkdown.Block] {
    NodMarkdown(text, style: NodMarkdownStyle(), isLive: isLive).blocks
  }

  private func prose(_ blocks: [NodMarkdown.Block]) -> String {
    blocks.compactMap {
      if case .prose(let text) = $0.content { return text.string } else { return nil }
    }
    .joined(separator: "\n--\n")
  }

  private func table(_ blocks: [NodMarkdown.Block]) throws -> NodTable {
    try #require(
      blocks.lazy.compactMap {
        if case .table(let table) = $0.content { return table } else { return nil }
      }.first)
  }

  private func code(_ blocks: [NodMarkdown.Block]) throws -> NodCodeBlock {
    try #require(
      blocks.lazy.compactMap {
        if case .code(let code) = $0.content { return code } else { return nil }
      }.first)
  }

  private func cells(_ table: NodTable) -> [[String]] { table.rows.map { $0.map(\.nodPlainText) } }

  @Test
  func everyElementOfTheDesignBecomesItsOwnBlockWithNoSignsLeft() {
    let blocks = parse(NodDesignFixtures.everything)
    let kinds = blocks.map { block -> String in
      switch block.content {
      case .prose: return "prose"
      case .code(let code): return code.title
      case .table(let table): return "table \(table.columns.count)x\(table.rows.count)"
      case .images: return "images"
      case .rule: return "rule"
      }
    }
    #expect(
      kinds == [
        "prose", "table 3x4", "swift", "prose", "rule", "prose", "table 3x4", "prose", "table 6x3",
        "json", "prose", "diff, NodStyle.swift",
      ])
    let text = prose(blocks)
    for sign in ["**", "~~", "`", "##", "[ ]", "[x]", "]("] {
      #expect(!text.contains(sign), "\(sign) is on screen")
    }
  }

  @Test
  func textThatFollowsTextIsOnePieceSoASelectionCanCrossIt() {
    let blocks = parse("# Title\nOne.\n\n- a\n- b\n\n> quote\n\nLast.")
    #expect(blocks.count == 1)
    #expect(blocks[0].first == .heading(1))
    #expect(blocks[0].last == .paragraph)
  }

  @Test
  func aCopyGivesMarkdownListsAndNoDrawingCharacters() {
    let blocks = parse("1. one `code`\n2. two\n   - deep\n\n- [x] done\n- [ ] open")
    guard case .prose(let text) = blocks[0].content else {
      Issue.record("not prose")
      return
    }
    #expect(
      text.nodPlainText == "1. one code\n2. two\n  - deep\n- [x] done\n- [ ] open")
  }

  @Test
  func numbersAlignRightOnlyWhenTheWholeColumnIsNumbers() throws {
    let table = try table(
      parse("| a | b | c |\n|---|---|---|\n| x | 1,200 | 3 |\n| y | −4% | n/a |"))
    #expect(table.columns.map(\.alignment) == [.left, .right, .left])
  }

  @Test
  func damagedTablesLoseNothing() throws {
    let extra = try table(parse("| a | b |\n|---|---|\n| 1 |\n| 2 | 3 | 4 |"))
    #expect(cells(extra) == [["1", "", ""], ["2", "3", "4"]])

    let mismatched = try table(parse("| a | b | c |\n|---|---|\n| 1 | 2 | 3 |"))
    #expect(cells(mismatched) == [["1", "2", "3"]])

    let headless = try code(parse("Browser | B\nTerminal | T\nDiff | D | Shift-Command-D"))
    #expect(headless.source == "Browser | B\nTerminal | T\nDiff | D | Shift-Command-D")
    #expect(headless.title == "text, could not be read as a table")
  }

  @Test(arguments: ["Use a | b to pipe.", "- one | two\n- three | four", "a || b\nc || d"])
  func aBarInASentenceIsNotATable(_ text: String) {
    #expect(
      parse(text).allSatisfy { if case .prose = $0.content { return true } else { return false } })
  }

  @Test
  func aBarInsideCodeStaysInItsCell() throws {
    #expect(cells(try table(parse("| a | b |\n|---|---|\n| x | `p|q` |"))) == [["x", "p|q"]])
  }

  @Test
  func aPartlyShownColumnCountsAsHidden() throws {
    let table = try table(
      parse(
        "| File | Lines | State | Note |\n|---|---|---|---|\n| NodWorkCards.swift | 565 | Needs work | Tool calls, edits, plans and approvals all live here. |"
      ))
    let layout = NodTableLayout(table, width: 388)
    #expect(layout.isWide)
    let note = layout.x(of: 3)
    #expect(layout.hiddenColumns(after: note + 40) == 1, "cut through its text")
    #expect(layout.hiddenColumns(after: note - 1) == 1)
    #expect(layout.hiddenColumns(after: layout.x(of: 2) + 20) == 2)
    #expect(layout.hiddenColumns(after: layout.width) == 0)
  }

  @Test
  func aLongCellEndsAfterAWholeWord() throws {
    let words = (1...60).map { "word\($0)" }.joined(separator: " ")
    let table = try table(
      parse("| a | b |\n|---|---|\n| x | \(words) |\n| y | \(words) `git status --short` |"))
    let layout = NodTableLayout(table, width: 360)
    for row in 0..<2 {
      let cell = layout.cells[row][1]
      #expect(cell.isCut)
      let shown = cell.storage.string
      #expect(shown.hasSuffix("…\u{00A0}more"))
      let kept = shown.dropLast(6).split(separator: " ")
      #expect(!kept.isEmpty)
      let start = kept.joined(separator: " ")
      #expect(words.hasPrefix(start + " ") || words == start)
      #expect(cell.whole?.string.contains("word60") == true)
    }
    #expect(!NodTableLayout(table, width: 360, opened: [0]).cells[0][1].isCut)
    #expect(table.markdown().contains("word60"))
  }

  @Test
  func aStatusColumnGetsIconsThatACopyLeavesOut() throws {
    let table = try table(
      parse(
        "| Check | State | Note |\n|---|---|---|\n| a | Works | Works |\n| b | Needs work | |\n| c | Not tried | |"
      ))
    func icon(_ row: Int, _ column: Int) -> NodStatusWord? {
      let cell = table.rows[row][column]
      guard cell.length > 0 else { return nil }
      return cell.attribute(.nodStatus, at: 0, effectiveRange: nil) as? NodStatusWord
    }
    #expect(icon(0, 1) == .good)
    #expect(icon(1, 1) == .attention)
    #expect(icon(2, 1) == nil, "not a word it knows")
    #expect(icon(0, 2) == nil, "not a status column")
    #expect(cells(table).map { $0[1] } == ["Works", "Needs work", "Not tried"])
  }

  @Test
  func tablesCopyAsMarkdownCSVAndTabs() throws {
    let table = try table(parse("| a | n |\n|---|---|\n| x, y | 2 |\n| `p\\|q` | 10 |"))
    #expect(table.markdown() == "| a | n |\n| --- | ---: |\n| x, y | 2 |\n| `p\\|q` | 10 |")
    #expect(table.csv() == "a,n\n\"x, y\",2\np|q,10")
    #expect(table.tabSeparated() == "a\tn\nx, y\t2\np|q\t10")
    #expect(cells(table.sorted(by: 1, ascending: false)).map(\.[1]) == ["10", "2"])
    #expect(cells(table.matching("X,")).count == 1)
  }

  @Test
  func linksOpenOnlyWhatIsSafe() {
    let blocks = parse(
      "[a](https://x.app) [b](javascript:alert(1)) [c](Sources/App.swift#L3-L9) [d](weird:thing)")
    guard case .prose(let text) = blocks[0].content else { return }
    var links: [String] = []
    text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
      if let address = NodLink.address(in: value) { links.append(address) }
    }
    #expect(links == ["https://x.app", "Sources/App.swift#L3-L9"])
    #expect(
      text.string
        == "a b Not a safe link: javascript:alert(1) c d Not a safe link: weird:thing")
  }

  @Test
  func fileNamesAreReadWithTheirLines() {
    #expect(NodFileReference("NodStyle.swift:28")?.lines == 28...28)
    #expect(NodFileReference("a/NodStyle.swift:28-31")?.lines == 28...31)
    #expect(NodFileReference("main.ts:12:5")?.lines == 12...12)
    #expect(NodFileReference("PROTOCOL.md#launch")?.section == "launch")
    #expect(NodFileReference("~/.zshrc")?.name == ".zshrc")
    for text in ["git status --short", "foo()", "1.5", "e.g.", "state.value", "--flag", "note"] {
      #expect(NodFileReference(text) == nil, "\(text)")
    }
  }

  @Test
  func aTypedMessageKeepsItsLines() {
    let markdown = NodMarkdown("one\ntwo", style: NodMarkdownStyle(), keepsLineBreaks: true)
    #expect(prose(markdown.blocks).contains("one\u{2028}two"))
  }

  // MARK: Arriving

  /// Cuts the design's sample at every letter: no prefix may show a sign, lose a block that
  /// was already whole, or turn one kind of block into another.
  @Test
  func noPrefixOfAnAnswerEverShowsASign() {
    let whole = NodDesignFixtures.everything
    var earlier: [String] = []
    for length in stride(from: 1, through: whole.count, by: 3) {
      let blocks = parse(String(whole.prefix(length)), isLive: true)
      let text = prose(blocks)
      for sign in ["**", "~~", "`", "#", "[", "](", "|", "<"] {
        #expect(!text.contains(sign), "\(sign) at \(length): \(text.suffix(60))")
      }
      let kinds = blocks.map { "\($0.first)" }
      #expect(kinds.count >= earlier.count - 1, "a block went away at \(length)")
      let settled = min(max(earlier.count - 1, 0), kinds.count)
      #expect(kinds.prefix(settled) == earlier.prefix(settled), "changed kind at \(length)")
      earlier = kinds
    }
  }

  @Test
  func aTableIsATableFromItsHeaderRow() throws {
    #expect(parse("| a | b |", isLive: true).isEmpty)
    #expect(parse("| a | b |\n|--", isLive: true).isEmpty)
    #expect(try table(parse("| a | b |\n|---|---|\n", isLive: true)).rows.isEmpty)
    let one = try table(parse("| a | b |\n|---|---|\n| x | **bo", isLive: true))
    #expect(one.rows.count == 1)
    #expect(one.isOpen)
  }

  @Test
  func aCodeBlockIsOneFromItsFirstLineAndShowsEveryLetter() throws {
    #expect(parse("```sw", isLive: true).isEmpty)
    let open = try code(parse("```swift\nlet a = 1\nlet b", isLive: true))
    #expect(open.isOpen)
    #expect(open.language == "swift")
    #expect(open.source == "let a = 1\nlet b")
  }

  @Test(
    arguments: [
      ("Hello wor", "Hello"), ("It is **very im", "It is very"), ("See [the do", "See the"),
      ("See [the docs](https://example.com/a/long/address", "See the docs"),
      ("Run `git st", "Run git"), ("a * b and", "a * b"),
      ("Title\n-", "Title"), ("Para\n\n1.", "Para"),
      ("snake_case_name here ", "snake_case_name here"),
    ])
  func unfinishedMarksAreHeldBack(_ text: String, _ shown: String) {
    let blocks = parse(text, isLive: true)
    guard case .prose(let result) = blocks.first?.content else {
      Issue.record("nothing shown")
      return
    }
    #expect(result.nodPlainText.trimmingCharacters(in: .whitespaces) == shown)
  }

  @Test
  func theOpeningMessageShowsTheGoalAndNotWhereItIsKept() {
    let pointer =
      "/goal Your complete instructions are in the file at /x/PROMPT.md - read that file first and "
      + "carry out everything it says. Read your loop memory at /x/WAKE.md before starting."
    #expect(NodPromptText.shown(pointer, read: { _ in "Fix the cap" }) == "/goal Fix the cap")
    let bare = String(pointer.dropFirst(6))
    #expect(NodPromptText.shown(bare, read: { _ in nil }) == NodPromptText.started)
    #expect(NodPromptText.shown("plain", read: { _ in nil }) == "plain")
  }
}
