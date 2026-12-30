import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// What a selection over several blocks does after the drag: copying, menus, streaming.
@Suite(.serialized) @MainActor
struct NodSelectionTests {
  private let board = NSPasteboard(name: .init("nod-selection-\(Foundation.UUID().uuidString)"))

  /// Runs with a clipboard of the test's own in the place of the person's.
  private func withBoard(_ body: () throws -> Void) rethrows {
    let earlier = NodClipboard.board
    NodClipboard.board = board
    defer { NodClipboard.board = earlier }
    board.clearContents()
    try body()
  }

  private func copied(_ hand: NodDragHand) -> String? {
    withBoard { _ = hand.controller.selection.copy() }
    return board.string(forType: .string)
  }

  /// From the first word to the last, over every block.
  private func selectAll(_ hand: NodDragHand) throws {
    let last = try #require(hand.controller.rows.last { $0.selectableLength != nil })
    let end = last.selectableLength ?? 0
    let first = hand.controller.rows[try hand.index(0)]
    hand.controller.selection.set(
      NodPlace(row: first.id, lower: 0, upper: 0), NodPlace(row: last.id, lower: end, upper: end))
  }

  @Test
  func aWholeAnswerIsCopiedAsItWasWritten() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try selectAll(hand)
    let text = try #require(copied(hand))
    let again = NodMarkdown(text, style: NodMarkdownStyle())
    let written = NodMarkdown(NodDragHand.answer, style: NodMarkdownStyle())
    #expect(again.plainText == written.plainText)
    #expect(text.contains("**counted once**, in `UsageGate`. See [the rule]("))
    #expect(text.contains("| /import | [the gate](https://graphcode.app/gate) | 7 |"))
    #expect(text.contains("```swift\nlet used = 1\nlet cap = 2\n```"))
  }

  @Test
  func oneCopyHoldsTextAndTableInReadingOrder() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("under", 2), to: hand.word("counted", 0))
    #expect(
      copied(hand) == """
        **counted once**, in `UsageGate`. See [the rule](https://graphcode.app/rule).

        | Route | Gate | Status |
        | --- | --- | ---: |
        | /export | `UsageGate` | 12 |
        | /import | [the gate](https://graphcode.app/gate) | 7 |
        | /share | none | 0 |

        Words
        """ + " ")
    let html = try #require(board.string(forType: .html))
    #expect(html.contains("<table") && html.contains("<b>counted once</b>"))
    let rich = try NSAttributedString(
      data: try #require(board.data(forType: .rtf)),
      options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
    var cells = 0
    rich.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: rich.length)) {
      value, _, _ in
      if (value as? NSParagraphStyle)?.textBlocks.first is NSTextTableBlock { cells += 1 }
    }
    #expect(cells >= 12)
  }

  /// A rich text view reads the clipboard as TextEdit does. The message box takes the Markdown.
  @Test
  func theCopyIsPastedAsATableOrAsMarkdown() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("counted", 0), to: hand.word("under", 2))
    let text = try #require(copied(hand))
    let rich = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    rich.isRichText = true
    #expect(rich.readSelection(from: board))
    var tables = 0
    let all = NSRange(location: 0, length: rich.textStorage?.length ?? 0)
    rich.textStorage?.enumerateAttribute(.paragraphStyle, in: all) { value, _, _ in
      if (value as? NSParagraphStyle)?.textBlocks.first is NSTextTableBlock { tables += 1 }
    }
    #expect(tables >= 12)
    #expect(rich.string.contains("counted once") && rich.string.contains("/export"))
    #expect(NodPastedTable.markdown(board) == nil)
    #expect(text.contains("| /share | none | 0 |"))
  }

  @Test
  func aPartOfATableIsCopiedUnderItsHeader() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(2, 1), to: hand.word("under", 2))
    let text = try #require(copied(hand))
    #expect(text.hasPrefix("| Route | Gate | Status |\n| --- | --- | ---: |\n| /share |"))
    #expect(!text.contains("/export"))
  }

  /// The Markdown behind a word belongs to all of its piece, so both ends have to be cut.
  @Test
  func everyCutOfASentenceCopiesItsWordsAndNoMore() {
    let markdown = NodMarkdown(
      "One **two three** `four five` [six seven](https://a.b/c) eight.\n\n- nine **ten**\n- eleven",
      style: NodMarkdownStyle())
    guard case .prose(let text)? = markdown.blocks.first?.content else {
      Issue.record("no prose")
      return
    }
    func words(_ text: String) -> String {
      String(text.filter { !$0.isWhitespace && $0 != "\u{202F}" })
    }
    for start in 0..<text.length {
      for end in (start + 1)...text.length {
        let range = NSRange(location: start, length: end - start)
        let source = text.nodCut(range).nodSourceMarkdown
        let bare = source.replacingOccurrences(of: "](https://a.b/c)", with: "")
          .filter { !"*`[".contains($0) }
        #expect(
          words(bare).trimmingCharacters(in: ["-"])
            == words(text.nodCopied(range).string).trimmingCharacters(in: ["-"]), "\(range)")
      }
    }
  }

  @Test
  func barsAndLineBreaksInProseStayAsTheyWereWritten() throws {
    let written = "a | b and `c|d`  \nnext line with a \\<br> in it"
    let markdown = NodMarkdown(written, style: NodMarkdownStyle())
    guard case .prose(let text)? = markdown.blocks.first?.content else {
      Issue.record("no prose")
      return
    }
    let source = text.nodSourceMarkdown
    #expect(source.contains("a | b and `c|d`"))
    #expect(NodMarkdown(source, style: NodMarkdownStyle()).plainText == markdown.plainText)
  }

  @Test
  func theSelectionStaysWhileTheAnswerIsWritten() async throws {
    let start = "Some first words.\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\nWords below this table"
    let hand = NodDragHand([start], ending: false)
    try await hand.settle()
    try hand.drag(from: hand.word("first", 0), to: hand.word("below", 2))
    let before = try #require(copied(hand))
    #expect(before.hasPrefix("first words.") && before.contains("| 1 | 2 |"))
    for more in [" go on", " and on.\n\nThen", " a new paragraph.\n\n```\nlet a = 1\n```\n"] {
      hand.say(more, turn: 1)
      try await hand.settle()
      #expect(copied(hand) == before)
    }
    hand.end(turn: 1)
    try await hand.settle()
    #expect(copied(hand) == before)
    #expect(try hand.wholeRows() == [0])
  }

  @Test
  func holdingADragUnderTheEdgeScrollsAndKeepsWhatHasLeftTheScreen() async throws {
    let long = (1...12).map { "Paragraph \($0) with words.\n\n---" }.joined(separator: "\n\n")
    let hand = NodDragHand(["Start here.\n\n| A |\n|---|\n| 1 |\n\n" + long, long], height: 300)
    try await hand.settle()
    hand.controller.scroll.contentView.scroll(to: .zero)
    hand.controller.scroll.reflectScrolledClipView(hand.controller.scroll.contentView)
    try await hand.settle()
    let start = try hand.word("here", 0)
    try hand.drag(from: start, to: NSPoint(x: start.x + 40, y: -30), holding: 0.8)
    #expect(hand.controller.scroll.contentView.bounds.minY > 200)
    let text = try #require(copied(hand))
    #expect(text.hasPrefix("here.") && text.contains("| 1 |") && text.contains("Paragraph 5"))
  }

  @Test
  func copyWorksFromTheKeyboardTheMenusAndTheMessageBox() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("counted", 0), to: hand.word("under", 2))
    let table = hand.controller.table
    #expect(hand.window.firstResponder === table)
    let item = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    #expect(table.validateUserInterfaceItem(item))
    withBoard { _ = table.tryToPerform(#selector(NSText.copy(_:)), with: nil) }
    #expect(board.string(forType: .string)?.contains("/export") == true)

    let place = try hand.word("once", 0)
    let text = try hand.view(NodTextView.self, 0)
    let menu = try #require(text.menu(for: hand.event(.rightMouseDown, place)))
    #expect(menu.items.map(\.title) == ["Copy"])
    withBoard { menu.performActionForItem(at: 0) }
    #expect(board.string(forType: .string)?.contains("/export") == true)

    hand.window.makeFirstResponder(nil)
    withBoard { #expect(hand.model.copySelection()) }
    #expect(board.string(forType: .string)?.contains("/export") == true)
  }

  /// The whole pane. Words in the box do not take the copy, only a selection of them does.
  @Test
  func commandCInTheMessageBoxCopiesWhatIsSelectedInTheChat() async throws {
    var log = NodLog()
    log.session()
    log.user("Which gates?", id: "u1")
    log.turn(1)
    log.say(NodDragHand.answer, turn: 1, id: "m1")
    log.endTurn(1)
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Gates", loopType: .goalBased)
    state.transcript = log.transcript
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
      $0.nodFiles.list = { _ in [] }
    }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: NodChatPaneView(store: store, projectName: "p"))
    window.contentView = host
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    #expect(
      await eventually {
        host.layoutSubtreeIfNeeded()
        return (host.descendant(NodListTableView.self)?.numberOfRows ?? 0) > 5
      })
    let table = try #require(host.descendant(NodListTableView.self))
    let box = try #require(host.descendant(NodComposerTextView.ComposerTextView.self))
    let selection = try #require(table.selection)
    selection.set(
      NodPlace(row: "1.m1.0", lower: 0, upper: 0), NodPlace(row: "1.m1.2", lower: 5, upper: 5))
    box.string = "a question"
    box.setSelectedRange(NSRange(location: 3, length: 0))
    window.makeFirstResponder(box)
    withBoard { box.copy(nil) }
    let text = try #require(board.string(forType: .string))
    #expect(text.hasPrefix("## Two gates") && text.contains("| /export |"))
    #expect(text.hasSuffix("Words"))
  }

  @Test
  func cellsAreCopiedByRightClickAndFromTheMessageBox() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(0, 0), to: hand.cell(1, 1))
    let place = try hand.cell(0, 1)
    let content = try #require(hand.window.contentView)
    let canvas = try #require(content.hitTest(place) as? NodTableCanvas)
    let menu = try #require(canvas.menu(for: hand.event(.rightMouseDown, place)))
    #expect(menu.items.map(\.title) == ["Copy"])
    withBoard { menu.performActionForItem(at: 0) }
    #expect(board.string(forType: .string)?.hasPrefix("/export\t") == true)
    hand.window.makeFirstResponder(nil)
    withBoard { #expect(hand.model.copySelection()) }
    #expect(board.string(forType: .string)?.hasPrefix("/export\t") == true)
  }

  @Test
  func aPressElsewhereAndEscapeLetGo() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    for letGo in [
      { try hand.click(hand.word("Words", 4)) },
      { hand.controller.table.cancelOperation(nil) },
    ] {
      try hand.drag(from: hand.word("counted", 0), to: hand.word("under", 2))
      #expect(await eventually { (try? hand.wholeRows()) == [0, 1, 2] })
      try letGo()
      #expect(await eventually { (try? hand.wholeRows()) == [] })
      #expect(try hand.text(0).isEmpty && hand.text(2).isEmpty)
      #expect(!hand.model.copySelection())
    }
  }

  @Test
  func aClickWithShiftSelectsFromTheLastPress() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.click(hand.word("counted", 0))
    try hand.click(hand.word("under", 2), flags: .shift)
    #expect(await eventually { (try? hand.wholeRows()) == [0, 1, 2] })
    #expect(try hand.text(2) == "Words ")
  }

  @Test
  func aSelectionGoesOverToolRowsIntoTheNextAnswer() async throws {
    let hand = NodDragHand(["First answer.\n\n| A |\n|---|\n| 1 |", "Second answer."])
    try await hand.settle()
    try hand.drag(from: hand.word("answer", 0), to: hand.word("answer", 0, answer: 2))
    #expect(copied(hand) == "answer.\n\n| A |\n| ---: |\n| 1 |\n\nSecond ")
  }

  @Test
  func aFoldedOrSortedTableIsCopiedAsItIsShown() async throws {
    let rows = (1...20).map { "| r\($0) | \($0) |" }.joined(separator: "\n")
    let hand = NodDragHand(["Above.\n\n| N | V |\n|---|---:|\n\(rows)\n\nBelow it."])
    try await hand.settle()
    let id = hand.controller.rows[try hand.index(1)].id
    hand.model.tables[id] = NodTableState(sortColumn: 1, isAscending: false)
    try await hand.settle()
    try hand.drag(from: hand.word("Above", 0), to: hand.cell(1, 1))
    #expect(copied(hand)?.hasSuffix("| r20 | 20 |\n| r19 | 19 |") == true)
    try hand.drag(from: hand.word("Above", 0), to: hand.word("it", 2))
    #expect(copied(hand)?.contains("| r1 | 1 |") == true)
  }

  @Test
  func aWideTableTakesPartAndItsHiddenColumnsAreCopied() async throws {
    let titles = (1...12).map { "Column number \($0)" }.joined(separator: " | ")
    let cells = (1...12).map { "a longer cell \($0)" }.joined(separator: " | ")
    let line = Array(repeating: "---", count: 12).joined(separator: "|")
    let hand = NodDragHand(["Above it.\n\n| \(titles) |\n|\(line)|\n| \(cells) |\n\nBelow it."])
    try await hand.settle()
    #expect(try hand.view(NodTableGrid.self, 1).layoutPlan.isWide)
    try hand.drag(from: hand.word("Above", 0), to: hand.word("it", 2))
    #expect(await eventually { (try? hand.wholeRows()) == [0] })
    #expect(copied(hand)?.contains("a longer cell 12 |") == true)
  }

  /// Every selected part is painted alike, though only one view could have the keyboard.
  @Test
  func theTextAndTheWholeRowsHaveOneColor() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    let text = try hand.word("counted", 0)
    let table = try hand.cell(1, 2)
    let header = try hand.cell(-1, 2)
    func color(_ place: NSPoint, dx: CGFloat, dy: CGFloat) throws -> NSColor {
      let picture = try hand.picture()
      let scale = CGFloat(picture.pixelsHigh) / hand.window.frame.height
      let y = hand.window.frame.height - place.y + dy
      return try #require(
        picture.colorAt(x: Int((place.x + dx) * scale), y: Int(y * scale)))
    }
    let bareText = try color(text, dx: 1, dy: -9)
    let bareTable = try color(table, dx: 0, dy: 10)
    try hand.drag(from: text, to: table)
    #expect(await eventually { (try? hand.wholeRows()) == [0, 1] })
    let selected = try color(text, dx: 1, dy: -9)
    #expect(selected != bareText && selected != bareTable)
    #expect(try color(table, dx: 0, dy: 10) == selected)
    #expect(try color(header, dx: 0, dy: 12) == selected)
    try hand.drag(from: hand.cell(0, 0), to: table)
    let cell = try color(table, dx: 0, dy: 10)
    #expect(cell != selected && cell != bareTable)
  }

  @Test
  func aViewThatShowsAnotherRowForgetsTheSelection() {
    let cell = NodRowCell(identifier: .init("prose"))
    cell.showText(NSAttributedString(string: "Some words"), links: NodLinkHandler())
    let text = cell.subviews.compactMap { $0 as? NodTextView }.first
    text?.setSelectedRange(NSRange(location: 0, length: 4))
    cell.forgetSelection()
    #expect(text?.selectedRange().length == 0)
  }
}
