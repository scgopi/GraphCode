import Foundation
import GraphcodeKit

/// One thing between two pieces of text: a tool call with its edits and permission, a thought,
/// a message to another loop, or something the person answered.
struct NodStep: Equatable, Identifiable {
  enum Kind: Equatable {
    case tool(NodTranscript.ToolCard)
    case edit
    case thought(NodTranscript.Thought)
    case sent(NodTranscript.SentMail)
    /// A question or a conflict, once it is settled.
    case answered(NodTranscript.Item)
    /// No command came of it, or none that this log names.
    case permission
  }

  var id: String
  var kind: Kind
  var edits: [NodTranscript.HunkCard] = []
  var permissions: [NodStepPermission] = []
  /// A card under the steps holds this one up.
  var isWaiting = false

  var tool: NodTranscript.ToolCard? {
    if case .tool(let card) = kind { return card } else { return nil }
  }

  var isRunning: Bool { tool?.status == .running }
  /// What was refused did not fail, even where the tool says so.
  var isFailed: Bool { tool?.status == .error && !isRefused && editsOutcome == nil }

  var isRefused: Bool {
    if let last = permissions.last { return last.isRefused }
    return editsOutcome == .refused
  }

  /// The person sent a message instead of answering, so it was not done.
  var isClosedByMessage: Bool {
    if case .person(let card) = permissions.last { return card.isInChat && isRefused }
    if case .answered(.conflict(let card)) = kind { return card.isInChat }
    return false
  }

  var isAnsweredInChat: Bool {
    if case .answered(.question(let card)) = kind { return card.resolved?.inChat == true }
    return false
  }

  enum EditsOutcome { case refused, undone, undecided }

  /// Set when none of the edits is in the file.
  var editsOutcome: EditsOutcome? {
    guard !edits.isEmpty, edits.allSatisfy({ $0.decision != .accept }) else { return nil }
    if edits.contains(where: { $0.staged.autoAccepted }) { return .undone }
    return edits.contains { $0.decision != nil } ? .refused : .undecided
  }

  /// The whole of a command, as far as the log has it.
  var command: String? {
    if let call = tool?.call {
      guard NodToolVerb(call) == .shell else { return nil }
      if let whole = call.command { return whole }
      let asked = permissions.map(\.subject).first { NodStepPermission.names($0, call) }
      return asked ?? call.title
    }
    guard kind == .permission, let asked = permissions.first,
      asked.kind == .shell || asked.kind == .network
    else { return nil }
    return asked.subject
  }

  /// Without the time the person took to answer.
  var milliseconds: Int? {
    guard let result = tool?.result, let whole = result.durationMs else { return nil }
    let waited = NodSpan.total(waits)
    guard waited > 0, let span else { return whole }
    return min(whole, max(Int((span.length - waited) * 1000), 0))
  }

  var span: NodSpan? {
    switch kind {
    case .tool(let card):
      return card.startedAt.map { NodSpan(from: $0, to: card.endedAt ?? .distantFuture) }
    case .thought(let thought):
      return NodSpan(
        from: thought.startedAt, to: thought.startedAt.addingTimeInterval(thought.seconds ?? 0))
    default:
      return nil
    }
  }

  var waits: [NodSpan] {
    var waits = permissions.compactMap(\.wait) + edits.compactMap(\.wait)
    switch kind {
    case .answered(.question(let card)):
      waits += [NodSpan(from: card.askedAt, to: card.resolvedAt)].compactMap(\.self)
    case .answered(.conflict(let card)):
      waits += [NodSpan(from: card.askedAt, to: card.resolvedAt)].compactMap(\.self)
    default: break
    }
    return waits
  }
}

/// Who let a step through, or did not.
enum NodStepPermission: Equatable {
  case person(NodTranscript.PermissionCard)
  case auto(NodTranscript.AutoDecision)

  var subject: String {
    switch self {
    case .person(let card): return card.ask.subject
    case .auto(let decision): return decision.decided.subject
    }
  }

  var reason: String {
    switch self {
    case .person(let card): return card.ask.reason
    case .auto(let decision): return decision.decided.reason
    }
  }

  var kind: NodPermissionKind {
    switch self {
    case .person(let card): return card.ask.kind
    case .auto(let decision): return decision.decided.kind
    }
  }

  var isRefused: Bool {
    switch self {
    case .person(let card): return card.decision == .deny && !card.isDropped
    case .auto(let decision): return decision.decided.decision == .deny
    }
  }

  var at: Date? {
    switch self {
    case .person(let card): return card.askedAt
    case .auto(let decision): return decision.at
    }
  }

  fileprivate var wait: NodSpan? {
    guard case .person(let card) = self else { return nil }
    return NodSpan(from: card.askedAt, to: card.decidedAt)
  }

  var symbol: String {
    if case .person(let card) = self, card.isDropped { return "clock" }
    return isRefused ? "xmark" : "checkmark"
  }

  /// `allowed by you`, `refused by Auto`.
  func words(_ engine: NodEngine?) -> String {
    switch self {
    case .person(let card):
      if card.isDropped { return "not answered" }
      if card.isInChat { return "you sent a message instead" }
      return card.decision == .deny ? "refused by you" : "allowed by you"
    case .auto(let decision):
      let who = decision.decided.by == "provider" ? engine?.shortName ?? "Auto" : "Auto"
      return (isRefused ? "refused by " : "allowed by ") + who
    }
  }

  /// A title is one line, and a long one is cut.
  static func names(_ subject: String, _ call: NodEvent.ToolCall) -> Bool {
    func oneLine(_ text: String) -> String {
      text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    if let whole = call.command { return oneLine(subject) == oneLine(whole) }
    let title = oneLine(call.title)
    if title.hasSuffix("…") { return oneLine(subject).hasPrefix(title.dropLast()) }
    return oneLine(subject) == title
  }

  func names(_ call: NodEvent.ToolCall) -> Bool {
    switch kind {
    case .shell, .network: return Self.names(subject, call)
    case .editOutsideWorktree, .mcpTool, .messageLoop:
      let name = NodStepText(call).subject
      return !name.isEmpty && (subject == name || subject.hasSuffix("/" + name))
    }
  }
}

extension NodTranscript.HunkCard {
  fileprivate var wait: NodSpan? {
    staged.autoAccepted ? nil : NodSpan(from: stagedAt, to: resolvedAt)
  }
}

extension NodEngine {
  var shortName: String {
    switch self {
    case .claudeAgentSDK: return "Claude"
    case .copilotSDK: return "Copilot"
    case .codex, .openCode, .antigravity: return displayName
    }
  }
}

/// A stretch of time.
struct NodSpan: Equatable {
  var from: Date
  var to: Date

  var length: TimeInterval { to.timeIntervalSince(from) }

  init(from: Date, to: Date) {
    self.from = from
    self.to = max(from, to)
  }

  init?(from: Date?, to: Date?) {
    guard let from, let to, to > from else { return nil }
    self.init(from: from, to: to)
  }

  static func joined(_ spans: [NodSpan]) -> [NodSpan] {
    var joined: [NodSpan] = []
    for span in spans.sorted(by: { $0.from < $1.from }) {
      if let last = joined.last, span.from <= last.to {
        joined[joined.count - 1].to = max(last.to, span.to)
      } else {
        joined.append(span)
      }
    }
    return joined
  }

  static func total(_ spans: [NodSpan]) -> TimeInterval {
    joined(spans).map(\.length).reduce(0, +)
  }

  /// `spans` without the parts that `others` cover.
  static func subtract(_ others: [NodSpan], from spans: [NodSpan]) -> [NodSpan] {
    let others = joined(others)
    var left: [NodSpan] = []
    var next = 0
    for span in joined(spans) {
      var from = span.from
      while next < others.count, others[next].to <= from { next += 1 }
      var index = next
      while index < others.count, others[index].from < span.to {
        if others[index].from > from { left.append(NodSpan(from: from, to: others[index].from)) }
        from = max(from, others[index].to)
        index += 1
      }
      if from < span.to { left.append(NodSpan(from: from, to: span.to)) }
    }
    return left
  }
}
