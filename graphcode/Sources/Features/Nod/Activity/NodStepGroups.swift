import Foundation
import GraphcodeKit

extension NodChatPresentation {
  static func blocks(for turn: NodTranscript.Turn) -> [NodTurnBlock] {
    var blocks: [NodTurnBlock] = []
    var steps = NodStepGroup(isTurnOver: !turn.isRunning)
    var reviewed: Set<String> = []

    func close(isLatest: Bool = false) {
      if let activity = steps.activity(in: turn, isLatest: isLatest) {
        blocks.append(.activity(activity))
      }
      blocks += steps.cards
      steps = NodStepGroup(isTurnOver: !turn.isRunning)
    }
    /// The steps go on around a card. One that came before all of them stays before them.
    func add(_ card: NodTurnBlock) {
      if steps.steps.isEmpty { blocks.append(card) } else { steps.cards.append(card) }
    }

    for item in turn.items {
      if steps.add(item) { continue }
      switch item {
      case .text(let message) where message.text.allSatisfy(\.isWhitespace): continue
      case .hunk(let card):
        steps.wait(for: card)
        guard reviewed.insert(card.staged.file).inserted else { continue }
        add(.review(turn.openHunks(from: card)))
      case .permission, .question, .conflict, .checklist, .helpers, .mailDraft:
        steps.wait(for: item)
        add(.item(item))
      default:
        close()
        blocks.append(.item(item))
      }
    }
    close(isLatest: turn.isRunning)
    return blocks
  }
}

/// The steps since the last piece of text.
private struct NodStepGroup {
  /// How far back the call of a permission is looked for, so long chats stay quick.
  private static let reach = 50

  let isTurnOver: Bool
  private(set) var steps: [NodStep] = []
  var cards: [NodTurnBlock] = []
  private var id: String?
  private var startedAt: Date?

  /// Older compilers would make their own one private, because of `id` and `startedAt`.
  init(isTurnOver: Bool) { self.isTurnOver = isTurnOver }

  mutating func add(_ item: NodTranscript.Item) -> Bool {
    switch item {
    case .tool(let card):
      begin(item, at: card.startedAt)
      add(NodStep(id: item.id, kind: .tool(card)), call: card)
    case .hunk(let card):
      guard card.decision != nil || isTurnOver else { return false }
      begin(item, at: nil)
      add(NodStep(id: item.id, kind: .edit, edits: [card]), hunk: card)
    case .thought(let thought):
      begin(item, at: thought.startedAt)
      if let seconds = thought.seconds, !thought.isSilent || seconds >= 1 {
        steps.append(NodStep(id: item.id, kind: .thought(thought)))
      }
    case .mailSent(let sent):
      begin(item, at: nil)
      steps.append(NodStep(id: item.id, kind: .sent(sent)))
    case .permission(let card):
      begin(item, at: nil)
      guard !card.isOpen else { return false }
      add(.person(card), id: item.id)
    case .autoDecision(let decision):
      begin(item, at: nil)
      add(.auto(decision), id: item.id)
    case .question(let card) where card.isUnasked:
      return false
    case .question(let card):
      begin(item, at: nil)
      guard !card.isOpen else { return false }
      steps.append(NodStep(id: item.id, kind: .answered(item)))
    case .conflict(let card):
      begin(item, at: nil)
      guard !card.isOpen else { return false }
      steps.append(NodStep(id: item.id, kind: .answered(item)))
    default:
      return false
    }
    return true
  }

  /// Named after what came first, so that it keeps its name and stays open while more arrives.
  private mutating func begin(_ item: NodTranscript.Item, at date: Date?) {
    if id == nil { id = "act:\(item.id)" }
    if startedAt == nil { startedAt = date }
  }

  func activity(in turn: NodTranscript.Turn, isLatest: Bool) -> NodActivity? {
    guard let id, !steps.isEmpty else { return nil }
    var activity = NodActivity(
      id: id, steps: steps, startedAt: startedAt, isTurnOver: isTurnOver)
    if isLatest { activity.now = now(turn, since: activity.since) }
    return activity
  }

  private func now(_ turn: NodTranscript.Turn, since: Date?) -> NodActivity.Now {
    let running = steps.filter { $0.isRunning && !$0.isWaiting }.compactMap(\.tool)
    if let last = running.last {
      let more = running.count > 1 ? " and \(running.count - 1) more" : ""
      return NodActivity.Now(
        text: (last.call.purpose ?? NodStepText(last.call).now) + more,
        since: since ?? last.startedAt,
        call: NodToolVerb(last.call) == .shell ? last : nil)
    }
    if turn.isWaiting { return NodActivity.Now(text: "Waiting for your answer") }
    return NodActivity.Now(
      text: turn.runningThought == nil ? "Working" : "Thinking", since: since ?? turn.startedAt)
  }

  // MARK: Cards

  mutating func wait(for hunk: NodTranscript.HunkCard) {
    if let index = steps.lastIndex(where: { $0.isRunning && Self.isSameFile($0, hunk) }) {
      steps[index].isWaiting = true
    }
  }

  mutating func wait(for item: NodTranscript.Item) {
    switch item {
    case .permission(let card):
      if let index = call(for: .person(card)) { steps[index].isWaiting = true }
    case .conflict(let card):
      let name = (card.asked.file as NSString).lastPathComponent
      if let index = steps.lastIndex(where: { step in
        step.isRunning && step.tool.map { NodStepText($0.call).subject == name } == true
      }) {
        steps[index].isWaiting = true
      }
    default: break
    }
  }

  // MARK: Permissions

  private mutating func add(_ permission: NodStepPermission, id: String) {
    if let index = call(for: permission) {
      steps[index].permissions.append(permission)
    } else {
      steps.append(NodStep(id: id, kind: .permission, permissions: [permission]))
    }
  }

  /// The call a permission is for: one that was open when it was asked for. The names decide,
  /// and where they do not say, the only call there was.
  private func call(for permission: NodStepPermission) -> Int? {
    let open = steps.indices.suffix(Self.reach).filter { index in
      guard let span = steps[index].span, steps[index].tool != nil else { return false }
      guard let at = permission.at else { return true }
      return span.from <= at && at <= span.to
    }
    let named = open.filter { index in
      steps[index].tool.map { permission.names($0.call) } == true
    }
    if let index = named.first(where: { steps[$0].permissions.isEmpty }) ?? named.last {
      return index
    }
    let isCommand = permission.kind == .shell || permission.kind == .network
    guard open.count == 1, let call = steps[open[0]].tool?.call,
      isCommand == (NodToolVerb(call) == .shell)
    else { return nil }
    return open[0]
  }

  private mutating func add(_ step: NodStep, call card: NodTranscript.ToolCard) {
    if let last = steps.last {
      if last.kind == .edit, last.edits.allSatisfy({ Self.isSameFile(step, $0) }) {
        steps[steps.count - 1] = NodStep(id: step.id, kind: step.kind, edits: last.edits)
        return
      }
      if last.kind == .permission, !last.isRefused,
        last.permissions.allSatisfy({ $0.names(card.call) })
      {
        steps[steps.count - 1] = NodStep(
          id: step.id, kind: step.kind, permissions: last.permissions)
        return
      }
    }
    steps.append(step)
  }

  // MARK: Edits

  /// An edit and the tool call that made it are one step, whichever was written first.
  private mutating func add(_ step: NodStep, hunk: NodTranscript.HunkCard) {
    if let index = steps.lastIndex(where: {
      Self.isSameFile($0, hunk) || $0.edits.first?.staged.file == hunk.staged.file
    }) {
      steps[index].edits.append(hunk)
    } else {
      steps.append(step)
    }
  }

  private static func isSameFile(_ step: NodStep, _ hunk: NodTranscript.HunkCard) -> Bool {
    guard let call = step.tool?.call, NodToolVerb(call) == .edit else { return false }
    return NodStepText(call).subject == (hunk.staged.file as NSString).lastPathComponent
  }
}

extension NodStepText {
  var now: String { [running, subject].filter { !$0.isEmpty }.joined(separator: " ") }
}
