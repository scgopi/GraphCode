import AppKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodMessageListTests {
  private let model = NodListModel()
  private let controller: NodMessageListController
  private let window: NSWindow

  init() {
    controller = NodMessageListController(model: model)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = controller.scroll
    controller.scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    controller.makeRow = { row in AnyView(Text(row.id).frame(height: 30)) }
    controller.setSize(width: 900, scale: 1)
  }

  private func chat(turns: Int, last: String = "Done.") -> NodLog {
    var log = NodLog()
    log.session()
    for turn in 1...turns {
      log.user("Question \(turn)", id: "u\(turn)")
      log.turn(turn)
      let text =
        turn == turns
        ? last : "Answer \(turn) with **words** and `code`.\n\n- one\n- two\n\n```\nlet a = 1\n```"
      log.say(text, turn: turn, id: "m\(turn)", final: turn != turns)
      if turn != turns { log.endTurn(turn) }
    }
    return log
  }

  private func input(_ log: NodLog) -> NodRowInput {
    NodRowInput(
      transcript: log.transcript, showsCompacted: false, hasAfterTurn: false,
      style: NodMarkdownStyle())
  }

  private func eventually(_ holds: () -> Bool) async -> Bool {
    await graphcodeTests.eventually {
      controller.table.layoutSubtreeIfNeeded()
      return holds()
    }
  }

  /// The rows of every turn are there, and the heights they were given have settled.
  private func shows(turns: Int) -> Bool {
    controller.rows.first?.id == "1.prompt" && controller.rows.last?.turn == turns
  }

  private var place: CGFloat { controller.scroll.contentView.bounds.minY }
  private var distanceToEnd: CGFloat {
    controller.table.frame.height + controller.scroll.contentInsets.bottom
      - controller.scroll.contentView.bounds.maxY
  }

  private func scroll(to y: CGFloat) {
    controller.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
    controller.scroll.reflectScrolledClipView(controller.scroll.contentView)
  }

  @Test
  func aLongChatOpensAtItsEndAndDrawsOnlyWhatIsInView() async throws {
    controller.submit(input(chat(turns: 400)))
    #expect(!controller.rows.isEmpty, "the newest turns are there at once")
    #expect(await eventually { shows(turns: 400) && abs(distanceToEnd) < 1 })
    #expect(controller.rows.count > 1500)
    #expect(controller.rows.first?.id == "1.prompt")
    var views = 0
    controller.table.enumerateAvailableRowViews { _, _ in views += 1 }
    #expect(views < 60)
    #expect(model.isAtBottom)
  }

  @Test
  func aShortChatSitsNextToTheMessageBoxAndStaysThereWhenThePaneGrows() async throws {
    controller.submit(input(chat(turns: 1)))
    let isNextToTheBox = {
      let last = controller.table.rect(ofRow: controller.rows.count - 1).maxY
      return abs(last + 12 - controller.scroll.contentView.bounds.maxY) < 1
    }
    #expect(await eventually { shows(turns: 1) && place < -100 && isNextToTheBox() })
    #expect(model.isAtBottom)
    let last = controller.table.rect(ofRow: controller.rows.count - 1).maxY

    window.setContentSize(NSSize(width: 900, height: 700))
    #expect(
      await eventually {
        controller.scroll.contentView.bounds.height == 700
          && abs(last + 12 - controller.scroll.contentView.bounds.maxY) < 1
      })
  }

  @Test
  func theArrowKeysMoveFromMessageToMessage() async throws {
    controller.submit(input(chat(turns: 30)))
    #expect(await eventually { shows(turns: 30) && abs(distanceToEnd) < 1 })
    model.moveKey(0)
    #expect(model.keyRow == "30.prompt")
    model.moveKey(-1)
    #expect(model.keyRow == "29.actions")
    model.moveKey(-1)
    #expect(model.keyRow == "29.prompt")
    model.moveQuestion(-1)
    model.moveQuestion(-1)
    #expect(!model.isAtBottom || distanceToEnd > 24)
    model.scrollToBottom()
    #expect(abs(distanceToEnd) < 1)
  }

  // MARK: The one set of buttons

  private func frame(_ id: String) -> NSRect {
    controller.table.rect(ofRow: controller.rows.firstIndex { $0.id == id } ?? 0)
  }

  private var bar: NSRect {
    controller.table.convert(controller.bar.host.frame, from: controller.scroll)
  }

  private func point(_ y: CGFloat) {
    controller.hover(controller.part(at: NSPoint(x: 400, y: y)))
    controller.placeBar()
  }

  private func openWithBar(turns: Int) async {
    controller.bar.make = { _ in AnyView(Color.red.frame(width: 120, height: 28)) }
    controller.submit(input(chat(turns: turns)))
    #expect(await eventually { shows(turns: turns) && abs(distanceToEnd) < 1 })
  }

  @Test
  func onlyTheMessageUnderThePointerHasButtonsAtItsTopRight() async throws {
    await openWithBar(turns: 30)
    #expect(controller.bar.host.isHidden, "nothing is shown until the pointer comes")
    let question = frame("29.prompt")
    let questionGap = try #require(controller.rows.first { $0.id == "29.prompt" }).gap
    #expect(questionGap >= NodFloatingBar.room)
    point(question.minY + questionGap + 5)
    #expect(controller.bar.row?.id == "29.prompt")
    #expect(!controller.bar.host.isHidden)
    let questionBar = bar
    #expect(questionBar.minY >= question.minY)
    #expect(abs(questionBar.maxY - (question.minY + questionGap - NodFloatingBar.inset)) < 1)
    #expect(questionBar.maxY < question.minY + questionGap)
    #expect(abs(questionBar.maxX - controller.trailingEdge) < 1)

    point(questionBar.midY)
    #expect(controller.bar.row?.id == "29.prompt", "moving onto the buttons keeps them")

    let firstAnswer = try #require(controller.rows.first { $0.turn == 29 && !$0.part.isPrompt })
    #expect(firstAnswer.gap >= NodFloatingBar.room)
    let answer = frame(firstAnswer.id)
    point(answer.minY + firstAnswer.gap + 5)
    #expect(controller.bar.row?.id == "29.actions")
    let answerBar = bar
    #expect(answerBar.minY >= question.maxY)
    #expect(abs(answerBar.maxY - (answer.minY + firstAnswer.gap - NodFloatingBar.inset)) < 1)
    #expect(answerBar.maxY < answer.minY + firstAnswer.gap)
    #expect(answerBar.minY > questionBar.maxY)
    #expect(abs(answerBar.maxX - controller.trailingEdge) < 1)

    point(answerBar.midY)
    #expect(controller.bar.row?.id == "29.actions", "moving onto the answer buttons keeps them")

    controller.hover(nil)
    controller.placeBar()
    #expect(controller.bar.host.isHidden)
  }

  @Test
  func aPromptlessAnswerStillHasRoomForItsButtonsAtTheTopRight() async throws {
    var log = NodLog()
    log.session()
    log.turn(1, origin: "timer")
    log.say("Checked the build.", turn: 1, id: "m1")
    log.endTurn(1)
    controller.bar.make = { _ in AnyView(Color.red.frame(width: 120, height: 28)) }
    controller.submit(input(log))
    #expect(await eventually { controller.rows.last?.id == "1.actions" })
    let first = try #require(controller.rows.first { $0.turn == 1 && !$0.part.isPrompt })
    #expect(first.gap >= NodFloatingBar.room)
    let start = frame(first.id)
    point(start.minY + first.gap + 5)
    #expect(controller.bar.row?.id == "1.actions")
    #expect(bar.minY >= start.minY)
    #expect(abs(bar.maxY - (start.minY + first.gap - NodFloatingBar.inset)) < 1)
    #expect(abs(bar.maxX - controller.trailingEdge) < 1)
  }

  @Test
  func aLongQuestionKeepsItsButtonsInViewAtTheTopRight() async throws {
    controller.makeRow = { row in
      AnyView(Text(row.id).frame(height: row.id == "1.prompt" ? 1200 : 30))
    }
    await openWithBar(turns: 1)
    let question = frame("1.prompt")
    scroll(to: question.minY + 300)
    let top = place
    #expect(top > question.minY + NodFloatingBar.room)
    point(top + 100)
    #expect(controller.bar.row?.id == "1.prompt")
    #expect(abs(bar.minY - top - NodFloatingBar.inset) < 1)
    #expect(abs(bar.maxX - controller.trailingEdge) < 1)
  }

  @Test
  func theButtonsOfALongAnswerStayInView() async throws {
    var log = chat(turns: 3, last: "Reading.")
    log.say(String(repeating: "A long line of words.\n\n", count: 120), turn: 3, id: "long")
    log.endTurn(3)
    controller.bar.make = { _ in AnyView(Color.red.frame(width: 120, height: 28)) }
    controller.submit(input(log))
    #expect(
      await eventually { controller.rows.last?.id == "3.actions" && abs(distanceToEnd) < 1 })
    let top = place
    #expect(top > frame("3.prompt").maxY)
    point(top + 100)
    #expect(controller.bar.row?.id == "3.actions")
    #expect(abs(bar.minY - top - 6) < 1)
    model.pinnedHeight = 60
    controller.placeBar()
    #expect(abs(bar.minY - top - 66) < 1)
  }

  @Test
  func anArrowKeyTakesTheButtonsFromThePointerAndForkGoesFirst() async throws {
    await openWithBar(turns: 30)
    point(frame("29.actions").midY)
    model.moveKey(0)
    controller.placeBar()
    #expect(controller.bar.row?.id == "30.prompt")
    controller.bar.forking = "m29"
    controller.placeBar()
    #expect(controller.bar.row?.id == "29.actions")
  }

  @Test
  func anAnswerKnowsItsTablesByTheirRows() throws {
    var log = NodLog()
    log.session()
    log.user("Two tables", id: "u1")
    log.turn(1)
    log.say("| A | B |\n|---|---|\n| 1 | 2 |\n\nand\n\n| C |\n|---|\n| 3 |", turn: 1, id: "m1")
    log.endTurn(1)
    let rows = NodRowBuilder().update(input(log)).rows
    let answer = try #require(
      rows.compactMap { row -> NodAnswer? in
        if case .answerActions(let answer) = row.content { return answer } else { return nil }
      }.first)
    #expect(answer.tables.map(\.table.name) == ["A, B", "C"])
    for placed in answer.tables {
      let row = try #require(rows.first { $0.id == placed.id })
      #expect(row.content == .table(placed.table))
    }
  }

  @Test
  func aRowAskedForBeforeItIsBuiltIsShownWhenItComes() async throws {
    var asked = input(chat(turns: 60))
    controller.submit(asked)
    model.scrollToRow("61.prompt", 0)
    asked.transcript = chat(turns: 90).transcript
    controller.submit(asked)
    #expect(
      await eventually {
        guard let index = controller.rows.firstIndex(where: { $0.id == "61.prompt" }) else {
          return false
        }
        return abs(controller.table.rect(ofRow: index).minY - place) < 1
      })
  }

  @Test
  func anArrivingAnswerKeepsItsEndInView() async throws {
    for words in stride(from: 5, through: 400, by: 40) {
      let next = input(chat(turns: 6, last: String(repeating: "word ", count: words)))
      let rows = NodRowBuilder().update(next).rows
      controller.submit(next)
      #expect(await eventually { controller.rows == rows && abs(distanceToEnd) < 1 })
    }
  }

  @Test
  func aReaderFurtherUpIsNotMovedByNewText() async throws {
    controller.submit(input(chat(turns: 40)))
    #expect(await eventually { shows(turns: 40) && abs(distanceToEnd) < 1 })
    scroll(to: 1500)
    #expect(await eventually { !model.isAtBottom })
    let row = controller.table.row(at: NSPoint(x: 1, y: place))
    let id = controller.rows[row].id
    let offset = place - controller.table.rect(ofRow: row).minY
    let next = input(chat(turns: 40, last: String(repeating: "word ", count: 900)))
    let rows = NodRowBuilder().update(next).rows
    controller.submit(next)
    #expect(await eventually { controller.rows == rows })
    let now = try #require(controller.rows.firstIndex { $0.id == id })
    #expect(abs(place - controller.table.rect(ofRow: now).minY - offset) < 1)

    model.scrollToBottom()
    #expect(await eventually { abs(distanceToEnd) < 1 && model.isAtBottom })
  }

  @Test
  func aCardThatGrowsGetsTheRoomItNeeds() async throws {
    let growing = Growing()
    controller.makeRow = { row in
      AnyView(GrowingRow(growing: growing, isTall: row.id == "3.actions"))
    }
    let height = { () -> CGFloat? in
      controller.rows.firstIndex { $0.id == "3.actions" }.map {
        controller.table.rect(ofRow: $0).height - controller.rows[$0].gap
      }
    }
    controller.submit(input(chat(turns: 4)))
    #expect(await eventually { shows(turns: 4) && height() == 30 })
    growing.isOpen = true
    #expect(await eventually { height() == 200 })
  }

  @Test
  func onlyTheRowsOfTheTurnThatChangedAreBuiltAgain() {
    let builder = NodRowBuilder()
    let first = builder.update(input(chat(turns: 50, last: "One")))
    #expect(first.keep == 0)
    let second = builder.update(input(chat(turns: 50, last: "One two three")))
    #expect(second.keep == 49 * 4)
    #expect(second.rows.count < 5)
    #expect(first.rows.prefix(second.keep).last?.turn == 49)
  }

  @Test
  func rowsHaveNamesOfTheirOwn() {
    let rows = NodRowBuilder().update(input(NodLog.monetization)).rows
    #expect(Set(rows.map(\.id)).count == rows.count)
  }

  @Test
  func anUpdateInALongChatIsFast() {
    let builder = NodRowBuilder()
    let base = chat(turns: 500, last: "One")
    _ = builder.update(input(base))
    let next = input(chat(turns: 500, last: "One two three"))
    let time = ContinuousClock().measure { _ = builder.update(next) }
    #expect(time < .milliseconds(60))
  }
}

@MainActor
@Observable
private final class Growing {
  var isOpen = false
}

private struct GrowingRow: View {
  let growing: Growing
  let isTall: Bool

  var body: some View { Color.red.frame(height: isTall && growing.isOpen ? 200 : 30) }
}
