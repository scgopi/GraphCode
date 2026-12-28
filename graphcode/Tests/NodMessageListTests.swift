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
    controller.setWidth(900)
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

  private func settle() async throws {
    try await Task.sleep(for: .milliseconds(150))
    controller.table.layoutSubtreeIfNeeded()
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
    try await settle()
    #expect(controller.rows.count > 1500)
    #expect(controller.rows.first?.id == "1.prompt")
    #expect(abs(distanceToEnd) < 1)
    var views = 0
    controller.table.enumerateAvailableRowViews { _, _ in views += 1 }
    #expect(views < 60)
    #expect(model.isAtBottom)
  }

  @Test
  func aShortChatSitsNextToTheMessageBoxAndStaysThereWhenThePaneGrows() async throws {
    controller.submit(input(chat(turns: 1)))
    try await settle()
    #expect(place < -100)
    #expect(model.isAtBottom)
    let last = controller.table.rect(ofRow: controller.rows.count - 1).maxY
    #expect(abs(last + 12 - controller.scroll.contentView.bounds.maxY) < 1)

    window.setContentSize(NSSize(width: 900, height: 700))
    try await settle()
    #expect(abs(last + 12 - controller.scroll.contentView.bounds.maxY) < 1)
  }

  @Test
  func theArrowKeysMoveFromMessageToMessage() async throws {
    controller.submit(input(chat(turns: 30)))
    try await settle()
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

  @Test
  func aRowAskedForBeforeItIsBuiltIsShownWhenItComes() async throws {
    var asked = input(chat(turns: 60))
    controller.submit(asked)
    model.scrollToRow("61.prompt", 0)
    asked.transcript = chat(turns: 90).transcript
    controller.submit(asked)
    try await settle()
    try await settle()
    let index = try #require(controller.rows.firstIndex { $0.id == "61.prompt" })
    #expect(abs(controller.table.rect(ofRow: index).minY - place) < 1)
  }

  @Test
  func anArrivingAnswerKeepsItsEndInView() async throws {
    for words in stride(from: 5, through: 400, by: 40) {
      controller.submit(input(chat(turns: 6, last: String(repeating: "word ", count: words))))
      try await settle()
      #expect(abs(distanceToEnd) < 1)
    }
  }

  @Test
  func aReaderFurtherUpIsNotMovedByNewText() async throws {
    controller.submit(input(chat(turns: 40)))
    try await settle()
    scroll(to: 1500)
    try await settle()
    #expect(!model.isAtBottom)
    let row = controller.table.row(at: NSPoint(x: 1, y: place))
    let id = controller.rows[row].id
    let offset = place - controller.table.rect(ofRow: row).minY
    controller.submit(input(chat(turns: 40, last: String(repeating: "word ", count: 900))))
    try await settle()
    let now = try #require(controller.rows.firstIndex { $0.id == id })
    #expect(abs(place - controller.table.rect(ofRow: now).minY - offset) < 1)

    model.scrollToBottom()
    try await settle()
    #expect(abs(distanceToEnd) < 1)
    #expect(model.isAtBottom)
  }

  @Test
  func aCardThatGrowsGetsTheRoomItNeeds() async throws {
    let growing = Growing()
    controller.makeRow = { row in
      AnyView(GrowingRow(growing: growing, isTall: row.id == "3.actions"))
    }
    controller.submit(input(chat(turns: 4)))
    try await settle()
    let row = try #require(controller.rows.firstIndex { $0.id == "3.actions" })
    #expect(controller.table.rect(ofRow: row).height == 30 + controller.rows[row].gap)
    growing.isOpen = true
    try await settle()
    #expect(controller.table.rect(ofRow: row).height == 200 + controller.rows[row].gap)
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
