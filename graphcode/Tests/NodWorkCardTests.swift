import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

private actor CommandSink {
  private(set) var commands: [NodCommand] = []
  func append(_ command: NodCommand) { commands.append(command) }
}

extension NodLog {
  static let allCommands = [
    "checkGoal", "stopHelpers", "answerQuestion", "resolveConflict", "setMode", "setEffort",
    "editQueued", "holdQueued", "removeQueued", "sendQueuedNow", "forgetPermission",
  ]

  mutating func options(
    mode: String = "work", effort: String? = "high", efforts: [String] = ["low", "medium", "high"],
    commands: [String] = NodLog.allCommands
  ) {
    var fields: [String: Any] = ["mode": mode, "efforts": efforts, "commands": commands]
    if let effort { fields["effort"] = effort }
    add("options", fields)
  }

  mutating func question(
    _ id: String, turn: Int, _ questions: [(text: String, multiple: Bool, options: [String])],
    details: [String: String] = [:]
  ) {
    var list: [[String: Any]] = []
    for (index, question) in questions.enumerated() {
      var options: [[String: Any]] = []
      for label in question.options {
        var option: [String: Any] = ["label": label]
        if let detail = details[label] { option["detail"] = detail }
        options.append(option)
      }
      list.append([
        "id": "q\(index)", "text": question.text, "multiple": question.multiple,
        "options": options,
      ])
    }
    add("questionAsked", ["turn": turn, "askID": id, "questions": list])
  }

  mutating func unasked(_ id: String, turn: Int, _ texts: [String]) {
    let questions = texts.enumerated().map { index, text in
      ["id": "q\(index)", "text": text, "multiple": false, "options": [["label": "Red"]]]
        as [String: Any]
    }
    add(
      "questionResolved", ["askID": id, "answers": [], "turn": turn, "unasked": questions])
  }

  mutating func conflict(_ id: String, turn: Int, other: String = "main") {
    add(
      "conflictAsked",
      [
        "turn": turn, "askID": id, "file": "Sources/Relay.swift", "other": other,
        "otherLines": ["first": 40, "last": 52], "ownLines": ["first": 90, "last": 96],
      ])
  }

  mutating func plan(
    _ id: String, _ title: String, steps: [String], version: Int? = nil, changes: [String]? = nil
  ) {
    var list: [[String: Any]] = []
    for (index, step) in steps.enumerated() {
      list.append([
        "id": "s\(index)", "text": step,
        "files": index == steps.count - 1 ? [] : ["Sources/Part\(index)/Relay\(index).swift"],
        "editedByHuman": false, "doneCheck": index == steps.count - 1,
      ])
    }
    var fields: [String: Any] = ["planID": id, "title": title, "steps": list]
    if let version { fields["version"] = version }
    if let changes { fields["changes"] = changes }
    add("planProposed", fields)
  }

  mutating func think(
    _ id: String, turn: Int, _ text: String, final: Bool = true, ms: Int? = nil
  ) {
    var fields: [String: Any] = [
      "turn": turn, "thinkingID": id, "delta": text, "final": final,
    ]
    if let ms { fields["durationMs"] = ms }
    add("thinking", fields)
  }

  mutating func checklist(_ id: String, turn: Int, _ items: [(String, String)]) {
    var list: [[String: Any]] = []
    for (index, item) in items.enumerated() {
      list.append(["id": "i\(index)", "text": item.0, "status": item.1])
    }
    add("checklist", ["turn": turn, "listID": id, "items": list])
  }

  mutating func helper(
    _ id: String, turn: Int, _ title: String, line: String? = nil, status: String = "running",
    ms: Int? = nil
  ) {
    var fields: [String: Any] = ["turn": turn, "helperID": id, "title": title, "status": status]
    if let line { fields["line"] = line }
    if let ms { fields["durationMs"] = ms }
    add("helper", fields)
  }

  mutating func queue(_ items: [(id: String, text: String)], held: String? = nil) {
    var list: [[String: Any]] = []
    for item in items {
      list.append([
        "id": item.id, "text": item.text, "attachments": [], "held": item.id == held,
      ])
    }
    add("queueChanged", ["items": list])
  }

  /// A running first turn, with everything the runtime can do on offer.
  static var working: NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-60))
    log.session(model: "claude-opus-4-8")
    log.options()
    log.user("Make the relay save before it answers.", id: "u1")
    log.turn(1)
    return log
  }
}

@Suite
struct NodPromptOfTurnTests {
  private static let mail = "[graphcode] Pricing: the tier changed"

  /// Two messages of a loop between two of the person's, as a chat on Antigravity had them.
  private func chat(names: Bool) -> NodLog {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    func start(_ number: Int, _ id: String) {
      log.add(
        "turnStarted",
        ["turn": number, "origin": "user"].merging(names ? ["messageID": id] : [:]) { $1 })
    }
    log.user(Self.mail, id: "loop1")
    log.user("mine", id: "me1")
    start(3, "me1")
    log.user(Self.mail, id: "loop2")
    log.endTurn(3)
    log.user("mine too", id: "me2")
    start(4, "me2")
    return log
  }

  @Test(arguments: [true, false])
  func eachTurnShowsItsOwnMessageAndNothingIsLeftWaiting(names: Bool) {
    let transcript = chat(names: names).transcript
    #expect(transcript.turns.map { $0.prompt?.id } == ["me1", "me2"])
    #expect(transcript.turns.map { $0.items.map(\.id) } == [["steer:loop1"], ["steer:loop2"]])
    #expect(transcript.queued.isEmpty)
    #expect(transcript.forPerson.isEmpty)
  }

  @Test
  func whatWaitsForThePersonIsNotInTheQueue() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.user(Self.mail, id: "loop1")
    #expect(log.transcript.forPerson.map(\.id) == ["loop1"])
    #expect(log.transcript.queued.isEmpty)
  }

  @Test
  func aMessageNoStepWasLeftForWaitsAgain() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.user("mine", id: "me1")
    log.add("turnStarted", ["turn": 1, "origin": "user", "messageID": "me1"])
    log.user(Self.mail, id: "loop1", delivery: "steer")
    #expect(log.transcript.turns[0].items.map(\.id) == ["steer:loop1"])
    let waiting: [String: Any] = [
      "id": "loop1", "text": Self.mail, "attachments": [], "held": false,
    ]
    log.add("queueChanged", ["items": [], "forPerson": [waiting]])
    log.endTurn(1)
    #expect(log.transcript.turns[0].items.isEmpty)
    #expect(log.transcript.forPerson.map(\.id) == ["loop1"])
  }

  /// One waiting message, as `queueChanged` names it.
  private static func waiting(_ id: String, _ text: String) -> [String: Any] {
    ["id": id, "text": text, "attachments": [], "held": false]
  }

  @Test(arguments: ["claude", "antigravity"])
  func whatWasSentIsShownOnceWhereverItGoesAndNeverAsARow(engine: String) {
    var log = NodLog(startingAt: Date())
    log.session(engine: engine)
    log.user("mine", id: "me1")
    log.add("turnStarted", ["turn": 1, "origin": "user", "messageID": "me1"])
    log.user("faster", id: "me2", delivery: "steer")
    log.user(Self.mail, id: "loop1", delivery: "steer")
    log.user("later", id: "row", delivery: "queue")
    func shown() -> [String] {
      let transcript = log.transcript
      let inTurns = transcript.turns.flatMap { turn in
        [turn.prompt?.id].compactMap(\.self) + turn.items.map(\.id)
      }
      return inTurns + transcript.forPerson.map(\.id)
    }
    #expect(shown() == ["me1", "steer:me2", "steer:loop1"])
    #expect(log.transcript.queued.map(\.id) == ["row"])

    let along = [Self.waiting("me2", "faster"), Self.waiting("loop1", Self.mail)]
    log.add("queueChanged", ["items": [Self.waiting("row", "later")], "forPerson": along])
    #expect(shown() == ["me1", "me2", "loop1"])
    #expect(log.transcript.forPerson.allSatisfy { !log.transcript.isHeldBack($0) })
    log.endTurn(1)
    log.add("turnStarted", ["turn": 2, "origin": "queue", "messageID": "me2"])
    #expect(shown() == ["me1", "me2", "steer:loop1"])
    #expect(log.transcript.queued.map(\.id) == ["row"])
    #expect(log.transcript.otherMessages(inTurn: 2) == 1)
  }

  @Test
  func whatIsSentBetweenTwoTurnsIsNoRow() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "claude")
    log.user("while it opens", id: "me1", delivery: "steer")
    #expect(log.transcript.queued.isEmpty)
    #expect(log.transcript.forPerson.map(\.id) == ["me1"])
    // Up to 0.1.94-beta5 a turn did not name its message.
    log.add("turnStarted", ["turn": 1, "origin": "user"])
    #expect(log.transcript.turns[0].prompt?.id == "me1")
    #expect(log.transcript.forPerson.isEmpty)
  }

  @MainActor
  @Test
  func whatIsSentDuringAReviewSaysThatItWaits() {
    var log = NodLog(startingAt: Date())
    func waiting() -> [String] {
      NodRowBuilder().allRows(
        NodRowInput(transcript: log.transcript, hasAfterTurn: false, style: NodMarkdownStyle())
      ).compactMap { row in
        guard case .sent(let message, _, true) = row.content else { return nil }
        return message.id
      }
    }
    log.session()
    log.user("go", id: "me1")
    log.turn(1)
    log.user("read", id: "me2", delivery: "steer")
    log.tool("t1", turn: 1, tool: "Read", title: "Read a.swift")
    log.user("before the edit is there", id: "me2b", delivery: "steer")
    log.tool("t2", turn: 1, tool: "Edit", title: "Edit a.swift", status: nil)
    log.tool("t3", turn: 1, tool: "Read", title: "Read, in the same step")
    #expect(waiting() == [])
    for id in ["h1", "h2"] {
      log.hunk(id, turn: 1, file: "a.swift", header: "", diff: "+x", added: 1, removed: 0)
    }
    log.user("during", id: "me3", delivery: "steer")
    log.add(
      "userMessage",
      [
        "id": "loop1", "text": "[mail] hi", "delivery": "steer", "attachments": [],
        "fromNodeID": UUID().uuidString,
      ])
    #expect(waiting() == ["me2b", "me3"])
    log.add("hunkResolved", ["hunkID": "h1", "decision": "accept"])
    #expect(waiting() == ["me2b", "me3"])
    log.add("hunkResolved", ["hunkID": "h2", "decision": "accept"])
    #expect(waiting() == [])
    log.add("toolResult", ["callID": "t2", "status": "ok", "summary": ""])
    log.hunk("h3", turn: 1, file: "b.swift", header: "", diff: "+y", added: 1, removed: 0)
    #expect(waiting() == [])
    log.user("again", id: "me4", delivery: "steer")
    #expect(waiting() == ["me4"])
    log.endTurn(1)
    #expect(waiting() == [])
  }

  @MainActor
  @Test
  func whatBeginsTheNextTurnLooksSentAndStandsFirst() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "claude")
    log.user("go", id: "me1")
    log.user("and this", id: "me2", delivery: "steer")
    log.user("later", id: "row")
    func looks(_ log: NodLog) -> [String] {
      NodRowBuilder().allRows(
        NodRowInput(
          transcript: log.transcript, hasAfterTurn: false,
          style: NodMarkdownStyle())
      ).compactMap { row in
        switch row.content {
        case .sent(let message, _, _): return "sent \(message.id)"
        case .queued(let message, _): return "row \(message.id)"
        default: return nil
        }
      }
    }
    #expect(looks(log) == ["sent me1", "sent me2", "row row"])
    log.add("queueChanged", ["items": [Self.waiting("me1", "go")]])
    #expect(looks(log).contains("row me1"))
  }

  @Test(arguments: [
    ("stopped", false), ("usedUp", true), ("failed", true), ("waitsForAnswer", true),
  ])
  func aStopIsNoReasonToSayThatAMessageWaits(reason: String, isSaid: Bool) {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.user(Self.mail, id: "loop1")
    log.user("mine", id: "me1", delivery: "steer")
    log.add(
      "queueChanged",
      [
        "items": [], "waitsBecause": reason,
        "forPerson": [Self.waiting("loop1", Self.mail), Self.waiting("me1", "mine")],
      ])
    #expect(log.transcript.forPerson.map { log.transcript.isHeldBack($0) } == [isSaid, false])
  }

  @Test(
    arguments: [
      ("usedUp", nil, "used up. Nod gets it when you write"),
      ("usedUp", "2099-01-04T13:19:00Z", "when the plan is back"), ("stopped", nil, "write next"),
      ("a newer reason", nil, "write next"),
    ] as [(String, String?, String)])
  func whatWaitsSaysWhenNodGetsIt(reason: String, until: String?, words: String) {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.user(Self.mail, id: "loop1")
    #expect(log.transcript.whenWaitingMailGoes.contains("write next"))
    let waiting: [String: Any] = [
      "id": "loop1", "text": Self.mail, "attachments": [], "held": false,
    ]
    var changed: [String: Any] = ["items": [], "forPerson": [waiting], "waitsBecause": reason]
    changed["waitsUntil"] = until
    log.add("queueChanged", changed)
    #expect(log.transcript.whenWaitingMailGoes.contains(words))
    log.add("turnStarted", ["turn": 1, "origin": "mail", "messageID": "loop1"])
    #expect(log.transcript.turns[0].prompt?.id == "loop1")
    #expect(log.transcript.forPerson.isEmpty)
  }

  @Test
  func whatWaitedOnAnotherProviderIsShownOnce() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.user(Self.mail, id: "loop1")
    log.user(Self.mail, id: "loop2")
    log.session(engine: "claude")
    let waiting = ["loop1", "loop2"].map {
      ["id": $0, "text": Self.mail, "attachments": [], "held": false] as [String: Any]
    }
    log.add("queueChanged", ["items": waiting])
    #expect(log.transcript.queued.map(\.id) == ["loop1", "loop2"])
    #expect(log.transcript.forPerson.isEmpty)
    log.add("turnStarted", ["turn": 1, "origin": "mail", "messageID": "loop1"])
    #expect(log.transcript.turns[0].prompt?.id == "loop1")
    #expect(log.transcript.turns[0].items.isEmpty)
  }

  /// A record that is missing must not move every later message by one.
  @Test(arguments: ["claude", "copilot", "codex"])
  func aTurnThatNamesItsMessageTakesThatOne(engine: String) {
    var log = NodLog(startingAt: Date())
    log.session(engine: engine)
    log.user(Self.mail, id: "loop1")
    log.user("mine", id: "me1")
    log.add("turnStarted", ["turn": 1, "origin": "queue", "messageID": "me1"])
    #expect(log.transcript.turns[0].prompt?.id == "me1")
    #expect(log.transcript.queued.map(\.id) == ["loop1"])
  }

  @Test
  func aTurnInTheLogBeforeItsMessageWaitsForThatOne() {
    var log = NodLog(startingAt: Date())
    log.session(engine: "claude")
    log.add("turnStarted", ["turn": 1, "origin": "user", "messageID": "me1"])
    log.user("another", id: "me2")
    log.user("mine", id: "me1")
    #expect(log.transcript.turns[0].prompt?.id == "me1")
    #expect(log.transcript.queued.map(\.id) == ["me2"])
  }
}

@MainActor
@Suite
struct NodWorkTranscriptTests {
  @Test
  func thinkingBetweenTwoTextsIsAmongTheSteps() throws {
    var log = NodLog.working
    log.think("t1", turn: 1, "First ", final: false)
    log.think("t1", turn: 1, "thought", ms: 3_000)
    log.tool("a", turn: 1, tool: "Read", title: "Read A.swift")
    log.think("t2", turn: 1, "Second", ms: 2_000)
    log.tool("b", turn: 1, tool: "Read", title: "Read B.swift")
    log.say("Found it.", turn: 1, id: "m1")
    log.think("t3", turn: 1, "", ms: 200)
    log.endTurn(1)
    let turn = try #require(log.transcript.turns.last)
    let blocks = NodChatPresentation.blocks(for: turn)
    guard case .activity(let activity) = blocks.first else {
      Issue.record("one line expected, got \(blocks.map(\.id))")
      return
    }
    #expect(
      activity.steps.map(\.title) == ["First thought", "Read A.swift", "Second", "Read B.swift"])
    #expect(activity.parts.first?.text == "Read 2 files")
    #expect(blocks.count == 2)
  }

  @Test
  func aChecklistStaysInItsPlaceAndNamesTheStepNodIsAt() throws {
    var log = NodLog.working
    log.checklist("l1", turn: 1, [("Read", "current"), ("Change", "open")])
    log.say("Reading.", turn: 1, id: "m1")
    log.checklist("l1", turn: 1, [("Read", "done"), ("Change", "current")])
    let transcript = log.transcript
    let items = try #require(transcript.turns.last?.items)
    #expect(items.map(\.id) == ["list:l1", items[1].id])
    #expect(transcript.currentStep == "Change")
    log.endTurn(1)
    #expect(log.transcript.currentStep == nil)
  }

  @Test
  func helpersThatWorkTogetherAreOneGroupAndStopWithTheTurn() throws {
    var log = NodLog.working
    log.helper("h1", turn: 1, "Read the runtime")
    log.helper("h2", turn: 1, "Look for tests", line: "Reading")
    log.helper("h1", turn: 1, "Read the runtime", status: "done", ms: 4_000)
    log.add("helperText", ["helperID": "h1", "text": "It saves late."])
    guard case .helpers(let group) = log.transcript.turns.last?.items.first else {
      Issue.record("no helpers")
      return
    }
    #expect(group.helpers.map(\.status) == [.done, .running])
    #expect(group.helpers[0].seconds == 4)
    #expect(group.helpers[0].texts == ["It saves late."])
    #expect(log.transcript.turns.last?.items.count == 1)

    log.endTurn(1)
    guard case .helpers(let ended) = log.transcript.turns.last?.items.first else { return }
    #expect(ended.helpers.map(\.status) == [.done, .stopped])
  }

  /// Nod can end while a message waits until the chat is shorter, and nothing of that turn was cut.
  @Test(arguments: [true, false], [true, false])
  func aTurnThatBeginsAgainAfterARestartIsThereOnce(hasWork: Bool, isEndLogged: Bool) {
    var log = NodLog(startingAt: Date())
    log.session()
    log.user("go", id: "me1")
    log.add("turnStarted", ["turn": 1, "origin": "user", "messageID": "me1"])
    if hasWork { log.tool("t1", turn: 1, tool: "Read", title: "Read a.swift") }
    if isEndLogged {
      log.add(
        "turnEnded",
        [
          "turn": 1, "filesChanged": 0, "added": 0, "removed": 0, "summary": "",
          "stopped": true, "cut": true,
        ])
    }
    log.session()
    log.add(
      "queueChanged",
      ["items": [], "forPerson": [["id": "me1", "text": "go", "attachments": [], "held": false]]])
    log.add("turnStarted", ["turn": 2, "origin": "user", "messageID": "me1"])
    let turns = log.transcript.turns
    #expect(turns.map(\.number) == (hasWork ? [1, 2] : [2]))
    #expect(turns.last?.prompt?.text == "go")
    #expect(turns.last?.isRunning == true)
  }

  @Test
  func theOldestCardOfARunningTurnIsTheOneThatWaits() {
    var log = NodLog.working
    log.ask("a1", subject: "make", reason: "")
    log.question("q1", turn: 1, [("Which?", false, ["One", "Two"])])
    #expect(log.transcript.openCard?.id == "a1")
    log.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"])
    #expect(log.transcript.openCard?.id == "q1")
    log.add("questionResolved", ["askID": "q1", "answers": []])
    #expect(log.transcript.openCard == nil)
  }

  @Test
  func aQuestionNobodyWasAskedIsALineOfItsOwnAndNeedsNobody() throws {
    var log = NodLog.working
    log.tool("a", turn: 1, tool: "Bash", title: "ls")
    log.unasked("q1", turn: 1, ["Red or blue?"])
    #expect(log.transcript.openCard == nil)
    #expect(NodSessionFold(records: log.records).presence == .busy)
    let turn = try #require(log.transcript.turns.last)
    let lines = NodChatPresentation.blocks(for: turn).compactMap { block in
      if case .item(.question(let card)) = block { return card } else { return nil }
    }
    #expect(lines.map(\.isUnasked) == [true])
    #expect(lines.first?.asked.questions.map(\.text) == ["Red or blue?"])
    log.endTurn(1)
    guard case .question(let card) = log.transcript.turns.last?.items.last else {
      Issue.record("no question")
      return
    }
    #expect(!card.isDropped)
  }

  @Test
  func nothingWaitsOnceTheTurnIsOver() {
    var log = NodLog.working
    log.question("q1", turn: 1, [("Which?", false, ["One"])])
    log.conflict("c1", turn: 1)
    log.endTurn(1)
    #expect(log.transcript.openCard == nil)
    let dropped = log.transcript.turns.last?.items.compactMap { item in
      switch item {
      case .question(let card): return card.isDropped
      case .conflict(let card): return card.isDropped
      default: return nil
      }
    }
    #expect(dropped == [true, true])
  }

  @Test
  func aPlanWaitsAfterItsTurnUntilItIsApprovedOrReplaced() {
    var log = NodLog.working
    log.plan("p1", "First", steps: ["One", "Two"])
    #expect(log.transcript.openCard == nil)
    log.endTurn(1)
    #expect(log.transcript.openCard?.id == "p1")

    var replaced = log
    replaced.user("Smaller", id: "u2")
    replaced.turn(2)
    replaced.plan("p2", "Second", steps: ["One"], version: 2)
    replaced.endTurn(2)
    #expect(replaced.transcript.openCard?.id == "p2")

    log.add("planResolved", ["planID": "p1", "mode": "here", "steps": 2])
    #expect(log.transcript.openCard == nil)
  }

  @Test
  func editsOfOneFileThatWaitShareOneCard() throws {
    var log = NodLog.working
    for (id, file) in [("h1", "A.swift"), ("h2", "A.swift"), ("h3", "B.swift")] {
      log.hunk(id, turn: 1, file: file, header: "@@ -1 +1 @@", diff: "-a\n+b", added: 1, removed: 1)
    }
    let turn = try #require(log.transcript.turns.last)
    let counts = NodChatPresentation.blocks(for: turn).map { block in
      if case .review(let hunks) = block { return hunks.count } else { return 0 }
    }
    #expect(counts == [2, 1])
    log.add("hunkResolved", ["hunkID": "h1", "decision": "accept"])
    #expect(log.transcript.openCard?.id == "h2")
  }

  @Test
  func theQueueIsWhatTheRuntimeSaysItIs() {
    var log = NodLog.working
    log.user("Second", id: "u2")
    log.user("Third", id: "u3")
    log.queue([("u3", "Third"), ("u2", "Second, better")], held: "u2")
    #expect(log.transcript.queued.map(\.id) == ["u3", "u2"])
    #expect(log.transcript.queued.last?.text == "Second, better")
    #expect(log.transcript.heldMessage == "u2")
    log.queue([("u3", "Third")])
    #expect(log.transcript.queued.map(\.id) == ["u3"])
    #expect(log.transcript.heldMessage == nil)
  }

  @Test
  func diffLinesKeepTheirNumbers() {
    let lines = NodDiffLine.lines(
      header: "@@ -10,3 +12,3 @@ func save()", diff: "@@ -10,3 +12,3 @@\n a\n-b\n+c\n d")
    #expect(lines.map(\.number) == [12, 11, 13, 14])
    #expect(lines.map(\.kind) == [.context, .removed, .added, .context])
    #expect(lines[2].reference == "Line 13, `c`")
    #expect(lines[1].reference == "Removed line 11, `b`")
  }

  @Test
  func theFoldReadsQuestionsAndPlansAsNeedsYou() {
    var log = NodLog.working
    log.question("q1", turn: 1, [("Which file?", false, ["One"])])
    #expect(NodSessionFold(records: log.records).presence == .awaitingInput)
    #expect(NodSessionFold(records: log.records).activityLine == "asks: Which file?")
    log.add("questionResolved", ["askID": "q1", "answers": []])
    #expect(NodSessionFold(records: log.records).presence == .busy)
    log.conflict("c1", turn: 1)
    #expect(NodSessionFold(records: log.records).activityLine == "asks to change Relay.swift too")
    log.add("conflictResolved", ["askID": "c1", "decision": "wait"])
    log.plan("p1", "Save first", steps: ["One"])
    #expect(NodSessionFold(records: log.records).presence == .busy)
    log.endTurn(1)
    #expect(NodSessionFold(records: log.records).presence == .awaitingInput)
    log.user("go on", id: "u2")
    log.turn(2)
    log.endTurn(2)
    #expect(NodSessionFold(records: log.records).presence == .idle)
  }
}

@MainActor
@Suite
struct NodWorkCardTests {
  private func makeStore(
    _ log: NodLog, sink: CommandSink = CommandSink(), rules: LockIsolated<[String]> = .init([]),
    policy: NodSettings.EditPolicy = .auto, side: NodSideContext? = nil
  ) -> TestStoreOf<NodChatFeature> {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(fileURLWithPath: "/tmp/nod-test"), loopTitle: "Relay",
      loopType: .goalBased)
    state.transcript = log.transcript
    state.editPolicy = policy
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient.send = { _, command in await sink.append(command) }
      $0.date.now = Date()
      $0.nodSettings.addAllowlistPattern = { rule, project in
        rules.withValue { $0.append(rule) }
        return NodRuleReceipt(pattern: rule, project: project)
      }
    }
    store.exhaustivity = .off
    return store
  }

  private func press(_ keys: [NodCardKey], _ store: TestStoreOf<NodChatFeature>) async {
    for key in keys {
      await store.send(.card(.key(key)))
      await store.finish()
      await store.skipReceivedActions(strict: false)
    }
  }

  @Test
  func aLetterChoosesAndReturnSendsTheAnswer() async {
    var log = NodLog.working
    log.question(
      "q1", turn: 1,
      [("Where?", false, ["Here", "There"]), ("Which?", true, ["A", "B", "C"])])
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    #expect(!store.state.takes(.enter))
    await press([.character("b"), .enter], store)
    #expect(store.state.card.question == 1)
    #expect(await sink.commands.isEmpty)
    await press([.character("a"), .character("c"), .enter], store)
    #expect(
      await sink.commands == [
        .answerQuestion(
          .init(
            askID: "q1",
            answers: [
              .init(questionID: "q0", choices: ["There"]),
              .init(questionID: "q1", choices: ["A", "C"]),
            ]))
      ])
  }

  @Test
  func anOwnAnswerTakesThePlaceOfAnOption() async {
    var log = NodLog.working
    log.question("q1", turn: 1, [("Where?", false, ["Here", "There"])])
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    await press([.down], store)
    #expect(store.state.card.picks == [0])
    await store.send(.card(.otherChanged("In the relay")))
    #expect(store.state.card.picks == [2])
    await store.send(.card(.answerSent))
    await store.finish()
    #expect(
      await sink.commands == [
        .answerQuestion(
          .init(askID: "q1", answers: [.init(questionID: "q0", choices: ["In the relay"])]))
      ])
  }

  @Test
  func leftToNodSendsNoAnswer() async {
    var log = NodLog.working
    log.question("q1", turn: 1, [("Where?", false, ["Here"])])
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    await store.send(.card(.leftToNod))
    await store.finish()
    #expect(await sink.commands == [.answerQuestion(.init(askID: "q1", answers: []))])
  }

  /// Return approves nothing, and no key means anything once something is typed.
  @Test
  func keysAreForTheCardOnlyWhileTheBoxIsEmpty() async {
    var log = NodLog.working
    log.ask("a1", subject: "swift build", reason: "")
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    #expect(store.state.takes(.character("1")))
    #expect(!store.state.takes(.enter))
    #expect(!store.state.takes(.character("4")))
    await store.send(.draftChanged("1"))
    #expect(!store.state.takes(.character("1")))
    await store.send(.draftChanged(""))
    await press([.character("3")], store)
    #expect(await sink.commands == [.resolvePermission(.init(askID: "a1", decision: .deny))])
  }

  /// The card is still there until the runtime has written the answer to its log.
  @Test
  func aKeyPressedTwiceAnswersOnce() async {
    var log = NodLog.working
    log.ask("a1", subject: "swift build", reason: "")
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    await press([.character("1"), .character("1"), .character("3")], store)
    #expect(await sink.commands == [.resolvePermission(.init(askID: "a1", decision: .allowOnce))])
  }

  @Test
  func alwaysShowsItsRuleBeforeItIsKept() async {
    var log = NodLog.working
    log.ask("a1", subject: "swift test --filter Relay", reason: "")
    let sink = CommandSink()
    let rules = LockIsolated<[String]>([])
    let store = makeStore(log, sink: sink, rules: rules)
    await press([.character("2")], store)
    #expect(store.state.card.rule == 0)
    #expect(await sink.commands.isEmpty)
    await press([.down], store)
    #expect(store.state.card.rule == 1)
    await store.send(.card(.ruleAccepted))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.finish()
    #expect(await sink.commands == [.resolvePermission(.init(askID: "a1", decision: .alwaysAllow))])
    #expect(rules.value == ["swift test *"])
  }

  @Test
  func aRuleNeverCoversMoreThanItSays() {
    func patterns(_ kind: String, _ subject: String) -> [[String]] {
      var log = NodLog.working
      log.ask("a1", kind: kind, subject: subject, reason: "")
      return log.transcript.openAsks.flatMap { NodAlwaysRule.rules(for: $0).map(\.patterns) }
    }
    #expect(patterns("shell", "rm -rf build") == [["rm -rf build"]])
    for line in ["swift build && make", "cat $(ls)", "ls *.swift", "cat <<X\nrm y\nX", "a | b"] {
      #expect(patterns("shell", line) == [["= " + line]], "kept as this one line")
    }
    for line in [
      #"touch "a b""#, "touch 'a b'", #"touch a\ b"#, "touch a  b", "touch a\tb", #"touch a" "b"#,
      #"touch "x" "a b""#, #"touch "it's a" "b""#, #"touch '"' "a b" '"'"#, #"touch "a\"b c""#,
    ] {
      #expect(patterns("shell", line) == [["= " + line]], "its spaces are kept too")
    }
    for line in [#"make "bundle""#, "make 'a' 'b'", #"make --name="x""#] {
      #expect(patterns("shell", line) == [[line]], "no space stands in the quotes")
    }
    #expect(patterns("network", "https://x.app/a?b=*") == [["= https://x.app/a?b=*"]])
    #expect(patterns("network", "git push origin topic") == [["git push origin topic"]])
    #expect(patterns("mcpTool", "server.tool").isEmpty)
    #expect(patterns("editOutsideWorktree", "/etc/hosts").isEmpty)
    #expect(patterns("shell", "git status --short").last == ["git status *"])
  }

  @Test
  func aWiderRuleIsOfferedForWhatOnlyReads() {
    func wider(_ subject: String, _ kind: String = "shell") -> [String]? {
      var log = NodLog.working
      log.ask("a1", kind: kind, subject: subject, reason: "")
      let rules = log.transcript.openAsks.flatMap { NodAlwaysRule.rules(for: $0) }
      return rules.count == 2 ? rules[1].patterns : nil
    }
    #expect(wider("gh pr view 5 --json title", "network") == ["gh pr view *"])
    #expect(
      wider("cd /work/a && git log -5 | head -20") == [
        "cd /work/a", "git log *", "head -20",
      ])
    #expect(wider("swift test --filter X 2>&1 | tail -5") == ["swift test *", "tail -5"])
    #expect(wider("lsof -i :80") == ["lsof *"])
    for line in [
      "git log", "git push origin x", "gh pr merge 5", "gh api x y", "sh a.sh b", "env x y",
      "xargs ls -l", "find . -exec x", "python3 a.py b", "node a.js b", "osascript -e x",
      "ssh host ls", "sudo git log -5", "git log -5 > x", "git log -5 & x", "git log -5 && make x",
      "git log -5 && git show x", "git log '-5 | x'", "ps -A -o args",
    ] {
      #expect(wider(line) == nil, "\(line)")
    }
  }

  @Test
  func aFileAnotherChatIsChangingAsksWithThreeAnswers() async {
    for (key, decision) in [("1", NodConflictDecision.wait), ("2", .change), ("3", .cancel)] {
      var log = NodLog.working
      log.conflict("c1", turn: 1)
      let sink = CommandSink()
      let store = makeStore(log, sink: sink)
      await press([.character(Character(key))], store)
      #expect(await sink.commands == [.resolveConflict(.init(askID: "c1", decision: decision))])
    }
  }

  @Test
  func theLinesOfTwoChatsAreCompared() throws {
    var log = NodLog.working
    log.conflict("c1", turn: 1)
    guard case .conflict(let ask) = log.transcript.openCard else {
      Issue.record("no conflict")
      return
    }
    #expect(
      NodConflictCardView.lines(ask, isSide: true)
        == "Main chat: lines 40 to 52. Side chat: lines 90 to 96. These do not overlap.")
  }

  @Test
  func aCommentNamesTheLineItIsAbout() async {
    var log = NodLog.working
    log.hunk(
      "h1", turn: 1, file: "A.swift", header: "@@ -4,1 +4,1 @@", diff: "-old\n+new", added: 1,
      removed: 1)
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    await store.send(
      .card(.lineChosen(hunkID: "h1", NodDiffLine(id: 1, kind: .added, number: 4, text: "new"))))
    #expect(store.state.commentingHunkID == "h1")
    await store.send(.hunkCommentChanged("call it save"))
    await store.send(.hunkCommentSubmitted)
    await store.finish()
    #expect(
      await sink.commands == [
        .resolveHunk(.init(hunkID: "h1", decision: .comment, note: "Line 4, `new`: call it save"))
      ])
  }

  @Test
  func undoTakesBackEveryPartOfAnEditFromTheLast() async {
    let sink = CommandSink()
    let store = makeStore(.working, sink: sink)
    await store.send(.card(.undoTapped(["h1", "h2"])))
    await store.finish()
    #expect(
      await sink.commands == [
        .resolveHunk(.init(hunkID: "h2", decision: .reject)),
        .resolveHunk(.init(hunkID: "h1", decision: .reject)),
      ])
  }

  @Test
  func aPlanIsApprovedAsThePersonLeftIt() async throws {
    var log = NodLog.working
    log.plan("p1", "Save first", steps: ["One", "Two", "Check"])
    log.endTurn(1)
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    var edited = try #require(store.state.editablePlan("p1"))
    edited.remove(stepID: "s1")
    edited.add("Also the docs")
    await store.send(.card(.planEdited(edited)))
    #expect(store.state.takes(.commandEnter))
    await press([.commandEnter], store)
    guard case .runPlan(let run)? = await sink.commands.first else {
      Issue.record("no plan was sent")
      return
    }
    #expect(run.mode == .here)
    #expect(run.steps == edited.steps)
  }

  @Test
  func theQueueCanBeChangedAndTheEarlierDraftComesBack() async {
    var log = NodLog.working
    log.user("Then the docs", id: "u2")
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    await store.send(.draftChanged("half a thought"))
    await store.send(.card(.queuedEdit("u2")))
    #expect(store.state.draft == "Then the docs")
    await store.send(.draftChanged("Then the tests"))
    await store.send(.returnPressed)
    await store.finish()
    #expect(store.state.draft == "half a thought")
    #expect(store.state.editingQueued == nil)
    #expect(
      await sink.commands == [
        .holdQueued(.init(id: "u2")),
        .editQueued(.init(id: "u2", text: "Then the tests", attachments: [])),
      ])

    await store.send(.card(.queuedEdit("u2")))
    await store.send(.draftChanged("no"))
    await store.send(.escapePressed)
    await store.finish()
    #expect(store.state.draft == "half a thought")
    #expect(
      await sink.commands.last
        == .editQueued(.init(id: "u2", text: "Then the docs", attachments: [])))
  }

  @Test
  func aMessageThatLeavesTheQueueWhileItIsEditedKeepsItsWords() async {
    var log = NodLog.working
    log.user("Then the docs", id: "u2")
    let store = makeStore(log)
    await store.send(.card(.queuedEdit("u2")))
    await store.send(.draftChanged("Then the docs and tests"))
    log.queue([])
    await store.send(.eventsReceived(Array(log.records.suffix(1))))
    #expect(store.state.editingQueued == nil)
    #expect(store.state.draft == "Then the docs and tests")
  }

  @Test
  func theModeStepsThroughAskAutoAndPlan() async {
    let sink = CommandSink()
    let store = makeStore(.working, sink: sink, policy: .reviewHunks)
    #expect(store.state.mode == .ask)
    await store.send(.card(.modeStepped))
    await store.receive(\.delegate.editPolicyChosen)
    #expect(await sink.commands.isEmpty)

    let auto = makeStore(.working, sink: sink)
    #expect(auto.state.mode == .auto)
    await auto.send(.card(.modeStepped))
    await auto.finish()
    #expect(await sink.commands == [.setMode(.init(mode: .plan))])

    var planning = NodLog.working
    planning.options(mode: "plan")
    let plan = makeStore(planning, sink: sink)
    #expect(plan.state.mode == .plan)
    await plan.send(.card(.modeStepped))
    await plan.receive(\.delegate.editPolicyChosen)
    await plan.finish()
    #expect(await sink.commands.last == .setMode(.init(mode: .work)))
  }

  /// An older runtime says nothing about itself, so nothing new is offered.
  @Test
  func anOlderRuntimeOffersOnlyWhatItCanDo() {
    var log = NodLog()
    log.session()
    let state = makeStore(log).state
    #expect(state.modes == [.ask, .auto])
    #expect(state.efforts.isEmpty)
    #expect(!state.offers("checkGoal"))
    #expect(!state.offers("editQueued"))
  }
}

extension NodWorkCardTests {
  @Test
  func aMessageNamesTheCardsThatWereOnScreen() async {
    var log = NodLog.working
    log.options()
    let sink = CommandSink()
    let store = makeStore(log, sink: sink)
    func add(_ change: (inout NodLog) -> Void) async {
      let before = log.records.count
      change(&log)
      await store.send(.eventsReceived(Array(log.records.dropFirst(before))))
    }
    func say(_ text: String) async {
      await store.send(.draftChanged(text))
      await store.send(.returnPressed)
      await store.receive(\.commandFinished)
    }

    await say("before")
    await add {
      $0.ask("a1", subject: "make", reason: "")
      $0.question("q1", turn: 1, [("Which?", false, ["One", "Two"])])
      $0.conflict("c1", turn: 1)
    }
    await say("all")
    await store.send(.card(.queuedSendNow("m1")))
    await store.receive(\.commandFinished)
    await add { $0.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"]) }
    await say("two")

    #expect(
      await sink.commands == [
        .send(.init(text: "before", delivery: .steer, openCards: [])),
        .send(.init(text: "all", delivery: .steer, openCards: ["a1", "q1", "c1"])),
        .sendQueuedNow(.init(id: "m1", openCards: ["a1", "q1", "c1"])),
        .send(.init(text: "two", delivery: .steer, openCards: ["q1", "c1"])),
      ])
  }
}
