import Foundation

/// The wire contract between NodRuntime (the `graphcode-nod` process) and graphcode —
/// NodRuntime/PROTOCOL.md is the prose version and must change with this file.
///
/// Every event and command is one JSON object on one line, discriminated by `type`, with
/// the payload's fields flattened beside it. Flattened rather than nested so the
/// TypeScript side can declare the same shapes as a plain discriminated union.
public enum NodProtocol {
  /// Bumped only for a change an older reader would misread. Additive fields and new
  /// event types do not bump it: readers decode unknown types as `.unknown` instead.
  public static let version = 1

  /// The variable graphcode sets to the runtime's state directory. The runtime falls back
  /// to `~/.graphcode/nod/<node-uuid>` without it, which is wrong for any workspace whose
  /// support directory was moved (`GRAPHCODE_SUPPORT_DIR`).
  public static let stateDirectoryVariable = "NOD_STATE"
  /// Which node this is and which project it belongs to, for the graphcode MCP server,
  /// which asks `graphcoded` about siblings and edges. The project is unset for a node
  /// outside any project.
  public static let nodeIDVariable = "NOD_NODE_ID"
  public static let projectPathVariable = "NOD_PROJECT_PATH"
  /// The `NodContext` a new chat starts with. A flag would keep an older runtime from starting.
  public static let contextVariable = "NOD_CONTEXT"
  public static let eventsFileName = "events.jsonl"
  public static let controlSocketName = "control.sock"
  /// Holds the runtime's process number, and is taken away when it ends in order.
  public static let runningFileName = "running"
  public static let conversationFileName = "conversation.json"
  /// The goal a goal loop is launched with, written by graphcode beside the event log and
  /// passed as `--goal-file`.
  public static let goalFileName = "goal.md"
}

// MARK: - Shared vocabulary

public enum NodEngine: String, Codable, CaseIterable, Sendable {
  case claudeAgentSDK = "claude"
  case copilotSDK = "copilot"
  case codex
  case openCode = "opencode"
  case antigravity

  public var displayName: String {
    switch self {
    case .claudeAgentSDK: return "Claude Agent SDK"
    case .copilotSDK: return "GitHub Copilot SDK"
    case .codex: return "Codex"
    case .openCode: return "OpenCode"
    case .antigravity: return "Antigravity"
    }
  }

  /// Runs a program the person installed and signed in to, rather than one Nod ships.
  public var isInstalledProgram: Bool { [.codex, .openCode, .antigravity].contains(self) }

  /// What its models start with where they have two sizes, unless `NodModel.longCostsMore`.
  /// `usualContext` in NodRuntime says the same.
  public var usualContext: NodContext? {
    switch self {
    case .claudeAgentSDK: return .long
    case .copilotSDK: return .short
    case .codex, .openCode, .antigravity: return nil
    }
  }

  /// Answers only what is asked in a chat, so titles, commit messages and goal checks go
  /// to another provider.
  public var answersOnlyInChats: Bool { self == .antigravity }

  /// May run timed loops and loops in a group. Codex and OpenCode stay out of them until
  /// the person says otherwise; Antigravity waits there as "Needs you" when it has to ask.
  public var runsWithNobodyThere: Bool { !isInstalledProgram || self == .antigravity }
}

/// Return queues (waits for the turn to end); ⌘Return steers (lands at the next tool
/// boundary without interrupting).
public enum NodDelivery: String, Codable, Sendable {
  case queue
  case steer
}

public enum NodTurnOrigin: String, Codable, Sendable {
  case user
  case queue
  case steer
  case handoff
  case mail
  case timer
  case goalCheck
}

public struct NodAttachment: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case file
    case image
    /// Another loop's transcript, summarised to its beats and final state.
    case loopTranscript
  }

  public var kind: Kind
  /// A path for `.file`/`.image`, a node id for `.loopTranscript`.
  public var reference: String
  public var label: String?

  public init(kind: Kind, reference: String, label: String? = nil) {
    self.kind = kind
    self.reference = reference
    self.label = label
  }
}

public struct NodGoalClause: Codable, Equatable, Sendable {
  public var text: String
  public var met: Bool
  public var evidence: String?

  public init(text: String, met: Bool, evidence: String? = nil) {
    self.text = text
    self.met = met
    self.evidence = evidence
  }
}

public struct NodPlanStep: Codable, Equatable, Sendable {
  public enum Size: String, Codable, Sendable {
    case small, medium, large
  }

  public var id: String
  public var text: String
  public var files: [String]
  public var size: Size?
  /// Set once a human has rewritten the step, so Nod treats it as theirs.
  public var editedByHuman: Bool
  /// The step that verifies the others. Run as Composite makes it the composite's check
  /// rather than a child loop.
  public var doneCheck: Bool

  public init(
    id: String, text: String, files: [String] = [], size: Size? = nil,
    editedByHuman: Bool = false, doneCheck: Bool = false
  ) {
    self.id = id
    self.text = text
    self.files = files
    self.size = size
    self.editedByHuman = editedByHuman
    self.doneCheck = doneCheck
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    text = try container.decode(String.self, forKey: .text)
    files = try container.decodeIfPresent([String].self, forKey: .files) ?? []
    size = try? container.decodeIfPresent(Size.self, forKey: .size)
    editedByHuman = try container.decodeIfPresent(Bool.self, forKey: .editedByHuman) ?? false
    doneCheck = try container.decodeIfPresent(Bool.self, forKey: .doneCheck) ?? false
  }
}

/// What a loop inherits from the loop it came from — a composite child from the planning
/// conversation, a fork from the message it branched at. Written as JSON by the app before
/// the loop is created (`LoopLineage.briefPath`); the launcher passes `--inherit <path>` on
/// a fresh start, never on a resume, and the runtime sends it as turn 1 with origin
/// `handoff`.
public struct NodBrief: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case compositeChild
    case fork
    /// Context for a side chat, never sent as a message.
    case sideChat
  }

  /// Where a fork branches: the parent's engine conversation, cut after `messageID`.
  public struct ForkPoint: Codable, Equatable, Sendable {
    public var conversationID: String?
    public var messageID: String
    /// The `mark` of the first turn the copy leaves out. `nil` copies the whole conversation.
    public var mark: String?
    /// For runtimes up to 0.1.94-beta4, which know three levels; the others read `level`.
    public var effort: NodEffort?
    public var level: NodEffort?
    /// What was said, when the fork runs on another engine than its parent.
    public var history: String?

    public init(
      conversationID: String? = nil, messageID: String, mark: String? = nil,
      level: NodEffort? = nil, history: String? = nil
    ) {
      self.conversationID = conversationID
      self.messageID = messageID
      self.mark = mark
      self.effort = level?.older
      self.level = level
      self.history = history
    }
  }

  /// What somebody picked in the chat this came from. It means nothing on another provider.
  public struct Context: Codable, Equatable, Sendable {
    public var engine: NodEngine
    public var size: NodContext

    public init?(engine: NodEngine, size: NodContext?) {
      guard let size else { return nil }
      self.engine = engine
      self.size = size
    }
  }

  public var v: Int
  public var kind: Kind
  public var fromNodeID: UUID
  public var text: String
  public var attachments: [NodAttachment]
  public var fork: ForkPoint?
  public var context: Context?

  public init(
    kind: Kind, fromNodeID: UUID, text: String, attachments: [NodAttachment] = [],
    fork: ForkPoint? = nil, context: Context? = nil
  ) {
    self.v = NodProtocol.version
    self.kind = kind
    self.fromNodeID = fromNodeID
    self.text = text
    self.attachments = attachments
    self.fork = fork
    self.context = context
  }
}

/// From the least to the most. Which one runs while nobody picked is said by the runtime alone
/// (`NodRuntime/src/level.ts`).
public enum NodEffort: String, Codable, CaseIterable, Comparable, Sendable {
  case low, medium, high, xhigh, max

  public static func < (left: NodEffort, right: NodEffort) -> Bool {
    left.rank < right.rank
  }

  private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

  /// This level, or the nearest lower one there is.
  public func nearest(in offered: [NodEffort]) -> NodEffort? {
    offered.filter { $0 <= self }.max()
  }

  /// What 0.1.94-beta2 to beta4 can read of it. They drop a whole record over a new level.
  var older: NodEffort { min(self, .high) }
}

/// How much of the chat the model holds at once, where a provider lets somebody choose.
public enum NodContext: String, Codable, CaseIterable, Sendable {
  case short, long
}

/// `plan` reads and proposes; nothing is changed until a plan is approved.
public enum NodMode: String, Codable, Sendable {
  case work
  case plan
}

/// What a chat does with a file another one is changing.
public enum NodConflictDecision: String, Codable, Sendable {
  case wait
  case change
  case cancel
}

public enum NodHelperStatus: String, Codable, Sendable {
  case running, done, failed, stopped
}

public struct NodChecklistItem: Codable, Equatable, Sendable {
  public enum Status: String, Codable, Sendable {
    case open, current, done
  }

  public var id: String
  public var text: String
  public var status: Status

  public init(id: String, text: String, status: Status) {
    self.id = id
    self.text = text
    self.status = status
  }
}

public struct NodQuestion: Codable, Equatable, Sendable {
  public struct Option: Codable, Equatable, Sendable {
    public var label: String
    public var detail: String?

    public init(label: String, detail: String? = nil) {
      self.label = label
      self.detail = detail
    }
  }

  public var id: String
  public var text: String
  public var multiple: Bool
  public var options: [Option]

  public init(id: String, text: String, multiple: Bool = false, options: [Option]) {
    self.id = id
    self.text = text
    self.multiple = multiple
    self.options = options
  }
}

public struct NodQuestionAnswer: Codable, Equatable, Sendable {
  public var questionID: String
  /// Labels of the chosen options, or the person's own words.
  public var choices: [String]

  public init(questionID: String, choices: [String]) {
    self.questionID = questionID
    self.choices = choices
  }
}

public struct NodLines: Codable, Equatable, Sendable {
  public var first: Int
  public var last: Int

  public init(first: Int, last: Int) {
    self.first = first
    self.last = last
  }
}

/// One message that waits for the running turn to end.
public struct NodQueued: Codable, Equatable, Sendable, Identifiable {
  /// The id of its `userMessage`.
  public var id: String
  public var text: String
  public var attachments: [NodAttachment]
  /// The person is changing it: it keeps its place and does not start.
  public var held: Bool

  public init(id: String, text: String, attachments: [NodAttachment] = [], held: Bool = false) {
    self.id = id
    self.text = text
    self.attachments = attachments
    self.held = held
  }
}

public enum NodPermissionKind: String, Codable, Sendable {
  case shell
  case network
  case editOutsideWorktree
  case messageLoop
  case mcpTool
}

public enum NodPermissionDecision: String, Codable, Sendable {
  case allowOnce
  case alwaysAllow
  case deny
}

public enum NodHunkDecision: String, Codable, Sendable {
  case accept
  case reject
  /// Sent back with a note rather than accepted or rejected outright.
  case comment
}

public enum NodToolStatus: String, Codable, Sendable {
  case running
  case ok
  case error
}

public enum NodFailureKind: String, Codable, Sendable {
  case signInExpired
  case contextFull
  case spendCap
  /// An unattended loop hit a permission it could not ask about.
  case permissionUnavailable
  case engineError
  /// The engine is missing, too old, or switched off: nothing was sent to it.
  case engineUnavailable
}

// MARK: - Events (runtime → graphcode)

public enum NodEvent: Equatable, Sendable {
  public struct SessionStarted: Codable, Equatable, Sendable {
    public var engine: NodEngine
    public var model: String
    /// The engine's own conversation id — what `--resume` takes.
    public var conversationID: String
    public var resumed: Bool
    /// Another conversation in the process that was running already.
    public var sameRun: Bool?
    /// What `graphcode-nod --program` prints. Missing from releases up to 0.1.94-beta5.
    public var program: String?
    /// It puts the installed Nod in its own place, between two turns. Missing up to 0.1.94-beta9.
    public var renews: Bool?
    /// The person's own files that go along with this chat.
    public var instructions: [Instructions]?
  }

  public struct Instructions: Codable, Equatable, Sendable {
    public var path: String
    public var problem: String?
    public var isUnused: Bool?

    public init(path: String, problem: String? = nil, isUnused: Bool? = nil) {
      self.path = path
      self.problem = problem
      self.isUnused = isUnused
    }
  }

  public struct TurnStarted: Codable, Equatable, Sendable {
    public var turn: Int
    public var origin: NodTurnOrigin
    /// The message it answers. Not said by a runtime up to 0.1.94-beta5.
    public var messageID: String?
  }

  public struct UserMessage: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var delivery: NodDelivery
    public var attachments: [NodAttachment]
    /// The loop it came from, for mail and handoffs.
    public var fromNodeID: UUID?

    public init(
      id: String, text: String, delivery: NodDelivery, attachments: [NodAttachment] = [],
      fromNodeID: UUID? = nil
    ) {
      self.id = id
      self.text = text
      self.delivery = delivery
      self.attachments = attachments
      self.fromNodeID = fromNodeID
    }
  }

  /// Streamed: `delta` texts with one `messageID` concatenate; `final` closes it.
  public struct AssistantText: Codable, Equatable, Sendable {
    public var turn: Int
    public var messageID: String
    public var delta: String
    public var final: Bool
  }

  public struct ToolCall: Codable, Equatable, Sendable {
    public var turn: Int
    public var callID: String
    public var tool: String
    /// The one-line card title, e.g. `Search "UsageGate"`.
    public var title: String
    /// What the agent says a command is for. Its claim, so nothing is decided by it.
    public var purpose: String?
    /// The whole command, where the title is not all of it.
    public var command: String?
  }

  public struct ToolResult: Codable, Equatable, Sendable {
    public var callID: String
    public var status: NodToolStatus
    /// e.g. `6 hits in 4 files`, `exit 0`.
    public var summary: String
    public var output: String?
    public var durationMs: Int?
  }

  /// An edit Nod wants to make. Staged, not written: it lands in the loop's worktree only
  /// when accepted — or arrives already accepted in Auto mode.
  public struct HunkStaged: Codable, Equatable, Sendable {
    public var turn: Int
    public var hunkID: String
    public var file: String
    public var header: String
    /// Unified diff of this hunk alone.
    public var diff: String
    public var added: Int
    public var removed: Int
    public var autoAccepted: Bool
  }

  public struct HunkResolved: Codable, Equatable, Sendable {
    public var hunkID: String
    public var decision: NodHunkDecision
    public var note: String?
  }

  public struct PermissionAsked: Codable, Equatable, Sendable {
    public var askID: String
    public var kind: NodPermissionKind
    /// What would run, e.g. `swift package resolve`.
    public var subject: String
    public var reason: String
    /// Allowlisted or read-only asks may be answered from the canvas card; anything else
    /// opens the chat so the human sees what led to it.
    public var answerableFromCard: Bool
    /// "chat" or "never": what "always" can mean when the engine's provider keeps it. `nil`
    /// where Nod does. A word, so that one this app does not know is no reason to lose the ask.
    public var always: String?
  }

  /// "Always" was taken back for this.
  public struct PermissionForgotten: Codable, Equatable, Sendable {
    public var kind: NodPermissionKind
    public var subject: String
  }

  public struct PermissionResolved: Codable, Equatable, Sendable {
    public var askID: String
    public var decision: NodPermissionDecision
    /// The person sent a message instead of picking on the card.
    public var inChat: Bool?
  }

  /// Auto mode answered instead of a human: nothing waits on it, it only says what Nod did.
  public struct PermissionDecided: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable {
      case allow
      case deny
    }

    public var kind: NodPermissionKind
    public var subject: String
    public var decision: Decision
    public var reason: String
    /// "provider" when the engine's own Auto decided. `nil` where Nod did.
    public var by: String?
  }

  public struct GoalCheck: Codable, Equatable, Sendable {
    public var turn: Int
    public var evaluatorModel: String
    public var clauses: [NodGoalClause]
    public var met: Bool
  }

  public struct TurnEnded: Codable, Equatable, Sendable {
    public var turn: Int
    public var filesChanged: Int
    public var added: Int
    public var removed: Int
    /// One line for the turn ledger and the summary rail.
    public var summary: String?
    /// The person stopped it. Absent from runtimes that do not say.
    public var stopped: Bool?
    /// The runtime ended in the middle of it. `stopped` is set as well, for older readers.
    public var cut: Bool?
    /// Commands in the background that still run after a Stop.
    public var goesOn: [String]?
    /// Where the conversation stood before this turn, in the engine's own words. With one, the
    /// chat can go back to there.
    public var mark: String?
    public var endMark: String?
  }

  public struct Usage: Codable, Equatable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var costUSD: Double?
    /// Copilot bills premium requests instead of dollars.
    public var premiumRequests: Int?
    /// 0…1 of the model's context window in use.
    public var contextUsed: Double
    /// The smallest size, in tokens, that holds the chat without summing it up first.
    public var contextNeeds: Int?
    /// What is left of the person's plan, from an engine that tells.
    public var planLeft: [PlanLeft]?
  }

  public struct PlanLeft: Codable, Equatable, Sendable {
    /// A string, not an enum: a window a newer runtime adds must not cost the usage record.
    public var window: String
    /// 0…1.
    public var left: Double
    public var resetsAt: Date?
  }

  public struct PlanProposed: Codable, Equatable, Sendable {
    public var planID: String
    public var title: String
    public var steps: [NodPlanStep]
    /// Set from the second version on.
    public var version: Int?
    /// What differs from the version before, one line each.
    public var changes: [String]?
  }

  public struct PlanResolved: Codable, Equatable, Sendable {
    public var planID: String
    public var mode: NodCommand.RunPlan.Mode
    public var steps: Int
    public var loops: Int?
    /// The composite that runs it.
    public var nodeID: UUID?
  }

  /// Streamed like `AssistantText`; `durationMs` comes with `final`.
  public struct Thinking: Codable, Equatable, Sendable {
    public var turn: Int
    public var thinkingID: String
    public var delta: String
    public var final: Bool
    public var durationMs: Int?
  }

  /// The whole list each time; the same `listID` updates it in place.
  public struct Checklist: Codable, Equatable, Sendable {
    public var turn: Int
    public var listID: String
    public var items: [NodChecklistItem]
  }

  public struct Helper: Codable, Equatable, Sendable {
    public var turn: Int
    public var helperID: String
    public var title: String
    public var line: String?
    public var status: NodHelperStatus
    public var durationMs: Int?
  }

  public struct HelperText: Codable, Equatable, Sendable {
    public var helperID: String
    public var text: String
  }

  public struct QuestionAsked: Codable, Equatable, Sendable {
    public var turn: Int
    public var askID: String
    public var questions: [NodQuestion]

    public init(turn: Int, askID: String, questions: [NodQuestion]) {
      self.turn = turn
      self.askID = askID
      self.questions = questions
    }
  }

  /// No answers means it was left to Nod, unless `stopped`.
  public struct QuestionResolved: Codable, Equatable, Sendable {
    public var askID: String
    public var answers: [NodQuestionAnswer]
    public var stopped: Bool?
    public var turn: Int?
    /// Questions nobody was there to be asked, so the agent decided. No `questionAsked` came before.
    public var unasked: [NodQuestion]?
    /// The person sent a message instead of picking on the card.
    public var inChat: Bool?
  }

  /// Another chat is still working on a file this one wants to change.
  public struct ConflictAsked: Codable, Equatable, Sendable {
    public enum Other: String, Codable, Sendable {
      case main, side, loop
    }

    public var turn: Int
    public var askID: String
    public var file: String
    public var other: Other
    public var otherLines: NodLines?
    public var ownLines: NodLines?
  }

  public struct ConflictResolved: Codable, Equatable, Sendable {
    public var askID: String
    public var decision: NodConflictDecision
    /// The person sent a message instead of picking on the card.
    public var inChat: Bool?
  }

  public struct QueueChanged: Codable, Equatable, Sendable {
    public var items: [NodQueued]
    /// Messages from other loops, which go along with the next turn.
    public var forPerson: [NodQueued]?
    /// Why they start no turn themselves. A newer runtime may have more reasons.
    public var waitsBecause: String?
    /// When a used-up plan is back, if that is known.
    public var waitsUntil: String?
  }

  /// How this chat works now, and which of the newer commands its runtime takes.
  public struct Options: Codable, Equatable, Sendable {
    /// What the chat runs on now. Not said by a runtime up to 0.1.94-beta3.
    public var model: String?
    /// What somebody picked, or "default" while the provider picks. Not said by a runtime up to
    /// 0.1.94-beta10, and neither is `answeringModel`.
    public var pickedModel: String?
    /// What answered last, as the provider names it.
    public var answeringModel: String?
    public var mode: NodMode
    /// What the model thinks on now.
    public var level: NodEffort?
    /// Empty when the model has no such setting.
    public var levels: [NodEffort]
    /// What somebody picked or saved, which this model may not offer.
    public var pickedLevel: NodEffort?
    /// In tokens, the smallest first. `nil` when nobody has said, or there is no choice.
    public var contextSizes: [Int]?
    public var pickedContext: NodContext?
    /// The usual size of this model is Short, whatever its provider's is.
    public var longCostsMore: Bool
    public var commands: [String]

    private enum CodingKeys: String, CodingKey {
      case model, pickedModel, answeringModel, mode, effort, efforts, level, levels, pickedLevel,
        commands
      case contextSizes, pickedContext, longCostsMore
    }

    /// A level only a newer runtime knows is left out, and the rest of the line still counts.
    public init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      func named(_ key: CodingKeys) -> NodEffort? {
        (try? container.decodeIfPresent(String.self, forKey: key)).flatMap(NodEffort.init)
      }
      func all(_ key: CodingKeys) -> [NodEffort]? {
        (try? container.decodeIfPresent([String].self, forKey: key))?
          .compactMap(NodEffort.init)
      }
      model = try container.decodeIfPresent(String.self, forKey: .model)
      pickedModel = try container.decodeIfPresent(String.self, forKey: .pickedModel)
      answeringModel = try container.decodeIfPresent(String.self, forKey: .answeringModel)
      mode = try container.decode(NodMode.self, forKey: .mode)
      level = named(.level) ?? named(.effort)
      levels = all(.levels) ?? all(.efforts) ?? []
      // A runtime that says no `level` names one in `effort` only when it was picked.
      pickedLevel = named(.pickedLevel) ?? (container.contains(.level) ? nil : named(.effort))
      contextSizes = try? container.decodeIfPresent([Int].self, forKey: .contextSizes)
      pickedContext = (try? container.decodeIfPresent(String.self, forKey: .pickedContext))
        .flatMap(NodContext.init)
      longCostsMore = (try? container.decodeIfPresent(Bool.self, forKey: .longCostsMore)) ?? false
      commands = try container.decode([String].self, forKey: .commands)
    }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(model, forKey: .model)
      try container.encodeIfPresent(pickedModel, forKey: .pickedModel)
      try container.encodeIfPresent(answeringModel, forKey: .answeringModel)
      try container.encode(mode, forKey: .mode)
      try container.encodeIfPresent(level?.older, forKey: .effort)
      try container.encode(levels.filter { $0 <= .high }, forKey: .efforts)
      try container.encodeIfPresent(level, forKey: .level)
      try container.encode(levels, forKey: .levels)
      try container.encodeIfPresent(pickedLevel, forKey: .pickedLevel)
      try container.encodeIfPresent(contextSizes, forKey: .contextSizes)
      try container.encodeIfPresent(pickedContext, forKey: .pickedContext)
      if longCostsMore { try container.encode(true, forKey: .longCostsMore) }
      try container.encode(commands, forKey: .commands)
    }
  }

  /// A message Nod drafted to another loop; sent only when a human approves it, for those who
  /// chose "Draft for me".
  public struct MailDraft: Codable, Equatable, Sendable {
    public var draftID: String
    public var toNodeID: UUID
    public var inReplyTo: String?
    public var text: String
  }

  /// A message to another loop that went out.
  public struct MailSent: Codable, Equatable, Sendable {
    /// The draft's `draftID`, if it was one.
    public var messageID: String
    public var toNodeID: UUID
    /// The loop's title when it was sent.
    public var to: String?
    public var inReplyTo: String?
    public var text: String
    /// No answer came, so it may not have arrived.
    public var isUnconfirmed: Bool?
  }

  public struct Compacted: Codable, Equatable, Sendable {
    public var fromTurn: Int
    public var throughTurn: Int
    /// Somebody typed `/compact`. Otherwise nobody is told.
    public var isAsked: Bool?
  }

  /// The conversation went back to before `fromTurn`. What takes its place is a new turn.
  public struct Rewound: Codable, Equatable, Sendable {
    public var fromTurn: Int
    public var throughTurn: Int
  }

  /// The live line on the canvas card, e.g. `Running swift test · turn 4`.
  public struct Activity: Codable, Equatable, Sendable {
    public var line: String
  }

  /// The tool servers that are on their way or need a sign-in: the whole list on every change.
  public struct ToolServers: Codable, Equatable, Sendable {
    public var servers: [NodToolServer]

    public init(servers: [NodToolServer]) {
      self.servers = servers
    }

    private enum CodingKeys: String, CodingKey { case servers }

    private struct Known: Decodable {
      var server: NodToolServer?
      init(from decoder: Decoder) throws { server = try? NodToolServer(from: decoder) }
    }

    /// A state only a newer runtime knows is left out, and the other servers still count.
    public init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      servers = try container.decode([Known].self, forKey: .servers).compactMap(\.server)
    }
  }

  public struct Failure: Codable, Equatable, Sendable {
    public var kind: NodFailureKind
    public var message: String
    /// Nothing is left of the person's plan, until `until` when the provider says.
    public var usedUp: Bool?
    public var until: Date?
  }

  case sessionStarted(SessionStarted)
  case turnStarted(TurnStarted)
  case userMessage(UserMessage)
  case assistantText(AssistantText)
  case toolCall(ToolCall)
  case toolResult(ToolResult)
  case hunkStaged(HunkStaged)
  case hunkResolved(HunkResolved)
  case permissionAsked(PermissionAsked)
  case permissionResolved(PermissionResolved)
  case permissionForgotten(PermissionForgotten)
  case permissionDecided(PermissionDecided)
  case goalCheck(GoalCheck)
  case turnEnded(TurnEnded)
  case usage(Usage)
  case planProposed(PlanProposed)
  case planResolved(PlanResolved)
  case thinking(Thinking)
  case checklist(Checklist)
  case helper(Helper)
  case helperText(HelperText)
  case questionAsked(QuestionAsked)
  case questionResolved(QuestionResolved)
  case conflictAsked(ConflictAsked)
  case conflictResolved(ConflictResolved)
  case queueChanged(QueueChanged)
  case options(Options)
  case mailDraft(MailDraft)
  case mailSent(MailSent)
  case compacted(Compacted)
  case rewound(Rewound)
  case activity(Activity)
  case toolServers(ToolServers)
  case failure(Failure)
  /// A type this build does not know. Kept rather than thrown, so a newer runtime never
  /// breaks an older app's reader.
  case unknown(String)
}

public struct NodToolServer: Codable, Equatable, Sendable, Identifiable {
  public enum State: String, Codable, Sendable {
    case needsSignIn, pageComing, pageReady, pageOpen, didNotFinish, signedIn
    /// It was given up in this session, is tried again, and is there after that.
    case didNotStart, starting, started
  }

  public var id: String
  /// Missing when it is no plain word: a project chooses it.
  public var name: String?
  public var host: String?
  /// `settings`, `project`, `plugin` or `unknown`.
  public var from: String?
  public var state: State
  public var pageHost: String?
  /// Nobody can sign in from this chat.
  public var isLineOnly: Bool?
  /// The person put it away in this chat, and can take that back.
  public var isPutAway: Bool?
  /// With `didNotStart`: it was not tried this time.
  public var didHangLastTime: Bool?

  public init(
    id: String, name: String? = nil, host: String? = nil, from: String? = nil, state: State,
    pageHost: String? = nil, isLineOnly: Bool? = nil, isPutAway: Bool? = nil,
    didHangLastTime: Bool? = nil
  ) {
    self.id = id
    self.name = name
    self.host = host
    self.from = from
    self.state = state
    self.pageHost = pageHost
    self.isLineOnly = isLineOnly
    self.isPutAway = isPutAway
    self.didHangLastTime = didHangLastTime
  }
}

/// One line of `events.jsonl`.
public struct NodEventRecord: Equatable, Sendable {
  public var seq: Int
  public var at: Date
  public var event: NodEvent

  public init(seq: Int, at: Date, event: NodEvent) {
    self.seq = seq
    self.at = at
    self.event = event
  }
}

// MARK: - Commands (graphcode → runtime)

public enum NodCommand: Equatable, Sendable {
  public struct Send: Codable, Equatable, Sendable {
    public var text: String
    public var delivery: NodDelivery
    public var attachments: [NodAttachment]
    /// `.timer` for a heartbeat, so the runtime keeps at most one of them waiting. Runtimes
    /// that know no origin ignore it.
    public var origin: NodTurnOrigin?
    /// The asks that were on screen. A message answers no other. A runtime that is not told, and
    /// one that does not know it, takes every open one as seen.
    public var openCards: [String]?

    public init(
      text: String, delivery: NodDelivery = .queue, attachments: [NodAttachment] = [],
      origin: NodTurnOrigin? = nil, openCards: [String]? = nil
    ) {
      self.text = text
      self.delivery = delivery
      self.attachments = attachments
      self.origin = origin
      self.openCards = openCards
    }
  }

  public struct ResolveHunk: Codable, Equatable, Sendable {
    public var hunkID: String
    public var decision: NodHunkDecision
    public var note: String?

    public init(hunkID: String, decision: NodHunkDecision, note: String? = nil) {
      self.hunkID = hunkID
      self.decision = decision
      self.note = note
    }
  }

  public struct ResolvePermission: Codable, Equatable, Sendable {
    public var askID: String
    public var decision: NodPermissionDecision

    public init(askID: String, decision: NodPermissionDecision) {
      self.askID = askID
      self.decision = decision
    }
  }

  public struct ForgetPermission: Codable, Equatable, Sendable {
    public var kind: NodPermissionKind
    public var subject: String

    public init(kind: NodPermissionKind, subject: String) {
      self.kind = kind
      self.subject = subject
    }
  }

  public struct RunPlan: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
      case here
      case composite
    }

    public var planID: String
    public var steps: [NodPlanStep]
    public var mode: Mode
    /// For `composite`: how many loops it became, and the node that holds them.
    public var loops: Int?
    public var nodeID: UUID?

    public init(
      planID: String, steps: [NodPlanStep], mode: Mode, loops: Int? = nil, nodeID: UUID? = nil
    ) {
      self.planID = planID
      self.steps = steps
      self.mode = mode
      self.loops = loops
      self.nodeID = nodeID
    }
  }

  public struct Fork: Codable, Equatable, Sendable {
    public var messageID: String

    public init(messageID: String) {
      self.messageID = messageID
    }
  }

  public struct SendDraft: Codable, Equatable, Sendable {
    public var draftID: String
    /// The text as sent, which may differ from the draft if the human edited it.
    public var text: String

    public init(draftID: String, text: String) {
      self.draftID = draftID
      self.text = text
    }
  }

  public struct SetModel: Codable, Equatable, Sendable {
    public var model: String

    public init(model: String) {
      self.model = model
    }
  }

  public struct AnswerQuestion: Codable, Equatable, Sendable {
    public var askID: String
    public var answers: [NodQuestionAnswer]

    public init(askID: String, answers: [NodQuestionAnswer]) {
      self.askID = askID
      self.answers = answers
    }
  }

  public struct ResolveConflict: Codable, Equatable, Sendable {
    public var askID: String
    public var decision: NodConflictDecision

    public init(askID: String, decision: NodConflictDecision) {
      self.askID = askID
      self.decision = decision
    }
  }

  public struct SetMode: Codable, Equatable, Sendable {
    public var mode: NodMode

    public init(mode: NodMode) {
      self.mode = mode
    }
  }

  public struct SetEffort: Codable, Equatable, Sendable {
    public var effort: NodEffort

    public init(effort: NodEffort) {
      self.effort = effort
    }
  }

  public struct SetContext: Codable, Equatable, Sendable {
    public var context: NodContext

    public init(context: NodContext) {
      self.context = context
    }
  }

  public struct EditQueued: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var attachments: [NodAttachment]

    public init(id: String, text: String, attachments: [NodAttachment]) {
      self.id = id
      self.text = text
      self.attachments = attachments
    }
  }

  public struct Queued: Codable, Equatable, Sendable {
    public var id: String
    /// As in `Send`, for `sendQueuedNow`.
    public var openCards: [String]?

    public init(id: String, openCards: [String]? = nil) {
      self.id = id
      self.openCards = openCards
    }
  }

  public struct EditMessage: Codable, Equatable, Sendable {
    /// The turn the message began.
    public var turn: Int
    public var text: String
    public var attachments: [NodAttachment]

    public init(turn: Int, text: String, attachments: [NodAttachment] = []) {
      self.turn = turn
      self.text = text
      self.attachments = attachments
    }
  }

  public struct UndoEdits: Codable, Equatable, Sendable {
    public var turn: Int

    public init(turn: Int) {
      self.turn = turn
    }
  }

  public struct StopCommand: Codable, Equatable, Sendable {
    public var callID: String

    public init(callID: String) {
      self.callID = callID
    }
  }

  public struct SignInServer: Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable {
      /// Opens the page of a server from the person's settings. For any other it only finds it.
      case begin
      case open
      case putAway
      /// Tries one again that did not start.
      case start
    }

    public var id: String
    public var step: Step

    public init(id: String, step: Step) {
      self.id = id
      self.step = step
    }
  }

  public enum GoalDoneBy: String, Codable, Equatable, Sendable {
    case person
    case loop
    case predicate
  }

  public struct MarkGoalDone: Codable, Equatable, Sendable {
    public var goal: String?
    public var by: GoalDoneBy?

    public init(goal: String? = nil, by: GoalDoneBy? = nil) {
      self.goal = goal
      self.by = by
    }
  }

  public struct SetGoal: Codable, Equatable, Sendable {
    public var goal: String

    public init(goal: String) {
      self.goal = goal
    }
  }

  case send(Send)
  case stop
  case resolveHunk(ResolveHunk)
  case resolvePermission(ResolvePermission)
  case forgetPermission(ForgetPermission)
  case runPlan(RunPlan)
  case fork(Fork)
  case sendDraft(SendDraft)
  case compact
  case setModel(SetModel)
  case markGoalDone
  case markGoalDoneFor(MarkGoalDone)
  case setGoal(SetGoal)
  case checkGoal
  case stopHelpers
  case answerQuestion(AnswerQuestion)
  case resolveConflict(ResolveConflict)
  case setMode(SetMode)
  case setEffort(SetEffort)
  case setContext(SetContext)
  case editQueued(EditQueued)
  case holdQueued(Queued)
  case removeQueued(Queued)
  case sendQueuedNow(Queued)
  case editMessage(EditMessage)
  case undoEdits(UndoEdits)
  case stopCommand(StopCommand)
  /// The chat goes on in an empty conversation that is told a summary of this one.
  case startFresh
  /// Look for an installed Nod to go on with. Between two turns only.
  case renew
  case signInServer(SignInServer)
}

// MARK: - Coding

struct NodTypeKey: CodingKey {
  var stringValue: String
  var intValue: Int? { nil }
  init(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { nil }

  static let type = NodTypeKey(stringValue: "type")
  static let seq = NodTypeKey(stringValue: "seq")
  static let at = NodTypeKey(stringValue: "at")
  static let v = NodTypeKey(stringValue: "v")
}

extension NodProtocol {
  /// ISO-8601 dates, sorted keys — the encoding both sides agree on.
  public static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  public static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  /// Parses `events.jsonl`, skipping lines that are not records — a torn final line from a
  /// runtime killed mid-write is expected, not an error.
  public static func records(fromJSONLines data: Data) -> [NodEventRecord] {
    let decoder = makeDecoder()
    return data.split(separator: UInt8(ascii: "\n")).compactMap {
      try? decoder.decode(NodEventRecord.self, from: Data($0))
    }
  }
}

/// Where `graphcode-nod` comes from. The bundle and support-directory halves are resolved
/// in `NodRuntimeLocator`; this is the part every layer can see.
public enum NodRuntimeLocation {
  /// Points graphcode at a runtime outside the app bundle — a development build, or the
  /// fake runtime the tests drive. Read from the environment of whichever process
  /// launches the session: the app for a pane, `graphcoded` for an unattended loop.
  public static let overrideVariable = "GRAPHCODE_NOD_PATH"

  /// Whether this process can launch Nod. Domain cannot see the support directory or the
  /// app bundle, so each process installs the real answer at startup
  /// (`NodRuntimeLocator.installAvailability`); until then only the override counts.
  nonisolated(unsafe) public static var isAvailable: @Sendable () -> Bool = {
    developmentOverride != nil
  }

  /// The override, when it names an executable file.
  public static var developmentOverride: String? {
    guard let path = ProcessInfo.processInfo.environment[overrideVariable], !path.isEmpty,
      FileManager.default.isExecutableFile(atPath: path)
    else { return nil }
    return path
  }
}
