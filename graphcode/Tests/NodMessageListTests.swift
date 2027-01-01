import AppKit
import ComposableArchitecture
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
      transcript: log.transcript, hasAfterTurn: false,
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
  /// How far each row that is in view stands from the top of the window. `place` also changes when
  /// a row out of sight is measured, which nobody sees.
  private var onScreen: [String: CGFloat] {
    let visible = controller.table.rows(in: controller.scroll.contentView.bounds)
    return Dictionary(
      uniqueKeysWithValues: (visible.lowerBound..<visible.upperBound).map { index in
        (controller.rows[index].id, controller.table.rect(ofRow: index).minY - place)
      })
  }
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

  // MARK: A chat that was shortened

  private func words(_ rows: [NodRow]) -> String { rows.map { "\($0.id) \($0.content)" }.joined() }

  @Test
  func aShortenedChatLooksAsBefore() {
    var log = chat(turns: 40)
    let before = NodRowBuilder().allRows(input(log))
    log.add("compacted", ["fromTurn": 1, "throughTurn": 39])
    let after = NodRowBuilder().allRows(input(log))
    #expect(after.map(\.id) == before.map(\.id))
    #expect(after.first?.id == "1.prompt")
    let reopened = NodRowBuilder()
    _ = reopened.update(input(log), lastTurns: 24)
    #expect(reopened.update(input(log)).rows.first?.id == "1.prompt")
    #expect(!words(after).lowercased().contains("shorten"))
    #expect(!words(after).lowercased().contains("compact"))
  }

  @Test
  func onlyATypedCompactIsAnswered() {
    var log = chat(turns: 3)
    let builder = NodRowBuilder()
    let before = builder.allRows(input(log))
    log.add("compacted", ["fromTurn": 1, "throughTurn": 2, "isAsked": true])
    let added = builder.allRows(input(log)).filter { row in !before.contains { $0.id == row.id } }
    #expect(added.map(\.id) == ["3.compacted"])
  }

  @Test(arguments: [true, false])
  func nothingMovesWhenTheChatIsShortened(isAtEnd: Bool) async throws {
    var log = chat(turns: 300)
    controller.submit(input(log))
    #expect(await eventually { shows(turns: 300) && abs(distanceToEnd) < 1 })
    if !isAtEnd {
      scroll(to: 9_000)
      #expect(await eventually { !model.isAtBottom })
    }
    try await Task.sleep(for: .milliseconds(300))
    let (rows, seen) = (controller.rows.map(\.id), onScreen)
    #expect(!seen.isEmpty)
    log.add("compacted", ["fromTurn": 1, "throughTurn": 299])
    controller.submit(input(log))
    var moved: [String: CGFloat] = [:]
    for _ in 0..<50 {
      try await Task.sleep(for: .milliseconds(10))
      controller.table.layoutSubtreeIfNeeded()
      for (row, top) in seen {
        let index = controller.rows.firstIndex { $0.id == row }
        let now = index.map { controller.table.rect(ofRow: $0).minY - self.place }
        let distance = now.map { $0 - top } ?? .infinity
        if abs(distance) >= 1 { moved[row] = distance }
      }
    }
    #expect(moved.isEmpty, "rows that moved on screen, and how far")
    #expect(controller.rows.map(\.id) == rows)
    #expect(model.isAtBottom == isAtEnd)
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

extension NodMessageListTests {
  @Test
  func aQuestionHasItsButtonsAboveItAndTheAnswerHasThemBetweenTheTwo() async throws {
    await openWithBar(turns: 30)
    #expect(controller.bar.host.isHidden, "nothing is shown until the pointer comes")
    let question = frame("29.prompt")
    let gap = try #require(controller.rows.first { $0.id == "29.prompt" }).gap
    point(question.minY + gap + 5)
    #expect(controller.bar.row?.id == "29.prompt")
    #expect(!controller.bar.host.isHidden)
    let above = bar
    #expect(above.minY >= question.minY)
    #expect(abs(above.maxY - (question.minY + gap - NodPromptBand.barInset)) < 1)
    #expect(abs(above.maxX - controller.trailingEdge) < 1)
    point(above.midY)
    #expect(controller.bar.row?.id == "29.prompt", "the way to a button keeps the buttons")
    #expect(bar == above)

    point(question.maxY + 20)
    #expect(controller.bar.row?.id == "29.actions")
    let between = bar
    #expect(abs(between.maxY - question.maxY) < 1)
    #expect(abs(between.maxX - controller.trailingEdge) < 1)
    point(between.midY)
    #expect(controller.bar.row?.id == "29.actions", "the way to a button keeps the buttons")

    controller.hover(nil)
    controller.placeBar()
    #expect(controller.bar.host.isHidden)
  }

  @Test
  func fromAQuestionToItsAnswerTheButtonsChangePlaceOnce() async throws {
    await openWithBar(turns: 30)
    let question = frame("29.prompt")
    let answer = frame("29.actions")
    func way(_ places: [CGFloat]) -> [String] {
      places.reduce(into: []) { seen, place in
        point(place)
        let now = controller.bar.host.isHidden ? "none" : controller.bar.row?.id ?? "none"
        if seen.last != now { seen.append(now) }
      }
    }
    let down = Array(stride(from: question.minY + 1, to: answer.maxY, by: 1))
    #expect(way(down) == ["29.prompt", "29.actions"])
    #expect(way(down.reversed()) == ["29.actions", "29.prompt"])

    let edge = question.maxY - NodPromptBand.barHeight
    point(question.minY + 45)
    #expect(way([edge - 1, edge + 1, edge - 1, edge + 1]) == ["29.prompt"])
    point(question.maxY + 20)
    #expect(way([question.maxY + 1, question.maxY - 1, question.maxY + 1]) == ["29.actions"])
  }

  @Test
  func theButtonsOfALongQuestionLeaveWithItsStart() async throws {
    controller.makeRow = { row in
      AnyView(Text(row.id).frame(height: row.id == "1.prompt" ? 1200 : 30))
    }
    await openWithBar(turns: 1)
    let question = frame("1.prompt")
    scroll(to: question.minY)
    point(question.minY + 300)
    #expect(controller.bar.row?.id == "1.prompt")
    #expect(!controller.bar.host.isHidden)
    #expect(bar.maxY < question.minY + NodTokens.Space.xxxl)

    scroll(to: question.minY + 300)
    point(question.minY + 400)
    #expect(controller.bar.host.isHidden, "they would stand on the question's own words")
  }

  // MARK: What stands under the buttons

  private func picture() throws -> NSBitmapImageRep {
    window.displayIfNeeded()
    let view = controller.scroll
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep
  }

  /// Whether anything is drawn there. The list has no ground of its own.
  private func isDrawn(_ place: NSRect, in rep: NSBitmapImageRep) -> Bool {
    let scale = CGFloat(rep.pixelsWide) / controller.scroll.bounds.width
    let top =
      controller.scroll.isFlipped ? place.minY : controller.scroll.bounds.height - place.maxY
    for y in Int(top * scale)..<Int((top + place.height) * scale) {
      for x in Int(place.minX * scale)..<Int(place.maxX * scale)
      where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.01 {
        return true
      }
    }
    return false
  }

  private func everyKindOfMessage() -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-700))
    log.session()
    log.offers("editMessage")
    let words = String(repeating: "words that reach the right edge of the column ", count: 9)
    let asked = ["hi", words, "Show me a table", "And the code", "Old"]
    let said = [
      "Hi!", words, "| A | B |\n|---|---|\n| 1 | 2 |", "```swift\nlet a = 1\n```", "Old answer",
    ]
    for turn in 1...asked.count {
      log.user(asked[turn - 1], id: "u\(turn)")
      log.turn(turn)
      log.say(said[turn - 1], turn: turn, id: "m\(turn)")
      log.endTurn(turn, mark: "k\(turn)")
    }
    log.rewound(from: 5, through: 5)
    log.user("New words", id: "u6")
    log.turn(6)
    log.tool("t1", turn: 6, tool: "Bash", title: "swift test")
    log.say("All pass.", turn: 6, id: "m6")
    log.endTurn(6)
    log.turn(7, origin: "timer")
    log.say(words, turn: 7, id: "m7")
    log.endTurn(7)
    return log
  }

  @Test(arguments: [("wide", 900.0), ("narrow", 420.0)])
  func theButtonsStandOnEmptyGround(_ name: String, _ width: Double) async throws {
    let log = everyKindOfMessage()
    drawRows(of: log)
    window.setContentSize(NSSize(width: width, height: 2600))
    controller.setSize(width: width, scale: 1)
    controller.submit(input(log))
    #expect(await eventually { controller.rows.last?.id == "7.actions" })
    for _ in 0..<6 {
      controller.table.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    controller.hover(nil)
    controller.placeBar()
    let bare = try picture()

    let parts = controller.rows.filter(\.hasBar).map(\.part)
    #expect(parts.count == 11, "five questions and six answers")
    for part in parts {
      controller.hover(part)
      controller.placeBar()
      #expect(!controller.bar.host.isHidden)
      let place = controller.bar.host.frame
      #expect(place.width > 60 && place.height > 20)
      #expect(!isDrawn(place, in: bare), "\(part) has something under its buttons")
      try await Task.sleep(for: .milliseconds(40))
      let shot = try picture()
      #expect(isDrawn(place, in: shot), "\(part) shows no buttons")
      let kind = part.isPrompt ? "question" : "answer"
      try save(shot, "buttons-\(name)-\(part.turn)-\(kind)")
    }
  }

  // MARK: The column

  @Test
  func theColumnIsAsWideForEverythingAndNarrowPanesAreAsBefore() {
    #expect(NodTokens.Width.column(forPane: 1600) == 740)
    #expect(NodTokens.Width.column(forPane: 820) == 740)
    #expect(NodTokens.Width.column(forPane: 819) == 739)
    #expect(NodTokens.Width.column(forPane: 600) == 544)
    #expect(NodTokens.Width.column(forPane: 420) == 388)
    #expect(NodTokens.Width.paragraph == NodTokens.Width.block)
  }

  @Test(arguments: [("wide", 1200.0), ("split", 700.0), ("narrow", 420.0)])
  func nothingStandsOutsideTheColumn(_ name: String, _ width: Double) async throws {
    var log = NodLog(startingAt: Date().addingTimeInterval(-60))
    log.session()
    log.user("Compare them", id: "u1")
    log.turn(1)
    let long = String(repeating: "let aLongName = anotherLongName + 1; ", count: 6)
    log.say(
      """
      A paragraph that is long enough to reach the end of its line, so that its edge can be seen \
      beside the edges of the tables and of the code under it, in every pane.

      | File | Lines | State | Owner | Note |
      |---|---|---|---|---|
      | NodWorkCards.swift | 565 | Needs work | Design | Tool calls, edits, plans and approvals \
      all live here. Split it before the next change. |
      | NodComposerView.swift | 529 | Fine | Nobody | Already has both menus. |

      | Configuration | Implementation | Responsibility | Synchronization | Representation \
      | Internationalization | Documentation | Compatibility |
      |---|---|---|---|---|---|---|---|
      | Straightforward | Unconditionally | Administration | Simultaneously | Characteristics \
      | Misunderstanding | Recommendation | Disproportionate |

      ```swift
      \(long)
      ```

      ```diff
      -\(long)
      +\(long)
      ```
      """, turn: 1, id: "m1")
    log.endTurn(1)
    drawRows(of: log)
    window.setContentSize(NSSize(width: width, height: 1500))
    controller.setSize(width: width, scale: 1)
    controller.submit(input(log))
    #expect(await eventually { controller.rows.last?.id == "1.actions" })
    for _ in 0..<6 {
      controller.table.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let shot = try picture()
    let height = controller.scroll.bounds.height
    let start = controller.trailingEdge - NodTokens.Width.column(forPane: width)
    #expect(isDrawn(NSRect(x: start, y: 0, width: 200, height: height), in: shot))
    #expect(!isDrawn(NSRect(x: 0, y: 0, width: start - 1, height: height), in: shot))
    let end = controller.trailingEdge + 1
    #expect(!isDrawn(NSRect(x: end, y: 0, width: width - end, height: height), in: shot))
    try save(shot, "column-\(name)")
  }

  private func drawRows(of log: NodLog) {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(filePath: "/tmp/nod-look-unused"),
      loopTitle: "Shortcuts", loopType: .sketch)
    state.transcript = log.transcript
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
      $0.nodFiles.list = { _ in [] }
    }
    controller.makeRow = { [model] in
      AnyView(NodRowView(row: $0, store: store, list: model, projectName: "graphcode"))
    }
    controller.bar.make = { [model] in
      AnyView(NodRowBar(row: $0, store: store, list: model, style: NodMarkdownStyle()))
    }
  }

  @Test
  func openingAFoldInALongChatNeverOverlapsRowsAboveIt() async throws {
    var current = input(longChatWithFold())
    controller.makeRow = Self.variedHeights
    controller.submit(current)
    #expect(await eventually { shows(turns: 200) && abs(distanceToEnd) < 1 })

    let promptIndex = try #require(controller.rows.firstIndex { $0.id == "195.prompt" })
    scroll(to: controller.table.rect(ofRow: promptIndex).minY)
    #expect(await eventually { !model.isAtBottom })
    controller.table.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    let promptScreenTop = controller.table.rect(ofRow: promptIndex).minY - place

    let activityID = try #require(controller.rows.first { $0.id.hasPrefix("195.act:") }?.id)
    current.folds[activityID] = true
    controller.submit(current)
    #expect(await eventually { controller.rows.contains { $0.id == "195.thought:th195" } })
    controller.table.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    #expect(misalignedRowViews().isEmpty)
    #expect(overlappingRowViews() == 0)
    let promptNow = controller.table.rect(ofRow: promptIndex).minY - place
    #expect(abs(promptNow - promptScreenTop) < 1)
  }

  private func longChatWithFold() -> NodLog {
    var log = NodLog()
    log.session()
    for turn in 1...200 {
      log.user("Question \(turn)", id: "u\(turn)")
      log.turn(turn)
      if turn == 195 {
        log.add(
          "thinking",
          [
            "turn": turn, "thinkingID": "th195",
            "delta": "**Investigating**\n\nChecking the layout.", "final": true,
            "durationMs": 5_000,
          ])
      }
      let text =
        turn % 3 == 0
        ? "```swift\n" + String(repeating: "let line = 1\n", count: 25) + "```"
        : "Short answer \(turn)."
      log.say(text, turn: turn, id: "m\(turn)")
      log.endTurn(turn)
    }
    return log
  }

  private static func variedHeights(_ row: NodRow) -> AnyView {
    let height: CGFloat =
      switch row.content {
      case .prompt: 140
      case .activity: 22
      case .step: 34
      case .code: 500
      default: 30
      }
    return AnyView(Text(row.id).frame(height: height))
  }

  private func misalignedRowViews() -> [String] {
    var misaligned: [String] = []
    controller.table.enumerateAvailableRowViews { rowView, index in
      let expected = controller.table.rect(ofRow: index)
      let yDiff = abs(rowView.frame.minY - expected.minY)
      let hDiff = abs(rowView.frame.height - expected.height)
      if yDiff > 0.5 || hDiff > 0.5 {
        misaligned.append("\(controller.rows[index].id): \(rowView.frame) vs \(expected)")
      }
    }
    return misaligned
  }

  private func overlappingRowViews() -> Int {
    let visible = controller.table.subviews.compactMap { $0 as? NSTableRowView }
      .filter { !$0.isHidden }
    var overlaps = 0
    for first in 0..<visible.count {
      for second in (first + 1)..<visible.count {
        let overlap = visible[first].frame.intersection(visible[second].frame)
        if !overlap.isNull && overlap.height > 0.5 { overlaps += 1 }
      }
    }
    return overlaps
  }

  private func save(_ shot: NSBitmapImageRep, _ name: String) throws {
    let folder = URL(filePath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(shot.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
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
