import Foundation

/// Something that was said in a chat and may be searched.
struct ChatPiece: Equatable, Sendable {
  enum Author: String, Codable, Sendable {
    case person, loop
    /// Typed into the chat by graphcode: mail, a hand-off, a wake-up.
    case message
    /// Written down by the loop for its next pass.
    case note
  }

  let id: String
  let author: Author
  let at: Date?
  /// Only Nod counts its turns.
  var turn: Int?
  let text: String
}

/// What a new part of a chat's file says about what may be searched.
enum ChatChange: Equatable, Sendable {
  case add(ChatPiece)
  /// The person went back, and these are no longer part of the chat.
  case takeBack(Set<String>)
  case takeBackTurns(from: Int)
  case takeBackAll
}

struct ChatReading: Equatable {
  var changes: [ChatChange] = []
  /// How many of the lines are done with. The others are an answer still being written: they have
  /// to be read again.
  var linesRead: Int
  /// The person went back further than is remembered. Only the whole file says what is left.
  var mustStartOver = false
}

/// Reads whole lines of a chat's file, in order. What is not known is passed over: the formats
/// belong to others and change.
protocol ChatReader: Codable {
  init()
  mutating func read(_ lines: [Data]) -> ChatReading
  /// Lets go of what only a reading of the whole file needs.
  mutating func settle()
}

enum ChatJSON {
  static func object(_ line: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
  }

  static func date(_ value: Any?) -> Date? {
    guard let text = value as? String else { return nil }
    return
      (try? Date(
        text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
      ?? (try? Date(text, strategy: .iso8601))
  }
}

// MARK: - Nod

struct NodChatReader: ChatReader {
  private struct Waiting: Codable {
    let id: String
    var text: UInt64
    var isHeld = false
  }

  private var turn = 0
  private var isBusy = false
  private var queue: [Waiting] = []
  /// The first of the queue has left it, for a turn that is logged later or because the person
  /// removed it. The next turn says which.
  private var left: String?

  init() {}

  private struct Answer {
    let id: String
    let turn: Int
    var at: Date?
    var text = ""
    var isWhole = false
  }

  private static let wanted = [
    "userMessage", "assistantText", "turnStarted", "turnEnded", "rewound", "queueChanged",
    "sessionStarted",
  ]
  .map { Data("\"type\":\"\($0)\"".utf8) }

  mutating func read(_ lines: [Data]) -> ChatReading {
    var reading = ChatReading(linesRead: lines.count)
    // Those that are being written. One can begin before another ends, and then they are kept
    // until all have ended: a half would be blanked alone, and a key across two halves stay.
    var open: [Answer] = []
    var start = (line: 0, changes: 0, reader: self)
    func finish() {
      for done in open {
        reading.add(
          ChatPiece(id: done.id, author: .loop, at: done.at, turn: done.turn, text: done.text))
      }
      open = []
    }
    for (index, line) in lines.enumerated() {
      guard Self.wanted.contains(where: { line.range(of: $0) != nil }),
        let event = ChatJSON.object(line), let type = event["type"] as? String
      else { continue }
      switch type {
      case "assistantText":
        guard let id = event["messageID"] as? String, let turn = event["turn"] as? Int else {
          continue
        }
        if open.isEmpty { start = (index, reading.changes.count, self) }
        let place = open.firstIndex { $0.id == id } ?? open.count
        if place == open.count { open.append(Answer(id: id, turn: turn)) }
        open[place].at = ChatJSON.date(event["at"])
        open[place].text += event["delta"] as? String ?? ""
        open[place].isWhole = event["final"] as? Bool == true
        if open.allSatisfy(\.isWhole) { finish() }
      // Neither this nor a change of the queue ends an answer.
      case "userMessage":
        guard let id = event["id"] as? String, let text = event["text"] as? String else { continue }
        let isMessage = event["fromNodeID"] is String || ChatText.isFromGraphcode(text)
        if !isMessage, event["delivery"] as? String != "steer" {
          queue.append(Waiting(id: id, text: Self.mark(of: text)))
        }
        reading.add(
          ChatPiece(
            id: id, author: isMessage ? .message : .person, at: ChatJSON.date(event["at"]),
            // Sent while it works, it may be for the turn after this one: then going back to
            // that one takes it back too.
            turn: turn + 1, text: ChatText.cleaned(text)))
      case "turnStarted":
        finish()
        turn = event["turn"] as? Int ?? turn + 1
        isBusy = true
        if let id = started(event) { reading.changes.append(.takeBack([id])) }
      case "turnEnded", "sessionStarted":
        finish()
        isBusy = false
      case "queueChanged":
        for change in requeue(event) { reading.add(change) }
      case "rewound":
        finish()
        guard let from = event["fromTurn"] as? Int else { continue }
        reading.changes.append(.takeBackTurns(from: from))
      default: continue
      }
    }
    if !open.isEmpty {
      reading.linesRead = start.line
      self = start.reader
      // These lines are read again with the rest of the answer. What was taken back goes at once.
      let again = reading.changes[start.changes...].filter {
        if case .add = $0 { false } else { true }
      }
      reading.changes.replaceSubrange(start.changes..., with: again)
    }
    return reading
  }

  mutating func settle() {}

  // MARK: The queue

  /// As the runtime's `queueHistory` reads it. Gives back what the person had removed.
  private mutating func started(_ event: [String: Any]) -> String? {
    let waited = left
    left = nil
    if let id = event["messageID"] as? String {
      queue.removeAll { $0.id == id }
      return waited == id ? nil : waited
    }
    // These two bring words of Nod's own, and the queue stays as it was.
    guard let origin = event["origin"] as? String, origin != "steer", origin != "goalCheck" else {
      return waited
    }
    if waited == nil, !queue.isEmpty { queue.removeFirst() }
    return nil
  }

  private struct Row {
    let id: String
    let text: String
    let isHeld: Bool

    init?(_ item: [String: Any]) {
      guard let id = item["id"] as? String else { return nil }
      self.id = id
      text = item["text"] as? String ?? ""
      isHeld = item["held"] as? Bool == true
    }
  }

  private mutating func requeue(_ event: [String: Any]) -> [ChatChange] {
    let rows = (event["items"] as? [[String: Any]] ?? []).compactMap(Row.init)
    let along = (event["forPerson"] as? [[String: Any]] ?? []).compactMap(Row.init)
    let there = Set((rows + along).map(\.id))
    var removed = Set([left].compactMap { $0 })
    left = nil
    for (index, waiting) in queue.enumerated() where !there.contains(waiting.id) {
      // One that is held does not start, so it was removed.
      if index > 0 || isBusy || waiting.isHeld {
        removed.insert(waiting.id)
      } else {
        left = waiting.id
      }
    }
    var changes: [ChatChange] = removed.isEmpty ? [] : [.takeBack(removed)]
    let before = Dictionary(queue.map { ($0.id, $0.text) }) { $1 }
    queue = rows.map { Waiting(id: $0.id, text: Self.mark(of: $0.text), isHeld: $0.isHeld) }
    for (row, now) in zip(rows, queue) {
      guard let old = before[row.id], old != now.text else { continue }
      changes.append(.takeBack([row.id]))
      changes.append(
        .add(
          ChatPiece(
            id: row.id, author: .person, at: ChatJSON.date(event["at"]), turn: turn + 1,
            text: ChatText.cleaned(row.text))))
    }
    return changes
  }

  /// Only to see that a text is another. Of the blanked one, because this is stored.
  private static func mark(of text: String) -> UInt64 {
    Blanking.blanked(text).utf8.reduce(14_695_981_039_346_656_037) {
      ($0 ^ UInt64($1)) &* 1_099_511_628_211
    }
  }
}

// MARK: - Claude Code

/// Going back leaves the old messages in the file. The next message then names, as the one before
/// it, the record the person went back to, and everything that hangs on that record is taken back.
/// Seen with Claude Code 2.1.358, in the terminal and with `--resume-session-at`.
struct ClaudeChatReader: ChatReader {
  private struct Record: Codable {
    let id: UUID
    let before: UUID?
    let isSaid: Bool
  }

  private var records: [Record] = []
  private var hasForgotten = false
  private static let remembered = 400

  init() {}

  mutating func settle() {
    guard records.count > Self.remembered else { return }
    records.removeFirst(records.count - Self.remembered)
    hasForgotten = true
  }

  mutating func read(_ lines: [Data]) -> ChatReading {
    var reading = ChatReading(linesRead: lines.count)
    var places: [UUID: Int] = [:]
    for (place, record) in records.enumerated() { places[record.id] = place }
    for line in lines {
      guard let (id, before) = Self.ids(of: line), places[id] == nil,
        line.range(of: Self.sideChain) == nil
      else { continue }
      let said = Self.said(in: line)
      if said?.author == .person || said?.author == .message {
        switch takenBack(by: before, places) {
        case .nothing: break
        case .some(let ids): reading.changes.append(.takeBack(ids))
        case .everything: reading.changes.append(.takeBackAll)
        case .unknown:
          reading.mustStartOver = true
          return reading
        }
      }
      if let said {
        reading.add(
          ChatPiece(id: id.uuidString, author: said.author, at: said.at, text: said.text))
      }
      places[id] = records.count
      records.append(Record(id: id, before: before, isSaid: said != nil))
    }
    return reading
  }

  private enum TakenBack {
    case nothing, everything, unknown
    case some(Set<String>)
  }

  private func takenBack(by before: UUID?, _ places: [UUID: Int]) -> TakenBack {
    guard let before else {
      return records.contains(where: \.isSaid) || hasForgotten ? .everything : .nothing
    }
    guard let place = places[before] else { return hasForgotten ? .unknown : .everything }
    var hanging: Set<UUID> = [before]
    var said: Set<String> = []
    for record in records[(place + 1)...] {
      guard let parent = record.before, hanging.contains(parent) else { continue }
      hanging.insert(record.id)
      if record.isSaid { said.insert(record.id.uuidString) }
    }
    return said.isEmpty ? .nothing : .some(said)
  }

  // MARK: One line

  private static let idKey = Data("\"uuid\":\"".utf8)
  private static let beforeKey = Data("\"parentUuid\":\"".utf8)
  private static let sideChain = Data("\"isSidechain\":true".utf8)
  private static let user = Data("\"type\":\"user\"".utf8)
  private static let assistant = Data("\"type\":\"assistant\"".utf8)
  private static let toolResult = Data("\"tool_use_id\"".utf8)
  private static let textBlock = Data("\"type\":\"text\"".utf8)

  /// Without reading the whole line: most of a file is what tools answered.
  private static func ids(of line: Data) -> (id: UUID, before: UUID?)? {
    guard let id = uuid(after: idKey, in: line) else { return nil }
    return (id, uuid(after: beforeKey, in: line))
  }

  private static func uuid(after key: Data, in line: Data) -> UUID? {
    guard let found = line.range(of: key),
      line.distance(from: found.upperBound, to: line.endIndex) >= 36
    else { return nil }
    return String(data: line[found.upperBound..<(found.upperBound + 36)], encoding: .utf8)
      .flatMap(UUID.init(uuidString:))
  }

  private static func said(in line: Data) -> (author: ChatPiece.Author, at: Date?, text: String)? {
    let isUser = line.range(of: user) != nil
    guard isUser || line.range(of: assistant) != nil,
      !isUser || line.range(of: toolResult) == nil,
      isUser || line.range(of: textBlock) != nil,
      let record = ChatJSON.object(line), let type = record["type"] as? String,
      type == "user" || type == "assistant",
      !["isMeta", "isCompactSummary", "isApiErrorMessage"].contains(where: {
        record[$0] as? Bool == true
      }),
      let message = record["message"] as? [String: Any]
    else { return nil }
    let raw =
      message["content"] as? String
      ?? (message["content"] as? [[String: Any]] ?? [])
      .filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
      .joined(separator: "\n")
    let text = type == "user" ? ChatText.cleaned(raw) : raw
    guard !text.isEmpty else { return nil }
    let author: ChatPiece.Author =
      type == "assistant" ? .loop : ChatText.isFromGraphcode(text) ? .message : .person
    return (author, ChatJSON.date(record["timestamp"]), text)
  }
}

// MARK: - Text

enum ChatText {
  static func isFromGraphcode(_ text: String) -> Bool { text.hasPrefix("[graphcode]") }

  /// What a program wrote into the person's message is left out, above all what commands printed.
  private static let programs = [
    "system-reminder", "task-notification", "local-command-stdout", "local-command-stderr",
    "local-command-caveat", "bash-stdout", "bash-stderr", "command-message",
  ]
  private static let keptInside = ["command-name", "command-args", "bash-input"]

  static func cleaned(_ text: String) -> String {
    guard text.contains("<") else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var text = text
    for name in programs {
      while let start = text.range(of: "<\(name)>") {
        let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex)
        text.replaceSubrange(start.lowerBound..<(end?.upperBound ?? text.endIndex), with: " ")
      }
    }
    for name in keptInside {
      text = text.replacingOccurrences(of: "<\(name)>", with: "")
        .replacingOccurrences(of: "</\(name)>", with: " ")
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

extension ChatReading {
  fileprivate mutating func add(_ piece: ChatPiece) {
    guard piece.text.contains(where: { !$0.isWhitespace }) else { return }
    changes.append(.add(piece))
  }

  fileprivate mutating func add(_ change: ChatChange) {
    if case .add(let piece) = change { add(piece) } else { changes.append(change) }
  }
}
