import Foundation
import Testing

@testable import graphcode

@Suite
struct NodActivityTests {
  private func rows(_ log: NodLog, folds: [String: Bool] = [:]) -> [NodRow] {
    NodRowBuilder().update(
      NodRowInput(
        transcript: log.transcript, showsCompacted: false, folds: folds, hasAfterTurn: false,
        style: NodMarkdownStyle())
    ).rows
  }

  private func work() -> NodLog {
    var log = NodLog()
    log.session()
    log.user("Read both", id: "u1")
    log.turn(1)
    log.tool("a", turn: 1, tool: "Read", title: "Read README.md", summary: "146 lines", ms: 200)
    log.tool("b", turn: 1, tool: "Read", title: "Read README.md", summary: "146 lines", ms: 200)
    log.tool("c", turn: 1, tool: "Bash", title: "make test", status: nil)
    return log
  }

  @Test
  func stepsAreOpenWhileNodWorksAndFoldWhenTheAnswerStarts() {
    var log = work()
    #expect(
      rows(log).map(\.id) == ["1.prompt", "1.act:tool:a", "1.tool:a", "1.tool:b", "1.tool:c.now"])
    log.add("toolResult", ["callID": "c", "status": "ok", "summary": "exit 0", "durationMs": 900])
    log.say("Both read.", turn: 1, id: "m1", final: false)
    #expect(rows(log).map(\.id) == ["1.prompt", "1.act:tool:a", "1.m1.0", "1.status"])
    let opened = rows(log, folds: ["1.act:tool:a": true])
    #expect(opened.map(\.id).contains("1.tool:c"))
  }

  @Test
  func aFailureStaysInViewUnderTheFoldedLine() {
    var log = work()
    log.add(
      "toolResult",
      ["callID": "c", "status": "error", "summary": "exit 65", "output": "** TEST FAILED **"])
    log.say("Fixing it.", turn: 1, id: "m1")
    let shown = rows(log)
    #expect(shown.map(\.id) == ["1.prompt", "1.act:tool:a", "1.tool:c", "1.m1.0", "1.status"])
    guard case .step(let step, let isOpen) = shown[2].content else {
      Issue.record("expected the failed step")
      return
    }
    #expect(step.isFailed && isOpen)
    let folded = rows(log, folds: ["1.tool:c": false])
    guard case .step(_, false) = folded[2].content else {
      Issue.record("a person can fold a failure")
      return
    }
  }

  @Test
  func aFoldChangesOnlyItsOwnTurn() {
    var log = work()
    log.say("Done.", turn: 1, id: "m1")
    log.endTurn(1)
    log.turn(2)
    log.tool("d", turn: 2, tool: "Read", title: "Read B.swift")
    log.say("Read.", turn: 2, id: "m2")
    log.endTurn(2)
    let builder = NodRowBuilder()
    var input = NodRowInput(
      transcript: log.transcript, showsCompacted: false, hasAfterTurn: false,
      style: NodMarkdownStyle())
    let first = builder.update(input).rows
    input.folds = ["2.act:tool:d": true]
    let update = builder.update(input)
    #expect(update.keep == first.firstIndex { $0.turn == 2 })
    #expect(update.rows.map(\.id).contains("2.tool:d"))
  }

  @Test
  func theLineNamesWhatWasDone() {
    var log = NodLog()
    log.turn(1)
    log.tool("a", turn: 1, tool: "view", title: "Read A.swift", ms: 100)
    log.tool("b", turn: 1, tool: "Grep", title: "Search \"x\"", ms: 100)
    log.tool("c", turn: 1, tool: "Grep", title: "Search \"y\"", ms: 100)
    log.tool("d", turn: 1, tool: "mcp__graphcode__siblings", title: "Use siblings")
    log.say("Done.", turn: 1, id: "m1")
    guard case .activity(let activity) = NodChatPresentation.blocks(for: log.transcript.turns[0])[0]
    else {
      Issue.record("expected steps")
      return
    }
    #expect(activity.line == "Read 1 file, searched twice, listed loops, 7s")
  }

  @Test
  func anEditAndTheCallThatMadeItAreOneStep() {
    var log = NodLog()
    log.turn(1)
    log.tool("e", turn: 1, tool: "Edit", title: "Edit A.swift")
    log.hunk(
      "h", turn: 1, file: "Sources/A.swift", header: "@@", diff: "+a", added: 1, removed: 0,
      auto: true)
    log.tool("x", turn: 1, tool: "Bash", title: "ls")
    log.hunk(
      "k", turn: 1, file: "Sources/B.swift", header: "@@", diff: "+a", added: 1, removed: 0,
      auto: true)
    log.tool("f", turn: 1, tool: "Edit", title: "Edit B.swift")
    guard case .activity(let activity) = NodChatPresentation.blocks(for: log.transcript.turns[0])[0]
    else {
      Issue.record("expected steps")
      return
    }
    #expect(activity.steps.map(\.id) == ["tool:e", "tool:x", "tool:f"])
    #expect(activity.steps.map(\.edits.count) == [1, 0, 1])
  }

  @Test
  func outputIsCutWhereItMattersLeast() throws {
    let text = (1...40).map { "line \($0)" }.joined(separator: "\n")
    let passed = try #require(NodStepOutput(text, isFailed: false, showsAll: false))
    #expect(passed.text.hasPrefix("line 1\n") && passed.hiddenLines == 28)
    let failed = try #require(NodStepOutput(text, isFailed: true, showsAll: false))
    #expect(failed.text.hasSuffix("line 40") && failed.hiddenLines == 34 && failed.keepsEnd)
    let all = try #require(NodStepOutput(text, isFailed: true, showsAll: true))
    #expect(all.text == text && all.hiddenLines == 0)
    #expect(NodStepOutput("  \n", isFailed: false, showsAll: false) == nil)
    #expect(
      NodStepOutput("\u{1B}[31mred\u{1B}[0m", isFailed: false, showsAll: false)?.text == "red")
  }
}
