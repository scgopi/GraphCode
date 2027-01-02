import Foundation
import Testing

@testable import graphcode

/// Which words of a chat may be searched, and which the person took back.
@Suite
struct ChatWordsTests {
  // MARK: - Claude Code

  private func id(_ number: Int) -> String {
    String(format: "00000000-0000-4000-8000-%012d", number)
  }

  private func record(
    _ number: Int, after before: Int?, _ type: String, _ content: Any? = nil,
    _ more: [String: Any] = [:]
  ) -> Data {
    var record: [String: Any] = ["type": type, "timestamp": "2027-01-01T10:00:00.123Z"]
    if let content { record["message"] = ["role": type, "content": content] }
    record.merge(more) { $1 }
    let rest = (try? JSONSerialization.data(withJSONObject: record)) ?? Data()
    let parent = before.map { "\"\(id($0))\"" } ?? "null"
    return Data("{\"parentUuid\":\(parent),".utf8) + rest.dropFirst().dropLast()
      + Data(",\"uuid\":\"\(id(number))\"}".utf8)
  }

  private func text(_ text: String) -> [[String: Any]] { [["type": "text", "text": text]] }

  /// The chat as it is left after all changes.
  private func left(_ changes: [ChatChange]) -> [String] {
    var pieces: [ChatPiece] = []
    for change in changes {
      switch change {
      case .add(let piece): pieces.append(piece)
      case .takeBack(let ids): pieces.removeAll { ids.contains($0.id) }
      case .takeBackTurns(let from): pieces.removeAll { $0.turn ?? 0 >= from }
      case .takeBackAll: pieces = []
      }
    }
    return pieces.map(\.text)
  }

  private func claude(_ lines: [Data]) -> [String] {
    var reader = ClaudeChatReader()
    return left(reader.read(lines).changes)
  }

  private var threeTurns: [Data] {
    [
      record(1, after: nil, "user", "first"), record(2, after: 1, "attachment"),
      record(3, after: 2, "assistant", text("one")), record(4, after: 3, "system"),
      record(5, after: 4, "user", "second"), record(6, after: 5, "assistant", text("two")),
      record(7, after: 6, "user", "third"), record(8, after: 7, "assistant", text("three")),
    ]
  }

  @Test
  func whatThePersonAndTheAgentSaidIsReadInOrder() {
    var reader = ClaudeChatReader()
    let changes = reader.read(threeTurns).changes
    #expect(left(changes) == ["first", "one", "second", "two", "third", "three"])
    guard case .add(let first) = changes[0], case .add(let second) = changes[1] else {
      Issue.record("no pieces")
      return
    }
    #expect(first.author == .person)
    #expect(second.author == .loop)
    #expect(abs((first.at?.timeIntervalSince1970 ?? 0) - 1_798_797_600.123) < 0.002)
  }

  @Test
  func whatToolsPrintedAndWhatProgramsWroteIsNotRead() {
    let lines = [
      record(1, after: nil, "user", "asked"),
      record(
        2, after: 1, "assistant",
        [["type": "tool_use", "id": "t", "name": "Bash", "input": ["command": "cat secret"]]]),
      record(
        3, after: 2, "user",
        [["type": "tool_result", "tool_use_id": "t", "content": "printed"]]),
      record(4, after: 3, "assistant", [["type": "thinking", "thinking": "thought"]]),
      record(5, after: 4, "user", "a note of the program", ["isMeta": true]),
      record(6, after: 5, "user", "shortened", ["isCompactSummary": true]),
      record(7, after: 6, "assistant", text("Please log in"), ["isApiErrorMessage": true]),
      record(8, after: 7, "user", "<local-command-stdout>printed too</local-command-stdout>"),
      record(9, after: 8, "user", "typed<system-reminder>hidden</system-reminder>"),
      record(10, after: 9, "user", "<task-notification>never closed"),
      record(11, after: 10, "assistant", text("helper"), ["isSidechain": true]),
      record(
        12, after: 10, "user",
        "<command-name>/goal</command-name><command-args>Dry it</command-args>"),
    ]
    #expect(claude(lines) == ["asked", "typed", "/goal Dry it"])
  }

  @Test
  func whatAHelperSaidIsNotRead() {
    let lines = [
      record(1, after: nil, "user", "asked"),
      record(2, after: 1, "assistant", text("helper"), ["isSidechain": true]),
    ]
    #expect(claude(lines) == ["asked"])
  }

  @Test
  func graphcodesOwnMessagesAreNotThePersons() {
    var reader = ClaudeChatReader()
    let changes = reader.read([record(1, after: nil, "user", "[graphcode] Gate: hello")]).changes
    guard case .add(let piece) = changes.first else {
      Issue.record("no piece")
      return
    }
    #expect(piece.author == .message)
  }

  @Test(arguments: [3, 4])
  func goingBackTakesBackWhatCameAfter(_ place: Int) {
    let lines = threeTurns + [record(9, after: place, "user", "other")]
    #expect(claude(lines) == ["first", "one", "other"])
  }

  @Test
  func goingBackToTheFirstMessageTakesBackEverything() {
    #expect(claude(threeTurns + [record(9, after: nil, "user", "other")]) == ["other"])
  }

  @Test
  func goingBackTwiceLeavesTheLastWay() {
    let lines =
      threeTurns + [
        record(9, after: 6, "user", "third again"), record(10, after: 9, "assistant", text("x")),
        record(11, after: 4, "user", "second again"),
      ]
    #expect(claude(lines) == ["first", "one", "second again"])
  }

  @Test
  func toolsThatRanSideBySideAreNotGoingBack() {
    let lines = [
      record(1, after: nil, "user", "asked"), record(2, after: 1, "assistant", text("both")),
      record(3, after: 1, "assistant", text("sides")), record(4, after: 3, "user", "next"),
    ]
    #expect(claude(lines) == ["asked", "both", "sides", "next"])
  }

  @Test
  func aShortenedChatKeepsItsEarlierWords() {
    let lines =
      threeTurns + [
        record(9, after: nil, "system", nil, ["subtype": "compact_boundary"]),
        record(10, after: 9, "user", "summary", ["isCompactSummary": true]),
        record(11, after: 10, "user", "fourth"),
      ]
    #expect(claude(lines).contains("first"))
    #expect(claude(lines).last == "fourth")
  }

  @Test
  func aMessageAfterARecordThatIsNotThereTakesBackEverything() {
    #expect(claude(threeTurns + [record(9, after: 77, "user", "other")]) == ["other"])
  }

  @Test
  func aReadingInPartsEndsLikeOneReading() throws {
    let lines = threeTurns + [record(9, after: 4, "user", "other")]
    for cut in 1..<lines.count {
      var reader = ClaudeChatReader()
      var changes = reader.read(Array(lines[..<cut])).changes
      reader.settle()
      reader = try JSONDecoder().decode(
        ClaudeChatReader.self, from: JSONEncoder().encode(reader))
      changes += reader.read(Array(lines[cut...])).changes
      #expect(left(changes) == ["first", "one", "other"])
    }
  }

  @Test
  func goingBackFurtherThanIsRememberedAsksForTheWholeFile() {
    var lines = [record(1, after: nil, "user", "first")]
    for number in 2..<600 { lines.append(record(number, after: number - 1, "attachment")) }
    var reader = ClaudeChatReader()
    _ = reader.read(lines)
    var settled = reader
    settled.settle()
    let back = [record(900, after: 5, "user", "other")]
    #expect(settled.read(back).mustStartOver)
    #expect(!reader.read(back).mustStartOver)
    #expect(!settled.read([record(901, after: 599, "user", "next")]).mustStartOver)
  }

  @Test
  func linesThatAreNotKnownArePassedOver() {
    let lines = [
      Data("not json".utf8), Data(), Data("{\"uuid\":\"short\"}".utf8), Data("[1]".utf8),
      Data("{\"type\":\"user\",\"uuid\":\"\(id(1))\",\"message\":7}".utf8),
      record(2, after: nil, "user", ["a", 3]), record(3, after: 2, "user", "fine"),
    ]
    #expect(claude(lines) == ["fine"])
  }

  // MARK: - Nod

  private func event(_ type: String, _ fields: [String: Any]) -> Data {
    (try? JSONSerialization.data(
      withJSONObject: fields.merging(["type": type, "at": "2027-01-01T10:00:00Z"]) { $1 },
      options: .sortedKeys)) ?? Data()
  }

  private func asked(_ text: String, id: String? = nil) -> Data {
    event("userMessage", ["id": id ?? text, "text": text, "delivery": "queue"])
  }

  private func answer(_ text: String, turn: Int, id: String, final: Bool = false) -> Data {
    event("assistantText", ["turn": turn, "messageID": id, "delta": text, "final": final])
  }

  private func turn(_ number: Int, _ question: String, _ answer: String) -> [Data] {
    [
      asked(question), event("turnStarted", ["turn": number]),
      self.answer(answer, turn: number, id: "a\(number)", final: true),
      event("turnEnded", ["turn": number]),
    ]
  }

  private func nod(_ lines: [Data]) -> [String] {
    var reader = NodChatReader()
    return left(reader.read(lines).changes)
  }

  @Test
  func anAnswerInPartsIsOnePiece() {
    let lines = [
      asked("question"), event("turnStarted", ["turn": 1]),
      answer("It is ", turn: 1, id: "a"), event("toolResult", ["summary": "printed"]),
      answer("done.", turn: 1, id: "a", final: true),
    ]
    #expect(nod(lines) == ["question", "It is done."])
  }

  @Test
  func anAnswerStillBeingWrittenIsReadAgainLater() {
    let start = [asked("question"), event("turnStarted", ["turn": 1])]
    let parts = [
      answer("It is ", turn: 1, id: "a"), answer("done.", turn: 1, id: "a", final: true),
    ]
    var reader = NodChatReader()
    let first = reader.read(start + [parts[0]])
    #expect(first.linesRead == 2)
    #expect(left(first.changes) == ["question"])
    let second = reader.read(parts)
    #expect(second.linesRead == 2)
    #expect(left(first.changes + second.changes) == ["question", "It is done."])
  }

  /// A message or the queue comes in the middle of an answer. In halves, a key in it would not be
  /// known as one.
  @Test
  func anAnswerIsOnePieceWhateverComesBetween() throws {
    let lines = [
      asked("q1", id: "1"), started(1, "1"), answer("the password: rose", turn: 1, id: "a"),
      asked("second", id: "2"), queue([("2", "second", false)]),
      answer("bush and ghp_aB3dE6", turn: 1, id: "a"), asked("third", id: "3"),
      queue([("3", "better", false)]), asked("fourth", id: "4"),
      answer("another", turn: 1, id: "b", final: true),
      answer("gH9jK2mN5p done", turn: 1, id: "a", final: true), event("turnEnded", ["turn": 1]),
    ]
    let whole = [
      "q1", "the password: rosebush and ghp_aB3dE6gH9jK2mN5p done", "another", "better", "fourth",
    ]
    var atOnce = NodChatReader()
    _ = atOnce.read(lines)
    let state = try JSONEncoder().encode(atOnce).count
    #expect(nod(lines).sorted() == whole.sorted())
    for first in 1..<lines.count {
      for second in first..<lines.count {
        var reader = NodChatReader()
        var changes: [ChatChange] = []
        var place = 0
        for end in [first, second, lines.count] {
          let reading = reader.read(Array(lines[place..<end]))
          changes += reading.changes
          place += reading.linesRead
          reader = try JSONDecoder().decode(NodChatReader.self, from: JSONEncoder().encode(reader))
        }
        #expect(try JSONEncoder().encode(reader).count == state)
        #expect(left(changes).sorted() == whole.sorted(), "cut at \(first) and \(second)")
      }
    }
  }

  @Test
  func whatIsReadAgainCountsOnce() throws {
    let lines = [
      started(1, "1"), answer("half", turn: 1, id: "a"), asked("second", id: "2"),
      answer(" done", turn: 1, id: "a", final: true),
    ]
    var atOnce = NodChatReader()
    _ = atOnce.read(lines)
    var inParts = NodChatReader()
    let place = inParts.read(Array(lines[..<3])).linesRead
    _ = inParts.read(Array(lines[place...]))
    #expect(try JSONEncoder().encode(inParts).count == JSONEncoder().encode(atOnce).count)
  }

  @Test
  func whatIsRemovedDuringAnAnswerGoesAtOnce() {
    var reader = NodChatReader()
    let first = reader.read(twoWaiting).changes
    let open = reader.read([
      answer("half", turn: 1, id: "a"), queue([("3", "third", false)]),
    ])
    #expect(open.linesRead == 0)
    #expect(left(first + open.changes) == ["q1", "third"])
  }

  @Test
  func aTurnThatEndsFinishesItsAnswer() {
    let lines = [
      event("turnStarted", ["turn": 1]), answer("Half", turn: 1, id: "a"),
      event("turnEnded", ["turn": 1]),
    ]
    #expect(nod(lines) == ["Half"])
  }

  @Test
  func aMessageSentAgainTakesBackItsTurnAndAllAfterIt() {
    let lines =
      turn(1, "q1", "a1") + turn(2, "q2", "a2") + turn(3, "q3", "a3")
      + [event("rewound", ["fromTurn": 2, "throughTurn": 3])] + turn(4, "q2 again", "a4")
    #expect(nod(lines) == ["q1", "a1", "q2 again", "a4"])
  }

  @Test
  func aMessageThatWaitedGoesWithTheTurnItWasFor() {
    let waited = [
      asked("q1"), event("turnStarted", ["turn": 1]), asked("q2"),
      event("turnEnded", ["turn": 1]), event("turnStarted", ["turn": 2]),
      answer("a2", turn: 2, id: "b", final: true), event("turnEnded", ["turn": 2]),
      event("rewound", ["fromTurn": 2, "throughTurn": 2]),
    ]
    #expect(nod(waited) == ["q1"])
  }

  @Test
  func shorteningAndStartingFreshTakeNothingBack() {
    let lines =
      turn(1, "q1", "a1") + [event("compacted", ["throughTurn": 1])]
      + [event("sessionStarted", ["resumed": false])] + turn(2, "q2", "a2")
    #expect(nod(lines) == ["q1", "a1", "q2", "a2"])
  }

}

// MARK: - Nod's queue

extension ChatWordsTests {

  private func queue(_ items: [(id: String, text: String, held: Bool)]) -> Data {
    event(
      "queueChanged",
      ["items": items.map { ["id": $0.id, "text": $0.text, "held": $0.held] as [String: Any] }])
  }

  private func started(_ turn: Int, _ id: String?) -> Data {
    event(
      "turnStarted",
      ["turn": turn, "origin": "queue"].merging(id.map { ["messageID": $0] } ?? [:]) { $1 })
  }

  /// A turn is running, and two messages wait.
  private var twoWaiting: [Data] {
    [
      asked("q1", id: "1"), started(1, "1"), asked("second", id: "2"),
      queue([("2", "second", false)]), asked("third", id: "3"),
      queue([("2", "second", false), ("3", "third", false)]),
    ]
  }

  @Test
  func aWaitingMessageThatWasRemovedIsTakenBack() {
    #expect(nod(twoWaiting + [queue([("3", "third", false)])]) == ["q1", "third"])
    #expect(nod(twoWaiting + [queue([("2", "second", false)])]) == ["q1", "second"])
  }

  @Test
  func aWaitingMessageThatWasChangedKeepsOnlyItsNewWords() {
    let lines =
      twoWaiting + [
        queue([("2", "second", true), ("3", "third", false)]),
        queue([("2", "better", false), ("3", "third", false)]),
      ]
    #expect(nod(lines).sorted() == ["better", "q1", "third"])
  }

  @Test(arguments: [true, false])
  func aWaitingMessageThatStartedStays(_ isNamed: Bool) {
    let lines =
      twoWaiting + [
        event("turnEnded", ["turn": 1]), queue([("3", "third", false)]),
        started(2, isNamed ? "2" : nil), event("turnEnded", ["turn": 2]), queue([]),
        started(3, isNamed ? "3" : nil),
      ]
    #expect(nod(lines) == ["q1", "second", "third"])
  }

  @Test
  func whatIsRemovedWhileNothingRunsIsTakenBack() {
    let waiting =
      twoWaiting + [
        event("turnEnded", ["turn": 1]), queue([("2", "second", true), ("3", "third", true)]),
      ]
    #expect(nod(waiting + [queue([("3", "third", true)])]) == ["q1", "third"])
    let other =
      twoWaiting + [
        event("turnEnded", ["turn": 1]), queue([("3", "third", false)]), started(2, "3"),
      ]
    #expect(nod(other) == ["q1", "third"])
  }

  @Test
  func whatGoesAlongInATurnStays() {
    let along = event(
      "queueChanged",
      ["items": [], "forPerson": [["id": "2", "text": "second"], ["id": "3", "text": "third"]]])
    #expect(nod(twoWaiting + [along]) == ["q1", "second", "third"])
  }

  @Test
  func theQueueIsRememberedBetweenTwoReadings() throws {
    let lines = twoWaiting + [queue([("3", "third", false)])]
    for cut in 1..<lines.count {
      var reader = NodChatReader()
      let first = reader.read(Array(lines[..<cut])).changes
      reader = try JSONDecoder().decode(NodChatReader.self, from: JSONEncoder().encode(reader))
      #expect(left(first + reader.read(Array(lines[cut...])).changes) == ["q1", "third"])
    }
  }
}
