import Foundation
import SwiftUI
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

  private func activity(_ log: NodLog, at index: Int = 0) throws -> NodActivity {
    let blocks = NodChatPresentation.blocks(for: try #require(log.transcript.turns.last))
    let all = blocks.compactMap { block in
      if case .activity(let activity) = block { return activity } else { return nil }
    }
    return try #require(all.indices.contains(index) ? all[index] : nil)
  }

  private func begun() -> NodLog {
    var log = NodLog()
    log.session(engine: "antigravity")
    log.user("Go", id: "u1")
    log.turn(1)
    return log
  }

  @Test
  func oneLineSaysWhatNodDoesAndTheSameLineSumsItUp() throws {
    var log = work()
    let running = rows(log)
    #expect(running.map(\.id) == ["1.prompt", "1.act:tool:a"])
    #expect(try activity(log).line == "Running make test")
    log.add("toolResult", ["callID": "c", "status": "ok", "summary": "exit 0", "durationMs": 900])
    #expect(rows(log).map(\.id) == running.map(\.id))
    #expect(try activity(log).line == "Working")
    log.think("t", turn: 1, "Hm", final: false)
    #expect(rows(log).map(\.id) == running.map(\.id))
    #expect(try activity(log).line == "Thinking")
    log.say("Both read.", turn: 1, id: "m1", final: false)
    let done = rows(log)
    #expect(done.map(\.id) == ["1.prompt", "1.act:tool:a", "1.m1.0", "1.status"])
    #expect(done[1].gap == running[1].gap)
    #expect(try activity(log).line == "Read 1 file, ran 1 command, 5s")
  }

  @Test
  func whatIsOpenedStaysOpenAndNothingElseOpens() throws {
    var log = work()
    let folds = ["1.act:tool:a": true]
    let steps = ["1.tool:a", "1.tool:b", "1.tool:c"]
    #expect(rows(log, folds: folds).map(\.id) == ["1.prompt", "1.act:tool:a"] + steps)
    log.add("toolResult", ["callID": "c", "status": "error", "summary": "exit 65"])
    log.say("Fixing it.", turn: 1, id: "m1")
    #expect(!rows(log).map(\.id).contains { steps.contains($0) })
    let opened = rows(log, folds: folds).filter { steps.contains($0.id) }
    #expect(opened.count == 3)
    for (index, row) in opened.enumerated() {
      guard case .step(_, let isOpen, let place) = row.content else {
        Issue.record("expected a step")
        continue
      }
      #expect(!isOpen)
      #expect(place == NodFramePlace(isFirst: index == 0, isLast: index == 2))
    }
    let failure = try activity(log).parts.filter(\.isFailure)
    #expect(failure.map(\.text) == ["1 failed"])
  }

  @Test
  func thoughtsQuestionsPermissionsAndMessagesDoNotCutTheLine() throws {
    var log = begun()
    log.think("t1", turn: 1, "First", ms: 1_000)
    log.tool("a", turn: 1, tool: "Bash", title: "make test", status: nil)
    log.ask("p1", subject: "make test", reason: "It runs a program")
    log.add("permissionResolved", ["askID": "p1", "decision": "alwaysAllow"])
    log.add("toolResult", ["callID": "a", "status": "ok", "summary": "exit 0"])
    log.question("q1", turn: 1, [("Which one?", false, ["A", "B"])])
    log.add(
      "questionResolved",
      ["askID": "q1", "answers": [["questionID": "q0", "choices": ["A"]]], "stopped": false])
    log.add("mailSent", ["messageID": "x", "toNodeID": UUID().uuidString, "text": "Done"])
    log.decided("rm -rf /", decision: "deny", reason: "It deletes files")
    log.say("Done.", turn: 1, id: "m1")
    log.endTurn(1)
    let blocks = NodChatPresentation.blocks(for: try #require(log.transcript.turns.last))
    #expect(blocks.map(\.id) == ["act:thought:t1", "text:m1"])
    let activity = try activity(log)
    #expect(
      activity.steps.map(\.id) == [
        "thought:t1", "tool:a", "question:q1", "sent:x", activity.steps.last?.id ?? "",
      ])
    #expect(activity.steps[1].permissions.map { $0.words(.antigravity) } == ["allowed by you"])
    #expect(
      activity.parts.prefix(4).map(\.text) == [
        "Ran 1 command", "asked 1 question", "sent 1 message", "1 refused",
      ])
  }

  @Test
  func aRefusedCommandDidNotFail() throws {
    var log = begun()
    log.tool("a", turn: 1, tool: "Bash", title: "make clean", status: nil)
    log.ask("p1", subject: "make clean", reason: "")
    log.add("permissionResolved", ["askID": "p1", "decision": "deny"])
    log.add("toolResult", ["callID": "a", "status": "error", "summary": "The person refused"])
    log.say("All right.", turn: 1, id: "m1")
    let activity = try activity(log)
    #expect(activity.steps.count == 1 && activity.steps[0].title == "Did not run: make clean")
    #expect(activity.parts.first?.text == "1 refused" && !activity.parts.contains { $0.isFailure })
  }

  @Test
  func aPermissionIsForTheCallThatWasOpen() throws {
    var log = begun()
    let long = "make " + String(repeating: "part ", count: 30)
    log.tool("a", turn: 1, tool: "Bash", title: "make test")
    log.pass(5)
    log.tool("b", turn: 1, tool: "Bash", title: "make test", status: nil)
    log.tool("c", turn: 1, tool: "Bash", title: String(long.prefix(79)) + "…", status: nil)
    log.add(
      "permissionDecided",
      [
        "kind": "shell", "subject": long, "decision": "allow", "reason": "It builds",
        "by": "provider",
      ])
    log.ask("p1", subject: "make test", reason: "")
    log.add("permissionResolved", ["askID": "p1", "decision": "allowOnce"])
    let steps = try activity(log).steps
    #expect(steps.map(\.permissions.count) == [0, 1, 1])
    #expect(steps[2].permissions[0].words(.antigravity) == "allowed by Antigravity")
    #expect(steps[2].command == long)
  }

  @Test
  func cardsStandUnderTheLineAndTakeNoStepsFromIt() throws {
    var log = work()
    log.checklist("l1", turn: 1, [("Read", "current")])
    log.ask("p1", subject: "make test", reason: "")
    #expect(
      rows(log).map(\.id) == ["1.prompt", "1.act:tool:a", "1.list:l1", "1.ask:p1"])
    let now = try #require(try activity(log).now)
    #expect(now.text == "Waiting for your answer" && now.since == nil)
    log.add("permissionResolved", ["askID": "p1", "decision": "allowOnce"])
    #expect(rows(log).map(\.id) == ["1.prompt", "1.act:tool:a", "1.list:l1"])
    #expect(try activity(log).line == "Running make test")
  }

  @Test
  func aTurnWithoutStepsSaysWhatItDoesToo() {
    var log = begun()
    #expect(rows(log).map(\.id) == ["1.prompt", "1.status"])
    log.think("t", turn: 1, "Hm", final: false)
    #expect(rows(log).map(\.id) == ["1.prompt", "1.status"])
    log.think("t", turn: 1, "", ms: 100)
    #expect(rows(log).map(\.id) == ["1.prompt", "1.act:thought:t"])
  }

  @Test
  func theWaitingForThePersonIsNotCounted() throws {
    var log = begun()
    log.tool("a", turn: 1, tool: "Bash", title: "make test", status: nil)
    log.ask("p1", subject: "make test", reason: "")
    log.pass(1_000)
    log.add("permissionResolved", ["askID": "p1", "decision": "allowOnce"])
    let since = try #require(try activity(log).now?.since)
    let now = try #require(log.records.last?.at)
    #expect(now.timeIntervalSince(since) == 1)
    log.add(
      "toolResult", ["callID": "a", "status": "ok", "summary": "exit 0", "durationMs": 1_003_000])
    log.question("q1", turn: 1, [("Which one?", false, ["A", "B"])])
    log.pass(500)
    log.add("questionResolved", ["askID": "q1", "answers": [], "stopped": false])
    log.tool("b", turn: 1, tool: "Bash", title: "ls")
    log.say("Done.", turn: 1, id: "m1")
    let done = try activity(log)
    #expect(done.steps[0].milliseconds == 2_000)
    #expect(done.seconds == 5)
  }

  @Test
  func workBesideAQuestionIsCounted() throws {
    var log = begun()
    log.tool("a", turn: 1, tool: "Bash", title: "make test", status: nil)
    log.question("q1", turn: 1, [("Which one?", false, ["A", "B"])])
    #expect(try activity(log).line == "Running make test")
    log.pass(60)
    log.add("questionResolved", ["askID": "q1", "answers": [], "stopped": false])
    log.add("toolResult", ["callID": "a", "status": "ok", "summary": "exit 0"])
    #expect(try activity(log).seconds == 63)
  }

  @Test
  func severalAtOnceAreOneLine() throws {
    var log = begun()
    for id in ["a", "b", "c"] {
      log.tool(id, turn: 1, tool: "Bash", title: "make \(id)", status: nil)
    }
    let activity = try activity(log)
    #expect(activity.line == "Running make c and 2 more")
    #expect(activity.now?.since == activity.steps[0].tool?.startedAt)
  }

  @Test
  func thoughtsAloneReadAsBefore() throws {
    var log = begun()
    log.think("t1", turn: 1, "", ms: 4_000)
    log.say("Done.", turn: 1, id: "m1")
    let activity = try activity(log)
    #expect(activity.line == "Thought for 4s" && !activity.canOpen)
  }

  @Test
  func anEditThatWasNotTakenIsNotCountedAsOne() throws {
    var log = begun()
    log.tool("e", turn: 1, tool: "Edit", title: "Edit A.swift")
    log.hunk("h", turn: 1, file: "Sources/A.swift", header: "@@", diff: "+a", added: 1, removed: 0)
    log.add("hunkResolved", ["hunkID": "h", "decision": "reject"])
    log.say("All right.", turn: 1, id: "m1")
    #expect(try activity(log).parts.first?.text == "1 refused")
  }
}

extension NodActivityTests {
  @Test
  func theLineSpeaksInTheAgentsOwnWords() throws {
    var log = begun()
    let command = "make format\ngit commit -s"
    log.tool(
      "a", turn: 1, tool: "Bash", title: "make format git commit -s", status: nil,
      purpose: "Final format check", command: command)
    #expect(try activity(log).line == "Final format check")
    log.ask("p1", subject: command, reason: "")
    guard case .permission(let ask) = log.transcript.openCard else {
      Issue.record("expected a question")
      return
    }
    #expect(ask.subject == command)
    #expect(try activity(log).line == "Waiting for your answer")
    log.add("permissionResolved", ["askID": "p1", "decision": "allowOnce"])
    log.add("toolResult", ["callID": "a", "status": "ok", "summary": "exit 0"])
    log.think("t", turn: 1, "Good", ms: 1_000)
    var one = log
    one.say("Done.", turn: 1, id: "m1")
    let single = try activity(one)
    #expect(single.parts.first?.text == "Final format check")
    #expect(single.steps[0].title == "Final format check" && single.steps[0].command == command)
    #expect(single.steps[0].permissions.count == 1)
    #expect(single.steps[0].searchTexts() == ["Final format check", command])
    log.tool("b", turn: 1, tool: "Bash", title: "ls", purpose: "Look around")
    log.say("Done.", turn: 1, id: "m1")
    #expect(try activity(log).parts.first?.text == "Ran 2 commands")
  }

  @Test
  func anOpenedStepHasItsWholeCommandAndOnlyItsOwnQuestion() throws {
    let start = "echo " + String(repeating: "x", count: 80)
    var log = begun()
    for id in ["a", "b"] {
      log.tool(
        id, turn: 1, tool: "Bash", title: String(start.prefix(79)) + "…", status: nil,
        command: "\(start)\n\(id)")
    }
    log.ask("p1", subject: "\(start)\nb", reason: "")
    log.add("permissionResolved", ["askID": "p1", "decision": "allowOnce"])
    let steps = try activity(log).steps
    #expect(steps.map(\.command) == ["\(start)\na", "\(start)\nb"])
    #expect(steps.map(\.permissions.count) == [0, 1])
  }

  @Test
  func onlyAnAllowedQuestionHasACheckmark() throws {
    for (decision, symbol, words) in [
      ("allowOnce", "checkmark", "allowed by you"), ("deny", "xmark", "refused by you"),
      (nil, "clock", "not answered"),
    ] {
      var log = begun()
      log.tool("a", turn: 1, tool: "Bash", title: "make", status: nil)
      log.ask("p1", subject: "make", reason: "")
      if let decision {
        log.add("permissionResolved", ["askID": "p1", "decision": decision])
      }
      log.endTurn(1)
      let permission = try #require(try activity(log).steps.first?.permissions.first)
      #expect(permission.symbol == symbol)
      #expect(permission.words(nil) == words)
    }
  }

  @Test
  func aStepAMessageClosedWasNotDone() throws {
    var log = begun()
    log.tool("a", turn: 1, tool: "Bash", title: "make", status: nil)
    log.ask("p1", subject: "make", reason: "")
    log.add("permissionResolved", ["askID": "p1", "decision": "deny", "inChat": true])
    log.add("toolResult", ["callID": "a", "status": "error", "summary": "refused"])
    #expect(log.transcript.openCard == nil)
    log.endTurn(1)
    #expect(try activity(log).parts.first?.text == "1 not done, you sent a message instead")
    let permission = try #require(try activity(log).steps.first?.permissions.first)
    #expect(permission.symbol == "xmark")
    #expect(permission.words(nil) == "you sent a message instead")
  }

  @Test
  func theLineSaysThatAMessageWasTheAnswer() throws {
    var log = begun()
    log.question("q1", turn: 1, [("Which?", false, ["Red"])])
    log.add(
      "questionResolved",
      ["askID": "q1", "answers": [["questionID": "q0", "choices": ["Blue"]]], "inChat": true])
    log.endTurn(1)
    #expect(try activity(log).line == "Asked 1 question, answered in your message")
  }

  @MainActor
  @Test
  func theLineIsAsHighWhileNodWorksAsAfterIt() throws {
    var log = work()
    let running = try activity(log)
    log.add("toolResult", ["callID": "c", "status": "error", "summary": "exit 65"])
    log.say("Done.", turn: 1, id: "m1")
    let done = try activity(log)
    #expect(running.now != nil && done.now == nil)
    let heights = [running, done].map { activity in
      NSHostingView(
        rootView: NodActivityLine(activity: activity, isOpen: false, onToggle: {}, onStop: { _ in })
          .frame(width: 700)
      ).fittingSize.height
    }
    #expect(heights[0] == heights[1])
  }

  @Test
  func aSearchFindsThoughtsAndMessagesInTheirRows() {
    var log = begun()
    log.think("t1", turn: 1, "A **needle** here", ms: 1_000)
    log.tool("a", turn: 1, tool: "Bash", title: "find needle", output: "needle.txt")
    log.add(
      "mailSent", ["messageID": "x", "toNodeID": UUID().uuidString, "text": "One needle, sent"])
    log.say("Done.", turn: 1, id: "m1")
    var input = NodRowInput(
      transcript: log.transcript, showsCompacted: true, hasAfterTurn: false,
      style: NodMarkdownStyle())
    input.opensEverything = true
    let matches = NodSearch.find("needle", in: NodRowBuilder().allRows(input))
    #expect(matches.map(\.row) == ["1.thought:t1", "1.tool:a", "1.tool:a", "1.sent:x"])
    #expect(matches.map(\.occurrence) == [0, 0, 1, 0])
    #expect(matches.allSatisfy { $0.opens == ["1.act:thought:t1", $0.row] })
  }

  @Test
  func aLongRunOfStepsIsGroupedQuickly() throws {
    var log = begun()
    for index in 0..<500 {
      log.tool("t\(index)", turn: 1, tool: "Bash", title: "make part\(index)", status: nil)
      log.ask("p\(index)", subject: "make part\(index)", reason: "")
      log.add("permissionResolved", ["askID": "p\(index)", "decision": "allowOnce"])
      log.add("toolResult", ["callID": "t\(index)", "status": "ok", "summary": "exit 0"])
    }
    let transcript = log.transcript
    let turn = try #require(transcript.turns.last)
    let clock = ContinuousClock()
    var steps = 0
    let took = clock.measure {
      for _ in 0..<10 {
        guard case .activity(let activity) = NodChatPresentation.blocks(for: turn).first else {
          return
        }
        steps = activity.steps.count
        _ = activity.parts
      }
    }
    #expect(steps == 500)
    #expect(took < .seconds(10), "ten times \(took)")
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
