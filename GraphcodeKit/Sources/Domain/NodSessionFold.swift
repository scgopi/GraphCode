import Foundation

/// How far a goal loop's evaluator says it has got — the card's progress bar.
public struct NodGoalProgress: Codable, Equatable, Sendable {
  public var met: Int
  public var total: Int

  public init(met: Int, total: Int) {
    self.met = met
    self.total = total
  }
}

/// What a Nod loop's canvas card shows beyond what every backend reports. Folded from the
/// event log by the daemon, so the card never reads `events.jsonl` itself.
public struct NodCardState: Codable, Equatable, Sendable {
  public var goalProgress: NodGoalProgress?
  /// The newest permission ask nobody has answered; `answerableFromCard` says whether the
  /// card may offer Allow once or must open the chat.
  public var pendingAsk: NodEvent.PermissionAsked?
  /// What it runs on.
  public var running: NodPick?
  /// As in `NodEvent.Options`; missing from an older Nod or an older host.
  public var pickedModel: String?
  public var answeringModel: String?

  public init(
    goalProgress: NodGoalProgress? = nil, pendingAsk: NodEvent.PermissionAsked? = nil,
    running: NodPick? = nil
  ) {
    self.goalProgress = goalProgress
    self.pendingAsk = pendingAsk
    self.running = running
  }
}

/// The one fold over `events.jsonl` every reading of a Nod session comes from: presence,
/// the live line, usage, the goal verdict and the card state. Only the current run
/// counts — a `sessionStarted` resets everything, because what an earlier process asked
/// or spent says nothing about the one running now.
public struct NodSessionFold: Equatable, Sendable {
  public private(set) var session: NodEvent.SessionStarted?
  /// What the turn boundaries say, before asks and failures are considered.
  public private(set) var turnPresence: Presence?
  public private(set) var openAsks: [NodEvent.PermissionAsked] = []
  /// Questions and same-file asks nobody has answered, oldest first.
  private var openQuestions: [OpenQuestion] = []
  /// Waits for approval until the next turn starts, whatever that turn is about.
  private var openPlan: String?
  /// Cleared by the next turn: a failure is a banner until Nod runs again.
  public private(set) var failure: NodEvent.Failure?
  public private(set) var activity: String?
  public private(set) var usage: NodEvent.Usage?
  public private(set) var usageAt: Date?
  private var pickedModel: String?
  private var answeringModel: String?
  public private(set) var goalCheck: NodEvent.GoalCheck?
  public private(set) var goalCheckAt: Date?
  public private(set) var lastSeq: Int?
  /// The newer commands this runtime takes.
  public private(set) var commands: [String] = []
  /// Messages that go out by themselves. Those that wait for the person are not among them.
  public private(set) var hasQueued = false
  /// A page to sign in to a tool server is there or on its way. It ends with the process.
  public private(set) var isSigningIn = false
  /// From the first tool of each turn to the turn's end. What a helper runs is not in the log, so
  /// the times of single tools would not do.
  public private(set) var toolTimes: [ClosedRange<Date>] = []
  private var toolsSince: Date?
  /// The tool call the live line came from, so its result can clear it. `nil` when the
  /// line came from an `activity` event, which stands until the turn ends.
  private var activityCallID: String?

  private struct OpenQuestion: Equatable, Sendable {
    var askID: String
    var line: String
  }

  public init() {}

  public init(records: some Sequence<NodEventRecord>) {
    for record in records { apply(record) }
  }

  public mutating func apply(_ record: NodEventRecord) {
    lastSeq = record.seq
    switch record.event {
    case .sessionStarted(let started):
      // A plan can still be approved after a restart. What asked in the middle of a turn cannot.
      let plan = started.resumed ? openPlan : nil
      let tools = started.sameRun == true ? (toolTimes, toolsSince) : ([], nil)
      self = NodSessionFold()
      (toolTimes, toolsSince) = tools
      lastSeq = record.seq
      openPlan = plan
      session = started
      turnPresence = .idle
    case .turnStarted:
      turnPresence = .busy
      openPlan = nil
      failure = nil
      setActivity(nil)
    case .toolCall(let call):
      toolsSince = toolsSince ?? record.at
      turnPresence = .busy
      setActivity(call.title, callID: call.callID)
    case .toolResult(let result):
      if result.status != .running, activityCallID == result.callID { setActivity(nil) }
    case .activity(let line):
      setActivity(line.line)
    case .permissionAsked(let ask):
      openAsks.removeAll { $0.askID == ask.askID }
      openAsks.append(ask)
    case .permissionResolved(let resolved):
      openAsks.removeAll { $0.askID == resolved.askID }
    case .questionAsked, .questionResolved, .conflictAsked, .conflictResolved, .planProposed,
      .planResolved:
      applyQuestion(record.event)
    case .failure(let failure):
      self.failure = failure
    case .toolServers(let list):
      isSigningIn = list.servers.contains {
        [.pageComing, .pageReady, .pageOpen].contains($0.state)
      }
    case .helper:
      toolsSince = toolsSince ?? record.at
    case .turnEnded:
      if let begun = toolsSince { toolTimes.append(begun...max(begun, record.at)) }
      toolsSince = nil
      turnPresence = .idle
      setActivity(nil)
    case .usage(let usage):
      self.usage = usage
      usageAt = record.at
    case .options(let options):
      if let model = options.model { session?.model = model }
      pickedModel = options.pickedModel
      answeringModel = options.answeringModel
      commands = options.commands
    case .queueChanged(let queue):
      hasQueued = !queue.items.isEmpty
    case .goalCheck(let check):
      goalCheck = check
      goalCheckAt = record.at
    case .userMessage, .assistantText, .hunkStaged, .hunkResolved, .mailDraft, .mailSent,
      .compacted, .rewound, .permissionDecided, .permissionForgotten, .thinking, .checklist,
      .helperText, .unknown:
      break
    }
  }

  private mutating func applyQuestion(_ event: NodEvent) {
    switch event {
    case .questionAsked(let ask):
      openQuestions.append(
        .init(askID: ask.askID, line: "asks: \(ask.questions.first?.text ?? "a question")"))
    case .conflictAsked(let ask):
      openQuestions.append(
        .init(
          askID: ask.askID,
          line: "asks to change \(ask.file.split(separator: "/").last ?? "a file") too"))
    case .questionResolved(let resolved):
      openQuestions.removeAll { $0.askID == resolved.askID }
    case .conflictResolved(let resolved):
      openQuestions.removeAll { $0.askID == resolved.askID }
    case .planProposed(let plan):
      openPlan = "has a plan ready: \(plan.title)"
    case .planResolved:
      openPlan = nil
    default:
      break
    }
  }

  private mutating func setActivity(_ line: String?, callID: String? = nil) {
    activity = line
    activityCallID = callID
  }

  /// Needs you while an ask is open or a failure stopped the run.
  public var presence: Presence? {
    if !openAsks.isEmpty || !openQuestions.isEmpty { return .awaitingInput }
    if failure != nil { return .awaitingInput }
    if openPlan != nil, turnPresence == .idle { return .awaitingInput }
    return turnPresence
  }

  /// Whether a process that began then may be a command of the chat. The log has whole seconds, and
  /// a command can begin just before its record.
  public func mayBeCommand(begunAt begun: Date) -> Bool {
    if let toolsSince, begun >= toolsSince - 1 { return true }
    return toolTimes.contains { ($0.lowerBound - 1...$0.upperBound + 1).contains(begun) }
  }

  /// Between turns with nothing asked. An old failure may still be shown.
  public var isAtRest: Bool {
    turnPresence == .idle && openAsks.isEmpty && openQuestions.isEmpty && openPlan == nil
      && !hasQueued && !isSigningIn
  }

  /// The card's live line: what Nod is doing, or what it is waiting on.
  public var activityLine: String? {
    if let ask = openAsks.last { return "asks to run \(ask.subject)" }
    if let question = openQuestions.last { return question.line }
    if let failure { return failure.message }
    return activity ?? openPlan
  }

  public var usageSample: UsageSample? {
    guard let usage else { return nil }
    return UsageSample(
      inputTokens: usage.inputTokens, outputTokens: usage.outputTokens, costUSD: usage.costUSD,
      reportedAt: usageAt)
  }

  public var goalVerdict: GoalVerdict? {
    guard let goalCheck, let progress = goalProgress else { return nil }
    return GoalVerdict(
      met: goalCheck.met, detail: "\(progress.met) of \(progress.total) clauses met",
      recordedAt: goalCheckAt)
  }

  public var goalProgress: NodGoalProgress? {
    guard let goalCheck else { return nil }
    return NodGoalProgress(
      met: goalCheck.clauses.filter(\.met).count, total: goalCheck.clauses.count)
  }

  public var cardState: NodCardState {
    var card = NodCardState(
      goalProgress: goalProgress, pendingAsk: openAsks.last,
      running: session.map { NodPick(engine: $0.engine, model: $0.model) })
    card.pickedModel = pickedModel
    card.answeringModel = answeringModel
    return card
  }
}
