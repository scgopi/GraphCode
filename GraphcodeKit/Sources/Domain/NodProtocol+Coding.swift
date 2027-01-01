import Foundation

extension NodEvent: Codable {
  public var type: String {
    switch self {
    case .sessionStarted: return "sessionStarted"
    case .turnStarted: return "turnStarted"
    case .userMessage: return "userMessage"
    case .assistantText: return "assistantText"
    case .toolCall: return "toolCall"
    case .toolResult: return "toolResult"
    case .hunkStaged: return "hunkStaged"
    case .hunkResolved: return "hunkResolved"
    case .permissionAsked: return "permissionAsked"
    case .permissionResolved: return "permissionResolved"
    case .permissionForgotten: return "permissionForgotten"
    case .permissionDecided: return "permissionDecided"
    case .goalCheck: return "goalCheck"
    case .turnEnded: return "turnEnded"
    case .usage: return "usage"
    case .planProposed: return "planProposed"
    case .planResolved: return "planResolved"
    case .thinking: return "thinking"
    case .checklist: return "checklist"
    case .helper: return "helper"
    case .helperText: return "helperText"
    case .questionAsked: return "questionAsked"
    case .questionResolved: return "questionResolved"
    case .conflictAsked: return "conflictAsked"
    case .conflictResolved: return "conflictResolved"
    case .queueChanged: return "queueChanged"
    case .options: return "options"
    case .mailDraft: return "mailDraft"
    case .mailSent: return "mailSent"
    case .compacted: return "compacted"
    case .rewound: return "rewound"
    case .activity: return "activity"
    case .toolServers: return "toolServers"
    case .failure: return "failure"
    case .unknown(let type): return type
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  public init(from decoder: Decoder) throws {
    let type = try decoder.container(keyedBy: NodTypeKey.self).decode(String.self, forKey: .type)
    switch type {
    case "sessionStarted": self = .sessionStarted(try .init(from: decoder))
    case "turnStarted": self = .turnStarted(try .init(from: decoder))
    case "userMessage": self = .userMessage(try .init(from: decoder))
    case "assistantText": self = .assistantText(try .init(from: decoder))
    case "toolCall": self = .toolCall(try .init(from: decoder))
    case "toolResult": self = .toolResult(try .init(from: decoder))
    case "hunkStaged": self = .hunkStaged(try .init(from: decoder))
    case "hunkResolved": self = .hunkResolved(try .init(from: decoder))
    case "permissionAsked": self = .permissionAsked(try .init(from: decoder))
    case "permissionResolved": self = .permissionResolved(try .init(from: decoder))
    case "permissionForgotten": self = .permissionForgotten(try .init(from: decoder))
    case "permissionDecided": self = .permissionDecided(try .init(from: decoder))
    case "goalCheck": self = .goalCheck(try .init(from: decoder))
    case "turnEnded": self = .turnEnded(try .init(from: decoder))
    case "usage": self = .usage(try .init(from: decoder))
    case "planProposed": self = .planProposed(try .init(from: decoder))
    case "planResolved": self = .planResolved(try .init(from: decoder))
    case "thinking": self = .thinking(try .init(from: decoder))
    case "checklist": self = .checklist(try .init(from: decoder))
    case "helper": self = .helper(try .init(from: decoder))
    case "helperText": self = .helperText(try .init(from: decoder))
    case "questionAsked": self = .questionAsked(try .init(from: decoder))
    case "questionResolved": self = .questionResolved(try .init(from: decoder))
    case "conflictAsked": self = .conflictAsked(try .init(from: decoder))
    case "conflictResolved": self = .conflictResolved(try .init(from: decoder))
    case "queueChanged": self = .queueChanged(try .init(from: decoder))
    case "options": self = .options(try .init(from: decoder))
    case "mailDraft": self = .mailDraft(try .init(from: decoder))
    case "mailSent": self = .mailSent(try .init(from: decoder))
    case "compacted": self = .compacted(try .init(from: decoder))
    case "rewound": self = .rewound(try .init(from: decoder))
    case "activity": self = .activity(try .init(from: decoder))
    case "toolServers": self = .toolServers(try .init(from: decoder))
    case "failure": self = .failure(try .init(from: decoder))
    default: self = .unknown(type)
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: NodTypeKey.self)
    try container.encode(type, forKey: .type)
    switch self {
    case .sessionStarted(let payload): try payload.encode(to: encoder)
    case .turnStarted(let payload): try payload.encode(to: encoder)
    case .userMessage(let payload): try payload.encode(to: encoder)
    case .assistantText(let payload): try payload.encode(to: encoder)
    case .toolCall(let payload): try payload.encode(to: encoder)
    case .toolResult(let payload): try payload.encode(to: encoder)
    case .hunkStaged(let payload): try payload.encode(to: encoder)
    case .hunkResolved(let payload): try payload.encode(to: encoder)
    case .permissionAsked(let payload): try payload.encode(to: encoder)
    case .permissionResolved(let payload): try payload.encode(to: encoder)
    case .permissionForgotten(let payload): try payload.encode(to: encoder)
    case .permissionDecided(let payload): try payload.encode(to: encoder)
    case .goalCheck(let payload): try payload.encode(to: encoder)
    case .turnEnded(let payload): try payload.encode(to: encoder)
    case .usage(let payload): try payload.encode(to: encoder)
    case .planProposed(let payload): try payload.encode(to: encoder)
    case .planResolved(let payload): try payload.encode(to: encoder)
    case .thinking(let payload): try payload.encode(to: encoder)
    case .checklist(let payload): try payload.encode(to: encoder)
    case .helper(let payload): try payload.encode(to: encoder)
    case .helperText(let payload): try payload.encode(to: encoder)
    case .questionAsked(let payload): try payload.encode(to: encoder)
    case .questionResolved(let payload): try payload.encode(to: encoder)
    case .conflictAsked(let payload): try payload.encode(to: encoder)
    case .conflictResolved(let payload): try payload.encode(to: encoder)
    case .queueChanged(let payload): try payload.encode(to: encoder)
    case .options(let payload): try payload.encode(to: encoder)
    case .mailDraft(let payload): try payload.encode(to: encoder)
    case .mailSent(let payload): try payload.encode(to: encoder)
    case .compacted(let payload): try payload.encode(to: encoder)
    case .rewound(let payload): try payload.encode(to: encoder)
    case .activity(let payload): try payload.encode(to: encoder)
    case .toolServers(let payload): try payload.encode(to: encoder)
    case .failure(let payload): try payload.encode(to: encoder)
    case .unknown: break
    }
  }
}

extension NodEventRecord: Codable {
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: NodTypeKey.self)
    seq = try container.decode(Int.self, forKey: .seq)
    at = try container.decode(Date.self, forKey: .at)
    event = try NodEvent(from: decoder)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: NodTypeKey.self)
    try container.encode(NodProtocol.version, forKey: .v)
    try container.encode(seq, forKey: .seq)
    try container.encode(at, forKey: .at)
    try event.encode(to: encoder)
  }
}

extension NodCommand: Codable {
  public var type: String {
    switch self {
    case .send: return "send"
    case .stop: return "stop"
    case .resolveHunk: return "resolveHunk"
    case .resolvePermission: return "resolvePermission"
    case .forgetPermission: return "forgetPermission"
    case .runPlan: return "runPlan"
    case .fork: return "fork"
    case .sendDraft: return "sendDraft"
    case .compact: return "compact"
    case .setModel: return "setModel"
    case .markGoalDone, .markGoalDoneFor: return "markGoalDone"
    case .setGoal: return "setGoal"
    case .checkGoal: return "checkGoal"
    case .stopHelpers: return "stopHelpers"
    case .answerQuestion: return "answerQuestion"
    case .resolveConflict: return "resolveConflict"
    case .setMode: return "setMode"
    case .setEffort: return "setEffort"
    case .setContext: return "setContext"
    case .editQueued: return "editQueued"
    case .holdQueued: return "holdQueued"
    case .removeQueued: return "removeQueued"
    case .sendQueuedNow: return "sendQueuedNow"
    case .editMessage: return "editMessage"
    case .undoEdits: return "undoEdits"
    case .stopCommand: return "stopCommand"
    case .startFresh: return "startFresh"
    case .renew: return "renew"
    case .signInServer: return "signInServer"
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  public init(from decoder: Decoder) throws {
    let type = try decoder.container(keyedBy: NodTypeKey.self).decode(String.self, forKey: .type)
    switch type {
    case "send": self = .send(try .init(from: decoder))
    case "stop": self = .stop
    case "resolveHunk": self = .resolveHunk(try .init(from: decoder))
    case "resolvePermission": self = .resolvePermission(try .init(from: decoder))
    case "forgetPermission": self = .forgetPermission(try .init(from: decoder))
    case "runPlan": self = .runPlan(try .init(from: decoder))
    case "fork": self = .fork(try .init(from: decoder))
    case "sendDraft": self = .sendDraft(try .init(from: decoder))
    case "compact": self = .compact
    case "setModel": self = .setModel(try .init(from: decoder))
    case "markGoalDone":
      if let payload = try? MarkGoalDone(from: decoder),
        payload.goal != nil || payload.by != nil
      {
        self = .markGoalDoneFor(payload)
      } else {
        self = .markGoalDone
      }
    case "setGoal": self = .setGoal(try .init(from: decoder))
    case "checkGoal": self = .checkGoal
    case "stopHelpers": self = .stopHelpers
    case "answerQuestion": self = .answerQuestion(try .init(from: decoder))
    case "resolveConflict": self = .resolveConflict(try .init(from: decoder))
    case "setMode": self = .setMode(try .init(from: decoder))
    case "setEffort": self = .setEffort(try .init(from: decoder))
    case "setContext": self = .setContext(try .init(from: decoder))
    case "editQueued": self = .editQueued(try .init(from: decoder))
    case "holdQueued": self = .holdQueued(try .init(from: decoder))
    case "removeQueued": self = .removeQueued(try .init(from: decoder))
    case "sendQueuedNow": self = .sendQueuedNow(try .init(from: decoder))
    case "editMessage": self = .editMessage(try .init(from: decoder))
    case "undoEdits": self = .undoEdits(try .init(from: decoder))
    case "stopCommand": self = .stopCommand(try .init(from: decoder))
    case "startFresh": self = .startFresh
    case "renew": self = .renew
    case "signInServer": self = .signInServer(try .init(from: decoder))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: NodTypeKey.type, in: try decoder.container(keyedBy: NodTypeKey.self),
        debugDescription: "unknown Nod command \(type)")
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: NodTypeKey.self)
    try container.encode(type, forKey: .type)
    switch self {
    case .send(let payload): try payload.encode(to: encoder)
    case .resolveHunk(let payload): try payload.encode(to: encoder)
    case .resolvePermission(let payload): try payload.encode(to: encoder)
    case .forgetPermission(let payload): try payload.encode(to: encoder)
    case .runPlan(let payload): try payload.encode(to: encoder)
    case .fork(let payload): try payload.encode(to: encoder)
    case .sendDraft(let payload): try payload.encode(to: encoder)
    case .setModel(let payload): try payload.encode(to: encoder)
    case .answerQuestion(let payload): try payload.encode(to: encoder)
    case .resolveConflict(let payload): try payload.encode(to: encoder)
    case .setMode(let payload): try payload.encode(to: encoder)
    case .setEffort(let payload): try payload.encode(to: encoder)
    case .setContext(let payload): try payload.encode(to: encoder)
    case .editQueued(let payload): try payload.encode(to: encoder)
    case .holdQueued(let payload): try payload.encode(to: encoder)
    case .removeQueued(let payload): try payload.encode(to: encoder)
    case .sendQueuedNow(let payload): try payload.encode(to: encoder)
    case .editMessage(let payload): try payload.encode(to: encoder)
    case .undoEdits(let payload): try payload.encode(to: encoder)
    case .stopCommand(let payload): try payload.encode(to: encoder)
    case .signInServer(let payload): try payload.encode(to: encoder)
    case .markGoalDoneFor(let payload): try payload.encode(to: encoder)
    case .setGoal(let payload): try payload.encode(to: encoder)
    case .stop, .compact, .markGoalDone, .checkGoal, .stopHelpers, .startFresh, .renew: break
    }
  }
}

extension NodCommand {
  /// What a runtime names in `options.commands` that carries out a command once, however often
  /// it is sent under the same id.
  public static let onceByID = "commandID"

  /// The command as it goes over `control.sock`.
  public func line(id: UUID? = nil) throws -> Data {
    var line = try NodProtocol.makeEncoder().encode(Named(command: self, id: id))
    line.append(UInt8(ascii: "\n"))
    return line
  }

  private struct Named: Encodable {
    enum Key: String, CodingKey { case commandID }

    let command: NodCommand
    let id: UUID?

    func encode(to encoder: Encoder) throws {
      try command.encode(to: encoder)
      var container = encoder.container(keyedBy: Key.self)
      try container.encodeIfPresent(id, forKey: .commandID)
    }
  }
}
