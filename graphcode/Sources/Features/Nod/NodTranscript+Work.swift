import Foundation
import GraphcodeKit

/// What Nod shows of its own work, and what it asks: thinking, the checklist, helpers,
/// questions, plans, and files another chat is changing.
extension NodTranscript {
  struct Thought: Equatable {
    var id: String
    var text: String
    var startedAt: Date
    /// Set once it is over.
    var seconds: TimeInterval?
  }

  struct Helper: Equatable, Identifiable {
    var id: String
    var title: String
    var line: String?
    var status: NodHelperStatus
    var startedAt: Date
    var seconds: TimeInterval?
    /// What the helper itself wrote.
    var texts: [String] = []
  }

  /// Helpers that were at work at the same time.
  struct HelperGroup: Equatable {
    var helpers: [Helper]
    var id: String { helpers.first?.id ?? "" }
    var isWorking: Bool { helpers.contains { $0.status == .running } }
  }

  struct QuestionCard: Equatable {
    var asked: NodEvent.QuestionAsked
    var resolved: NodEvent.QuestionResolved?
    var askedAt: Date?
    var resolvedAt: Date?
    var isDropped = false
    var isOpen: Bool { resolved == nil && !isDropped }
    var isUnasked: Bool { resolved?.unasked != nil }
  }

  struct ConflictCard: Equatable {
    var asked: NodEvent.ConflictAsked
    var decision: NodConflictDecision?
    var askedAt: Date?
    var resolvedAt: Date?
    var isDropped = false
    /// The person sent a message instead.
    var isInChat = false
    var isOpen: Bool { decision == nil && !isDropped }
  }

  struct PlanCard: Equatable {
    var plan: NodEvent.PlanProposed
    var resolved: NodEvent.PlanResolved?
    var resolvedAt: Date?
    /// A later plan took its place.
    var isReplaced = false
    var isOpen: Bool { resolved == nil && !isReplaced }
  }

  /// Something that waits for the person's answer, in the order the chat shows it.
  enum OpenCard: Equatable {
    case permission(NodEvent.PermissionAsked)
    case question(NodEvent.QuestionAsked)
    case conflict(NodEvent.ConflictAsked)
    case review([HunkCard])
    case plan(NodEvent.PlanProposed)

    var id: String {
      switch self {
      case .permission(let ask): return ask.askID
      case .question(let ask): return ask.askID
      case .conflict(let ask): return ask.askID
      case .review(let hunks): return hunks.first?.staged.hunkID ?? ""
      case .plan(let plan): return plan.planID
      }
    }
  }

  /// What a message sent now can answer.
  var openAskIDs: [String] {
    (turns.last?.items ?? []).compactMap {
      switch $0 {
      case .permission(let card) where card.isOpen: card.ask.askID
      case .question(let card) where card.isOpen: card.asked.askID
      case .conflict(let card) where card.isOpen: card.asked.askID
      default: nil
      }
    }
  }

  /// The card the keyboard answers: the oldest one Nod waits at, else the newest plan.
  var openCard: OpenCard? {
    guard let turn = turns.last else { return nil }
    for item in turn.items {
      switch item {
      case .permission(let card) where card.isOpen: return .permission(card.ask)
      case .question(let card) where card.isOpen: return .question(card.asked)
      case .conflict(let card) where card.isOpen: return .conflict(card.asked)
      case .hunk(let card) where card.decision == nil && turn.isRunning:
        return .review(turn.openHunks(from: card))
      default: continue
      }
    }
    guard !turn.isRunning else { return nil }
    for case .plan(let card) in turn.items.reversed() where card.isOpen {
      return .plan(card.plan)
    }
    return nil
  }

  /// The step Nod is at, for the line above the message box.
  var currentStep: String? {
    guard let turn = currentTurn else { return nil }
    for case .checklist(let list) in turn.items.reversed() {
      return list.items.first { $0.status == .current }?.text
    }
    return nil
  }

  func plan(id: String) -> NodEvent.PlanProposed? {
    for turn in turns.reversed() {
      for case .plan(let card) in turn.items.reversed() where card.plan.planID == id {
        return card.plan
      }
    }
    return nil
  }

  // MARK: Applying

  /// Without a name, as in an older log, it is the first that waits.
  mutating func takePrompt(of started: NodEvent.TurnStarted) -> NodEvent.UserMessage? {
    guard let id = started.messageID else {
      guard started.origin.carriesPrompt else { return nil }
      if !queued.isEmpty { return queued.removeFirst() }
      return forPerson.firstIndex { !$0.isFromOthers }.map { forPerson.remove(at: $0) }
    }
    if let index = queued.firstIndex(where: { $0.id == id }) { return queued.remove(at: index) }
    return forPerson.firstIndex { $0.id == id }.map { forPerson.remove(at: $0) }
  }

  mutating func replaceQueue(_ changed: NodEvent.QueueChanged) {
    var known = Dictionary((queued + forPerson).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    heldMessage = changed.items.first(where: \.held)?.id
    waitsBecause = changed.waitsBecause
    waitsUntil = changed.waitsUntil
    if let waiting = changed.forPerson {
      let ids = Set(waiting.map(\.id))
      for turn in turns.indices.suffix(ids.isEmpty ? 0 : 1) {
        turns[turn].items.removeAll { item in
          guard case .steer(let message) = item, ids.contains(message.id) else { return false }
          known[message.id] = message
          return true
        }
      }
      forPerson = Self.messages(waiting, known: known)
    } else {
      // Another provider took over, and starts turns with what waited.
      forPerson.removeAll { message in changed.items.contains { $0.id == message.id } }
    }
    queued = Self.messages(changed.items, known: known)
    beginsNext = nil
  }

  /// Only a used-up plan, a failure or a plan that waits for an answer holds messages of loops back.
  func isHeldBack(_ message: NodEvent.UserMessage) -> Bool {
    message.isFromOthers && waitsBecause != nil && waitsBecause != "stopped"
  }

  /// When Nod gets the messages of other loops that wait.
  var whenWaitingMailGoes: String {
    guard waitsBecause == "usedUp" else { return "Nod gets it with whatever you write next." }
    return waitsUntil == nil
      ? "Your plan is used up. Nod gets it when you write."
      : "Your plan is used up. Nod gets it when the plan is back, or when you write."
  }

  private static func messages(_ items: [NodQueued], known: [String: NodEvent.UserMessage])
    -> [NodEvent.UserMessage]
  {
    items.map { item in
      var message =
        known[item.id]
        ?? NodEvent.UserMessage(
          id: item.id, text: item.text, delivery: .queue, attachments: [], fromNodeID: nil)
      message.text = item.text
      message.attachments = item.attachments
      return message
    }
  }

  mutating func propose(_ plan: NodEvent.PlanProposed, inTurn number: Int) {
    for turn in turns.indices {
      for index in turns[turn].items.indices {
        guard case .plan(var card) = turns[turn].items[index], card.isOpen else { continue }
        card.isReplaced = true
        turns[turn].items[index] = .plan(card)
      }
    }
    append(.plan(PlanCard(plan: plan)), toTurn: number)
  }

  /// A draft that was sent is not a draft any more: the line takes its place.
  mutating func recordSent(_ sent: SentMail, inTurn number: Int) {
    var wasDraft = false
    updateItems { item in
      guard case .mailDraft(let draft) = item, draft.draftID == sent.mail.messageID else {
        return false
      }
      item = .mailSent(sent)
      wasDraft = true
      return true
    }
    if !wasDraft { append(.mailSent(sent), toTurn: number) }
  }

  mutating func appendThought(_ thinking: NodEvent.Thinking) {
    guard let turn = index(ofTurn: thinking.turn) else { return }
    let known = turns[turn].items.lastIndex {
      if case .thought(let thought) = $0 { return thought.id == thinking.thinkingID }
      return false
    }
    var thought = Thought(id: thinking.thinkingID, text: "", startedAt: lastAt)
    if let known, case .thought(let earlier) = turns[turn].items[known] { thought = earlier }
    thought.text += thinking.delta
    if thinking.final {
      thought.seconds =
        thinking.durationMs.map { Double($0) / 1000 } ?? lastAt.timeIntervalSince(thought.startedAt)
    }
    if let known {
      turns[turn].items[known] = .thought(thought)
    } else {
      turns[turn].items.append(.thought(thought))
    }
  }

  /// A list stays where Nod first wrote it. Carried on in a later turn, it is shown there.
  mutating func updateChecklist(_ list: NodEvent.Checklist) {
    guard let turn = index(ofTurn: list.turn) else { return }
    let known = turns[turn].items.firstIndex {
      if case .checklist(let shown) = $0 { return shown.listID == list.listID }
      return false
    }
    if let known {
      turns[turn].items[known] = .checklist(list)
    } else {
      turns[turn].items.append(.checklist(list))
    }
  }

  mutating func updateHelper(_ event: NodEvent.Helper) {
    guard let turn = index(ofTurn: event.turn) else { return }
    var place: Int?
    for (index, item) in turns[turn].items.enumerated() {
      guard case .helpers(let group) = item else { continue }
      if group.isWorking || group.helpers.contains(where: { $0.id == event.helperID }) {
        place = index
      }
    }
    var group = HelperGroup(helpers: [])
    if let place, case .helpers(let known) = turns[turn].items[place] { group = known }
    let known = group.helpers.firstIndex { $0.id == event.helperID }
    var helper =
      known.map { group.helpers[$0] }
      ?? Helper(id: event.helperID, title: event.title, status: event.status, startedAt: lastAt)
    helper.title = event.title
    helper.line = event.line ?? helper.line
    helper.status = event.status
    if event.status != .running {
      helper.seconds =
        event.durationMs.map { Double($0) / 1000 } ?? lastAt.timeIntervalSince(helper.startedAt)
    }
    if let known { group.helpers[known] = helper } else { group.helpers.append(helper) }
    if let place {
      turns[turn].items[place] = .helpers(group)
    } else {
      turns[turn].items.append(.helpers(group))
    }
  }

  mutating func appendUnasked(_ resolved: NodEvent.QuestionResolved, inTurn openTurn: Int) {
    let turn = resolved.turn ?? openTurn
    let asked = NodEvent.QuestionAsked(
      turn: turn, askID: resolved.askID, questions: resolved.unasked ?? [])
    append(
      .question(
        QuestionCard(asked: asked, resolved: resolved, askedAt: lastAt, resolvedAt: lastAt)),
      toTurn: turn)
  }

  mutating func resolveCard(_ event: NodEvent) {
    let at = lastAt
    updateItems { item in
      switch (event, item) {
      case (.planResolved(let resolved), .plan(var card)) where card.plan.planID == resolved.planID:
        card.resolved = resolved
        card.resolvedAt = at
        item = .plan(card)
      case (.questionResolved(let resolved), .question(var card))
      where card.asked.askID == resolved.askID:
        card.resolved = resolved
        card.resolvedAt = at
        item = .question(card)
      case (.conflictResolved(let resolved), .conflict(var card))
      where card.asked.askID == resolved.askID:
        card.decision = resolved.decision
        card.isInChat = resolved.inChat == true
        card.resolvedAt = at
        item = .conflict(card)
      case (.helperText(let text), .helpers(var group)):
        guard let index = group.helpers.firstIndex(where: { $0.id == text.helperID }) else {
          return false
        }
        group.helpers[index].texts.append(text.text)
        item = .helpers(group)
      default:
        return false
      }
      return true
    }
  }
}

extension NodEvent.UserMessage {
  var isFromOthers: Bool { fromNodeID != nil || text.hasPrefix("[graphcode] ") }
}

extension NodTranscript.PermissionCard {
  var isOpen: Bool { decision == nil && !isDropped }
}

extension NodTranscript.Turn {
  /// What Nod is thinking now, as long as nothing came after it.
  var runningThought: NodTranscript.Thought? {
    guard isRunning, case .thought(let thought) = items.last, thought.seconds == nil else {
      return nil
    }
    return thought
  }

  /// A card of this turn holds Nod up, so it does not say that it works.
  var isWaiting: Bool {
    guard isRunning else { return false }
    return items.contains { item in
      switch item {
      case .permission(let card): return card.isOpen
      case .question(let card): return card.isOpen
      case .conflict(let card): return card.isOpen
      case .hunk(let card): return card.decision == nil
      default: return false
      }
    }
  }

  /// The edits that wait together with this one: the rest of the same file's.
  func openHunks(from first: NodTranscript.HunkCard) -> [NodTranscript.HunkCard] {
    items.compactMap { item in
      guard case .hunk(let card) = item, card.decision == nil,
        card.staged.file == first.staged.file
      else { return nil }
      return card
    }
  }

  /// Every provider hands a message over after a tool's result, and asks its model again only
  /// when none of the tools it runs together is left.
  mutating func readIfStepIsOver() {
    guard !unread.isEmpty else { return }
    let isInStep = items.contains { item in
      if case .tool(let card) = item { return card.result == nil } else { return false }
    }
    if !isInStep { unread = [] }
  }

  /// Edits under review hold back what the person sent.
  func waitsForReview(_ message: NodEvent.UserMessage) -> Bool {
    guard isRunning, !message.isFromOthers, unread.contains(message.id) else { return false }
    return items.contains { item in
      if case .hunk(let card) = item { return card.decision == nil } else { return false }
    }
  }

  /// Nobody waits for an answer once the turn is over. A stop denies what was open just
  /// before it ends the turn, which is not a person's no.
  mutating func dropOpenCards() {
    for index in items.indices {
      switch items[index] {
      case .permission(var card):
        let wasStop = wasStopped && card.decision == .deny && card.decidedAt == endedAt
        guard card.isOpen || wasStop else { continue }
        card.isDropped = true
        items[index] = .permission(card)
      case .question(var card) where card.isOpen:
        card.isDropped = true
        items[index] = .question(card)
      case .conflict(var card) where card.isOpen:
        card.isDropped = true
        items[index] = .conflict(card)
      case .helpers(var group) where group.isWorking:
        for helper in group.helpers.indices where group.helpers[helper].status == .running {
          group.helpers[helper].status = .stopped
          group.helpers[helper].seconds = endedAt?.timeIntervalSince(
            group.helpers[helper].startedAt)
        }
        items[index] = .helpers(group)
      default:
        continue
      }
    }
  }
}
