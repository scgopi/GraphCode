import Foundation
import GraphcodeKit

/// Nod's event log folded into what the chat pane draws: turns, each holding the prompt
/// that started it and the work cards it produced, plus the state that sits outside any
/// one turn — the latest goal check, usage, the queued messages, the live activity line
/// and whichever failure is showing.
///
/// Pure and replayable: the pane rebuilds it from `events.jsonl` on open, and applies the
/// same records one at a time as the tail delivers them, so a reopened loop and a live one
/// draw the same thing.
struct NodTranscript: Equatable {
  struct Session: Equatable {
    var engine: NodEngine
    var model: String
    var conversationID: String
    /// Which Nod it runs. `nil` from releases that did not say.
    var program: String?
    /// It takes up the installed Nod itself.
    var renews = false
    var instructions: [NodEvent.Instructions] = []
  }

  struct Turn: Equatable, Identifiable {
    var number: Int
    var origin: NodTurnOrigin
    var startedAt: Date
    var prompt: NodEvent.UserMessage?
    var items: [Item] = []
    /// Sent into this turn, and not read by Nod yet.
    var unread: Set<String> = []
    var ended: NodEvent.TurnEnded?
    var endedAt: Date?
    /// Closed by the next turn starting without ever writing `turnEnded` — the runtime was
    /// stopped or killed mid-turn.
    var wasInterrupted = false
    /// The turn whose message was sent again as this one's.
    var replaces: Int?

    var wasStopped: Bool { ended?.stopped == true }
    /// Its runtime ended in the middle of it, with or without the time to say so.
    var wasCut: Bool { wasInterrupted || ended?.cut == true }

    var id: Int { number }
    var isRunning: Bool { ended == nil && !wasInterrupted }
  }

  enum Item: Equatable, Identifiable {
    case text(Message)
    /// A note steered into the running turn, picked up at the next tool boundary.
    case steer(NodEvent.UserMessage)
    case tool(ToolCard)
    case hunk(HunkCard)
    case permission(PermissionCard)
    case autoDecision(AutoDecision)
    case goalCheck(NodEvent.GoalCheck)
    case plan(PlanCard)
    case mailDraft(NodEvent.MailDraft)
    case mailSent(SentMail)
    case thought(Thought)
    case checklist(NodEvent.Checklist)
    case helpers(HelperGroup)
    case question(QuestionCard)
    case conflict(ConflictCard)
    case serverLine(ServerLine)

    var id: String {
      switch self {
      case .text(let message): return "text:\(message.id)"
      case .steer(let message): return "steer:\(message.id)"
      case .tool(let card): return "tool:\(card.call.callID)"
      case .hunk(let card): return "hunk:\(card.staged.hunkID)"
      case .permission(let card): return "ask:\(card.ask.askID)"
      case .autoDecision(let decision): return "auto:\(decision.seq)"
      case .goalCheck(let check): return "goal:\(check.turn)"
      case .plan(let card): return "plan:\(card.plan.planID)"
      case .thought(let thought): return "thought:\(thought.id)"
      case .checklist(let list): return "list:\(list.listID)"
      case .helpers(let group): return "helpers:\(group.id)"
      case .question(let card): return "question:\(card.asked.askID)"
      case .conflict(let card): return "conflict:\(card.asked.askID)"
      case .mailDraft(let draft): return "draft:\(draft.draftID)"
      case .mailSent(let sent): return "sent:\(sent.mail.messageID)"
      case .serverLine(let line): return "server:\(line.seq):\(line.server.id)"
      }
    }
  }

  struct Message: Equatable {
    var id: String
    var text: String
    var isFinal: Bool
  }

  struct ToolCard: Equatable {
    var call: NodEvent.ToolCall
    var result: NodEvent.ToolResult?
    var startedAt: Date?
    var endedAt: Date?

    var status: NodToolStatus { result?.status ?? .running }
  }

  struct HunkCard: Equatable {
    var staged: NodEvent.HunkStaged
    var resolution: NodEvent.HunkResolved?
    var stagedAt: Date?
    var resolvedAt: Date?

    var decision: NodHunkDecision? {
      resolution?.decision ?? (staged.autoAccepted ? .accept : nil)
    }
  }

  struct PermissionCard: Equatable {
    var ask: NodEvent.PermissionAsked
    var decision: NodPermissionDecision?
    var askedAt: Date?
    var decidedAt: Date?
    /// The turn ended before anybody answered.
    var isDropped = false
    /// The person sent a message instead.
    var isInChat = false
    /// Which run of the runtime asked. Each one counts its asks from the start.
    var run = 0
    /// "Always" was taken back.
    var isForgotten = false
    /// The run that kept the answer has ended.
    var isOver = false

    var key: String { "\(run):\(ask.askID)" }
  }

  struct AutoDecision: Equatable {
    /// The record's own number: the same command can be decided twice in one turn.
    var seq: Int
    var decided: NodEvent.PermissionDecided
    var at: Date?
  }

  struct SentMail: Equatable {
    var mail: NodEvent.MailSent
    var at: Date
  }

  struct ServerLine: Equatable {
    var seq: Int
    var server: NodToolServer
    /// The session it speaks of goes on, so it still changes.
    var isCurrent = true
  }

  private(set) var session: Session?
  private(set) var runs = 0
  var turns: [Turn] = []
  /// The model has these turns only as a summary, so it cannot go back into them. They look like
  /// all others.
  var compactedThrough = 0
  /// The turns after which somebody typed `/compact`.
  var compactAnswers: Set<Int> = []

  func isCompacted(_ turn: Turn) -> Bool { turn.number <= compactedThrough }

  /// What the chat went back over, by the number of its first turn.
  private(set) var replaced: [Int: [Turn]] = [:]
  private var nextReplaces: Int?
  /// Accepted with `delivery: queue` while a turn was running; each one starts a turn of
  /// its own once the current one ends.
  var queued: [NodEvent.UserMessage] = []
  /// From other loops, and starts no turn: it goes along with the person's next message.
  var forPerson: [NodEvent.UserMessage] = []
  var waitsBecause: String?
  /// Came while nothing ran and nothing waited, so it begins the next turn and is no row in the queue.
  var beginsNext: String?
  var waitsUntil: String?
  /// The message of the running turn, when the turn is in the log before it.
  private var awaited: String?
  /// The queued message the person is changing: it keeps its place and does not start.
  var heldMessage: String?
  /// What the runtime said it can do. `nil` from one that is older than the message.
  private(set) var options: NodEvent.Options?
  private(set) var messagesReceived = 0
  private(set) var lastGoalCheck: NodEvent.GoalCheck?
  private(set) var lastGoalCheckAt: Date?
  /// How many goal checks have run, for the header's "checked 2×".
  private(set) var goalCheckCount = 0
  private(set) var usage: NodEvent.Usage?
  /// Dollars and premium requests across every run. Each `usage` is its run's running
  /// total, so the newest one stands for its run and `finished…` holds the runs before it.
  var totalCostUSD: Double { finishedCostUSD + (usage?.costUSD ?? 0) }
  var totalPremiumRequests: Int { finishedPremiumRequests + (usage?.premiumRequests ?? 0) }
  /// Tokens across every run, for engines that report no dollars.
  var totalTokens: Int { finishedTokens + (usage.map { $0.inputTokens + $0.outputTokens } ?? 0) }
  private var finishedTokens = 0
  private var finishedCostUSD: Double = 0
  private var finishedPremiumRequests = 0
  private(set) var activity: String?
  var toolServers: [NodToolServer] = []
  private(set) var failure: NodEvent.Failure?
  private(set) var lastSeq = 0
  private(set) var lastAt = Date.distantPast

  var currentTurn: Turn? { turns.last.flatMap { $0.isRunning ? $0 : nil } }
  var isRunning: Bool { currentTurn != nil }

  /// The permission asks still waiting on a human.
  var openAsks: [NodEvent.PermissionAsked] {
    turns.flatMap(\.items).compactMap {
      if case .permission(let card) = $0, card.isOpen { return card.ask }
      return nil
    }
  }

  init() {}

  init(replaying records: [NodEventRecord]) {
    for record in records { apply(record) }
  }

  mutating func apply(_ record: NodEventRecord) {
    // `seq` restarts at 1 when a resumed runtime opens a new run, which it announces with
    // a `sessionStarted` newer than anything seen; anything else at or below the last
    // seen seq is a replay.
    if record.seq <= lastSeq {
      guard case .sessionStarted = record.event, record.at > lastAt else { return }
    }
    // Another conversation in the same process: what was answered still holds.
    if case .sessionStarted(let started) = record.event, started.sameRun != true {
      runs += 1
      endAnswers()
    }
    lastSeq = record.seq
    lastAt = max(lastAt, record.at)

    if !applyLifecycle(record) && !applyResolution(record.event) {
      applyContent(record.event)
    }
  }

  /// Records about the run and its turns rather than any one card.
  private mutating func applyLifecycle(_ record: NodEventRecord) -> Bool {
    switch record.event {
    case .sessionStarted(let started): startSession(started, at: record.at)
    case .turnStarted(let started):
      startTurn(started, at: record.at)
      replaceToolServers(toolServers)
    case .turnEnded(let ended): endTurn(ended, at: record.at)
    case .usage(let usage): self.usage = usage
    case .compacted(let compacted): compact(compacted)
    case .rewound(let rewound): rewind(rewound)
    case .activity(let activity): self.activity = activity.line
    case .toolServers(let list): replaceToolServers(list.servers)
    case .options(let options): self.options = options
    case .queueChanged(let queue): replaceQueue(queue)
    case .failure(let failure): self.failure = failure
    default: return false
    }
    return true
  }

  /// Records that settle a card already in the transcript.
  private mutating func applyResolution(_ event: NodEvent) -> Bool {
    switch event {
    case .toolResult(let result): resolveTool(result)
    case .hunkResolved(let resolved): resolveHunk(resolved)
    case .permissionResolved(let resolved): resolvePermission(resolved)
    case .permissionForgotten(let forgotten): forgetPermission(forgotten)
    case .questionResolved(let resolved) where resolved.unasked != nil: return false
    case .planResolved, .questionResolved, .conflictResolved, .helperText: resolveCard(event)
    default: return false
    }
    return true
  }

  /// Records that add to the transcript.
  private mutating func applyContent(_ event: NodEvent) {
    let openTurn = currentTurn?.number ?? turns.last?.number ?? 0
    switch event {
    case .userMessage(let message):
      messagesReceived += 1
      receive(message)
    case .assistantText(let text): appendText(text)
    case .toolCall(let call):
      append(.tool(ToolCard(call: call, startedAt: lastAt)), toTurn: call.turn)
    case .hunkStaged(let staged):
      append(.hunk(HunkCard(staged: staged, stagedAt: lastAt)), toTurn: staged.turn)
    case .permissionAsked(let ask):
      append(.permission(PermissionCard(ask: ask, askedAt: lastAt, run: runs)), toTurn: openTurn)
    case .permissionDecided(let decided):
      append(
        .autoDecision(AutoDecision(seq: lastSeq, decided: decided, at: lastAt)), toTurn: openTurn)
    case .goalCheck(let check): recordGoalCheck(check)
    case .planProposed(let plan): propose(plan, inTurn: openTurn)
    case .thinking(let thinking): appendThought(thinking)
    case .checklist(let list): updateChecklist(list)
    case .helper(let helper): updateHelper(helper)
    case .questionAsked(let asked):
      append(.question(QuestionCard(asked: asked, askedAt: lastAt)), toTurn: asked.turn)
    case .questionResolved(let resolved): appendUnasked(resolved, inTurn: openTurn)
    case .conflictAsked(let asked):
      append(.conflict(ConflictCard(asked: asked, askedAt: lastAt)), toTurn: asked.turn)
    case .mailDraft(let draft): append(.mailDraft(draft), toTurn: openTurn)
    case .mailSent(let mail): recordSent(SentMail(mail: mail, at: lastAt), inTurn: openTurn)
    default: break
    }
  }

  private mutating func startSession(_ started: NodEvent.SessionStarted, at date: Date) {
    closeRunningTurn(at: date)
    finishedTokens = totalTokens
    usage?.inputTokens = 0
    usage?.outputTokens = 0
    finishedCostUSD = totalCostUSD
    finishedPremiumRequests = totalPremiumRequests
    usage?.costUSD = nil
    usage?.premiumRequests = nil
    if let session, session.engine != started.engine {
      forgetMarks()
      usage?.planLeft = nil
    }
    closeServerLines()
    session = Session(
      engine: started.engine, model: started.model, conversationID: started.conversationID,
      program: started.program, renews: started.renews == true,
      instructions: started.instructions ?? [])
    clearFailure([.signInExpired, .engineError, .engineUnavailable])
  }

  private mutating func startTurn(_ started: NodEvent.TurnStarted, at date: Date) {
    closeRunningTurn(at: date)
    var turn = Turn(number: started.turn, origin: started.origin, startedAt: date)
    turn.prompt = takePrompt(of: started)
    awaited = turn.prompt == nil ? started.messageID : nil
    // A restart came before the agent got the message, so its turn begins again.
    if let id = started.messageID, let last = turns.last, last.wasCut, last.prompt?.id == id,
      last.items.allSatisfy({ if case .steer = $0 { true } else { false } })
    {
      turns.removeLast()
    }
    turn.items = forPerson.map { .steer($0) }
    forPerson = []
    beginsNext = nil
    waitsBecause = nil
    waitsUntil = nil
    if turn.prompt != nil {
      if turn.prompt?.id == heldMessage { heldMessage = nil }
      turn.replaces = nextReplaces
      nextReplaces = nil
    }
    turns.append(turn)
    clearFailure([.spendCap, .permissionUnavailable])
  }

  private mutating func endTurn(_ ended: NodEvent.TurnEnded, at date: Date) {
    guard let index = turns.lastIndex(where: { $0.number == ended.turn }) else { return }
    turns[index].ended = ended
    turns[index].endedAt = date
    turns[index].dropOpenCards()
    activity = nil
  }

  private mutating func compact(_ compacted: NodEvent.Compacted) {
    compactedThrough = max(compactedThrough, compacted.throughTurn)
    if compacted.isAsked == true, let last = turns.last { compactAnswers.insert(last.number) }
    clearFailure([.contextFull])
  }

  private mutating func rewind(_ rewound: NodEvent.Rewound) {
    guard let start = turns.firstIndex(where: { $0.number >= rewound.fromTurn }) else { return }
    replaced[turns[start].number] = Array(turns[start...])
    nextReplaces = turns[start].number
    turns.removeSubrange(start...)
  }

  /// The places belong to a conversation this engine does not have.
  private mutating func forgetMarks() {
    for index in turns.indices { turns[index].ended?.mark = nil }
  }

  private mutating func recordGoalCheck(_ check: NodEvent.GoalCheck) {
    lastGoalCheck = check
    lastGoalCheckAt = lastAt
    goalCheckCount += 1
    append(.goalCheck(check), toTurn: check.turn)
  }

  /// A failure stays up until what ends it happens: a new run for sign-in, the next turn
  /// for a spend cap, a compaction for a full context.
  private mutating func clearFailure(_ kinds: Set<NodFailureKind>) {
    if let kind = failure?.kind, kinds.contains(kind) { failure = nil }
  }
}

extension NodTranscript {
  private mutating func resolveTool(_ result: NodEvent.ToolResult) {
    let endedAt = lastAt
    updateItems { item in
      guard case .tool(var card) = item, card.call.callID == result.callID else { return false }
      card.result = result
      card.endedAt = endedAt
      item = .tool(card)
      return true
    }
    if let index = turns.indices.last { turns[index].readIfStepIsOver() }
  }

  private mutating func resolveHunk(_ resolved: NodEvent.HunkResolved) {
    let resolvedAt = lastAt
    updateItems { item in
      guard case .hunk(var card) = item, card.staged.hunkID == resolved.hunkID else {
        return false
      }
      card.resolution = resolved
      card.resolvedAt = resolvedAt
      item = .hunk(card)
      return true
    }
  }

  /// A queued message belongs to the turn it will start; a steer belongs to the turn it
  /// lands in. A message accepted while idle is the prompt of the turn about to start —
  /// whichever of the two records the runtime writes first.
  private mutating func receive(_ message: NodEvent.UserMessage) {
    if message.delivery == .steer, let index = runningTurnIndex {
      turns[index].items.append(.steer(message))
      turns[index].unread.insert(message.id)
      return
    }
    if let index = runningTurnIndex, turns[index].prompt == nil,
      awaited == message.id
        || awaited == nil && turns[index].items.isEmpty && turns[index].origin.carriesPrompt
    {
      turns[index].prompt = message
      awaited = nil
      return
    }
    // Sent, so it is no row in the queue.
    if message.delivery == .steer || session?.engine == .antigravity && message.isFromOthers {
      forPerson.append(message)
    } else {
      if runningTurnIndex == nil, queued.isEmpty { beginsNext = message.id }
      queued.append(message)
    }
  }

  private mutating func appendText(_ text: NodEvent.AssistantText) {
    guard let turnIndex = index(ofTurn: text.turn) else { return }
    if let itemIndex = turns[turnIndex].items.lastIndex(where: {
      if case .text(let message) = $0 { return message.id == text.messageID }
      return false
    }), case .text(var message) = turns[turnIndex].items[itemIndex] {
      message.text += text.delta
      message.isFinal = message.isFinal || text.final
      turns[turnIndex].items[itemIndex] = .text(message)
    } else {
      turns[turnIndex].items.append(
        .text(Message(id: text.messageID, text: text.delta, isFinal: text.final)))
    }
  }

  mutating func append(_ item: Item, toTurn number: Int) {
    guard let index = index(ofTurn: number) else { return }
    turns[index].items.append(item)
  }

  /// The turn a record names, or — for one that names a turn this log never started, as a
  /// runtime resumed mid-turn would — a stand-in so its cards are not dropped.
  mutating func index(ofTurn number: Int) -> Int? {
    if let index = turns.lastIndex(where: { $0.number == number }) { return index }
    turns.append(Turn(number: number, origin: .user, startedAt: .distantPast))
    return turns.count - 1
  }

  private var runningTurnIndex: Int? {
    guard let last = turns.indices.last, turns[last].isRunning else { return nil }
    return last
  }

  /// A turn that never wrote `turnEnded` — the runtime was killed mid-turn — is closed by
  /// the next one starting, so only one turn ever reads as running.
  private mutating func closeRunningTurn(at date: Date) {
    guard let index = runningTurnIndex else { return }
    turns[index].wasInterrupted = true
    turns[index].endedAt = date
    turns[index].dropOpenCards()
  }

  /// Newest first: a result or resolution is for a card near the end of the log.
  mutating func updateItems(_ update: (inout Item) -> Bool) {
    for turnIndex in turns.indices.reversed() {
      for itemIndex in turns[turnIndex].items.indices.reversed()
      where update(&turns[turnIndex].items[itemIndex]) {
        return
      }
    }
  }
}

extension NodTurnOrigin {
  /// Whether a turn of this origin starts from a message the human (or a peer) sent,
  /// rather than from the runtime itself.
  var carriesPrompt: Bool {
    switch self {
    case .user, .queue, .handoff, .mail: return true
    case .steer, .timer, .goalCheck: return false
    }
  }
}
