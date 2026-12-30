import AppKit
import Testing

@testable import graphcode

/// A drag that goes from text onto a table, or from a table onto text, takes both.
@Suite(.serialized) @MainActor
struct NodTableDragTests {
  @Test
  func aDragFromTheTextAboveGoesOntoTheTable() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("counted", 0), to: hand.cell(1, 1))
    #expect(await eventually { (try? hand.wholeRows()) == [0, 1] })
    #expect(try hand.text(0).hasPrefix("counted once"))
    #expect(try hand.text(0).hasSuffix("the rule."))
  }

  @Test
  func aDragFromTheTextBelowGoesOntoTheTable() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("under", 2), to: hand.cell(1, 1))
    #expect(await eventually { (try? hand.wholeRows()) == [1, 2] })
    #expect(try hand.text(2) == "Words ")
  }

  @Test
  func oneDragTakesTextTableAndText() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("counted", 0), to: hand.word("under", 2))
    #expect(await eventually { (try? hand.wholeRows()) == [0, 1, 2] })
    #expect(try hand.text(0).hasPrefix("counted once"))
    #expect(try hand.text(2) == "Words ")
  }

  @Test
  func aDragFromTheTableGoesOntoTheText() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(2, 1), to: hand.word("under", 2))
    #expect(await eventually { (try? hand.wholeRows()) == [2] })
    #expect(try hand.text(2) == "Words ")
  }

  @Test
  func aDragThatBeginsOnTheHeaderTakesRows() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(-1, 0), to: hand.cell(1, 1))
    #expect(await eventually { (try? hand.wholeRows()) == [0, 1] })
  }

  @Test
  func aDragCanBeginOnALinkInATable() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(1, 1), to: hand.cell(2, 2))
    let grid = try hand.view(NodTableGrid.self, 1)
    #expect(grid.isSelected(row: 1, column: 1) && grid.isSelected(row: 2, column: 2))
    #expect(hand.opened.isEmpty)
  }

  @Test
  func aDragInsideTheTableStillTakesCells() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.cell(0, 0), to: hand.cell(1, 1))
    let grid = try hand.view(NodTableGrid.self, 1)
    #expect(grid.isSelected(row: 1, column: 1) && !grid.isSelected(row: 1, column: 2))
    #expect(try hand.wholeRows().isEmpty)
  }

  @Test
  func aDragInsideTheTextStaysThere() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.drag(from: hand.word("paid", 0), to: hand.word("counted", 0))
    #expect(try hand.text(0) == "paid request is ")
    #expect(hand.window.firstResponder is NodTextView)
    #expect(try hand.wholeRows().isEmpty)
  }

  @Test
  func aClickStillOpensLinks() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.click(hand.word("the rule", 0))
    try hand.click(hand.cell(1, 1))
    #expect(hand.opened == ["https://graphcode.app/rule", "https://graphcode.app/gate"])
  }

  @Test
  func doubleAndTripleClicksTakeAWordAndAParagraph() async throws {
    let hand = NodDragHand()
    try await hand.settle()
    try hand.click(hand.word("paid", 0), clicks: 2)
    #expect(try hand.text(0) == "paid")
    try hand.click(hand.word("under", 2), clicks: 3)
    #expect(try hand.text(2) == "Words under the table.")
  }
}
