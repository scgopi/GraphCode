import Foundation
import GraphcodeKit
import MailroomKit

enum SidebarMailFilter: String, CaseIterable, Equatable {
  case all, thisLoop, notes

  var title: String {
    switch self {
    case .all: "All"
    case .thisLoop: "This loop"
    case .notes: "Notes"
    }
  }
}

/// A post of the board as the sidebar shows it: who it is from and for, then what it says.
struct SidebarMessage: Identifiable, Equatable {
  enum Receiver: Equatable {
    case loop(name: String, id: UUID?)
    case everyone
    /// A letter from before the board wrote down who it was for.
    case unknown
  }

  let id: Int
  let at: Date
  let sender: String
  let senderID: UUID?
  let receiver: Receiver
  let topic: String?
  let text: String
  let isNote: Bool
  /// Only says that a loop finished or handed its work on.
  let isReceipt: Bool
  /// Written by the person, who has no need to be told of it.
  let isOwn: Bool

  /// The name the daemon gives a person, who has no loop.
  static let person = "a human"

  func concerns(_ loop: UUID) -> Bool {
    if senderID == loop { return true }
    switch receiver {
    case .loop(_, let id): return id == loop
    case .everyone: return !isNote
    case .unknown: return false
    }
  }

  func passes(_ filter: SidebarMailFilter, loop: UUID) -> Bool {
    switch filter {
    case .all: true
    case .thisLoop: concerns(loop)
    case .notes: isNote
    }
  }

  /// The loop "Open" goes to: where it came from, or where it went if it came from this loop.
  func counterpart(of loop: UUID, in graph: LoopGraph) -> LoopNode? {
    var other = senderID
    if senderID == nil || senderID == loop, case .loop(_, let id) = receiver { other = id }
    guard let other, other != loop else { return nil }
    return graph.nodes[id: other]
  }

  func receiverName(seenFrom loop: UUID?) -> String? {
    switch receiver {
    case .loop(let name, let id): id != nil && id == loop ? "this loop" : name
    case .everyone: topic.map { "all loops, \($0)" } ?? "all loops"
    case .unknown: nil
    }
  }

  /// Newest first.
  static func all(in graph: LoopGraph) -> [SidebarMessage] {
    let names = Dictionary(grouping: graph.nodes, by: \.title)
      .compactMapValues { $0.count == 1 ? $0[0].id : nil }
    let known = Set(graph.nodes.map(\.title))
    return graph.mailroom.reversed().map { SidebarMessage($0, names: names, known: known) }
  }

  /// `names` holds only the names that one loop alone has: two of the same name cannot be told
  /// apart in an old letter.
  init(_ post: MailroomPost, names: [String: UUID], known: Set<String>) {
    id = post.id
    at = post.at
    senderID = post.authorID
    isOwn = post.authorID == nil && post.author == Self.person
    sender = isOwn ? "You" : post.author
    isNote = post.kind == .notice
    isReceipt = !post.wasWritten
    topic = isNote ? post.topic : nil
    guard post.kind == .letter else {
      receiver = .everyone
      text = post.body
      return
    }
    guard let (name, rest) = Self.address(of: post.body, known: known) else {
      receiver = .unknown
      text = post.body
      return
    }
    receiver = name == "all" ? .everyone : .loop(name: name, id: names[name])
    text = rest
  }

  /// A letter begins with "@Name: ", and a name may hold ": " itself. The longest name that a
  /// loop has wins; with none, the name ends at the first.
  static func address(of body: String, known: Set<String>) -> (name: String, rest: String)? {
    guard body.hasPrefix("@") else { return nil }
    let text = body.dropFirst()
    var found: (name: String, rest: String)?
    var from = text.startIndex
    while let mark = text.range(of: ": ", range: from..<text.endIndex) {
      let name = String(text[..<mark.lowerBound])
      if name.utf8.count > 512 { break }
      if found == nil || known.contains(name) {
        found = (name, String(text[mark.upperBound...]))
      }
      from = text.index(after: mark.lowerBound)
    }
    return found
  }
}

/// One line of the mail list: a day, or a message of it.
enum SidebarMailRow: Identifiable, Equatable {
  case day(String, id: String)
  case message(SidebarMessage)

  var id: String {
    switch self {
    case .day(_, let id): id
    case .message(let message): Self.id(of: message.id)
    }
  }

  static func id(of message: Int) -> String { "message-\(message)" }

  static func rows(
    _ messages: [SidebarMessage], now: Date, calendar: Calendar = .current
  ) -> [SidebarMailRow] {
    var rows: [SidebarMailRow] = []
    var last: Date?
    var used: [Date: Int] = [:]
    for message in messages {
      let day = calendar.startOfDay(for: message.at)
      if day != last {
        // A clock that was set back brings the same day twice.
        used[day, default: 0] += 1
        let id = "day-\(Int(day.timeIntervalSince1970))-\(used[day, default: 0])"
        rows.append(.day(name(of: day, now: now, calendar: calendar), id: id))
        last = day
      }
      rows.append(.message(message))
    }
    return rows
  }

  static func name(of day: Date, now: Date, calendar: Calendar) -> String {
    let today = calendar.startOfDay(for: now)
    if day >= today { return "Today" }
    if day == calendar.date(byAdding: .day, value: -1, to: today) { return "Yesterday" }
    let isThisYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
    return format(isThisYear ? "MMM d" : "MMM d, yyyy", day, calendar)
  }

  /// The time of a message of today, and the day of an earlier one.
  static func when(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
    let day = calendar.startOfDay(for: date)
    return day >= calendar.startOfDay(for: now)
      ? time(of: date, calendar: calendar) : name(of: day, now: now, calendar: calendar)
  }

  static func time(of date: Date, calendar: Calendar = .current) -> String {
    format("HH:mm", date, calendar)
  }

  private static let formatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter
  }()

  private static func format(_ pattern: String, _ date: Date, _ calendar: Calendar) -> String {
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = pattern
    return formatter.string(from: date)
  }
}

/// A note that is being written. It stays until it is posted, also when the box is closed, the
/// loop is left or the app quits.
struct SidebarNote: Codable, Equatable {
  var text = ""
  var topic = ""
  var isOpen = false
  var isPosting = false
  var hasFailed = false

  private enum CodingKeys: String, CodingKey { case text, topic }

  /// The count is shown only when little is left.
  static let warnsUnder = 120

  init(text: String = "", topic: String = "") {
    self.text = text
    self.topic = topic
  }

  var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  var left: Int { MailroomPost.maxBodyBytes - trimmed.utf8.count }

  var canPost: Bool { !trimmed.isEmpty && left >= 0 && !isPosting }

  var countWords: String? {
    guard left <= Self.warnsUnder else { return nil }
    return left < 0 ? "\(-left) too many" : "\(left) left"
  }

  var postedTopic: String? {
    let topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
    return topic.isEmpty ? nil : topic
  }

  /// The daemon refuses a longer one, and a field this small has no place to say so.
  static func fitting(topic: String) -> String {
    var topic = topic
    while topic.utf8.count > MailroomPost.maxTopicBytes { topic.removeLast() }
    return topic
  }
}
