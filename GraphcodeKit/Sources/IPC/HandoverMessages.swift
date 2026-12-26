import Foundation

/// What the app and the Mac's daemon say to each other about handing a project to its host
/// and taking it back. Every case here belongs to `ClientCapability.handoverV1`: one added
/// later needs a capability of its own, because an older reader cannot decode it.
///
/// Projects have the name the Mac gives them, `ssh://host/path`.
public enum HandoverRequest: Codable, Equatable, Sendable {
  /// Whether it can be done, and what a person has to be told first. Changes nothing.
  case preview(projectPath: String)
  /// A person confirmed what `preview` said. `confirmedProjects` are the host's other
  /// projects they were shown.
  case handOver(projectPath: String, confirmedProjects: [String])
  case takeBack(projectPath: String)
  /// Calls off whichever of the two is under way.
  case cancel(projectPath: String)
  /// Takes GraphCode's daemon off the project's host, which owns no project any more. A step
  /// of its own: a later handover would have to set everything up again.
  case removeFromHost(projectPath: String)
  /// Brings the daemon on the project's host to this Mac's version.
  case updateHost(projectPath: String)

  public var projectPath: String {
    switch self {
    case .preview(let path), .handOver(let path, _), .takeBack(let path), .cancel(let path),
      .removeFromHost(let path), .updateHost(let path):
      return path
    }
  }

  /// A project that is handed over must not be stranded when the feature is turned off. One on
  /// a host that is too old can only be taken back after an update.
  public var needsFeature: Bool {
    switch self {
    case .preview, .handOver: return true
    case .takeBack, .cancel, .removeFromHost, .updateHost: return false
    }
  }
}

/// Sent only to a connection that announced `ClientCapability.handoverV1`.
public enum HandoverEvent: Codable, Equatable, Sendable {
  /// The answer to the announcement, also when nothing is under way. Without it the daemon
  /// cannot hand a project over, and nothing about it may be offered.
  case underWay([HandoverProgress])
  case changed(HandoverProgress)
  case offer(HandoverOffer)
  /// Nothing was started or changed. Only to the connection that asked.
  case refused(projectPath: String, reason: String)
  /// The answer to `removeFromHost`: the daemon is gone, or why it is not. Only to the
  /// connection that asked.
  case removal(projectPath: String, refusal: String?)
  /// The answer to `updateHost`, in the same way.
  case hostUpdate(projectPath: String, refusal: String?)
}

/// What a person is told before a project is handed over.
public struct HandoverOffer: Codable, Equatable, Sendable {
  public var projectPath: String
  /// Why it cannot be done now.
  public var obstacle: String?
  /// The projects the host already runs. This Mac's settings will apply to them too.
  public var otherProjects: [String]
  /// What a person should know before they confirm, a sentence each. Nothing here stops them.
  public var warnings: [String]

  public static let noStartAfterReboot =
    "This machine will not start GraphCode by itself after a reboot. Its loops wait until "
    + "somebody signs in to it or this Mac connects."
  public static let olderMacs =
    "If another Mac uses this project with an older GraphCode, update it or remove the project "
    + "there first. An older version does not know that the host runs the project now."

  public init(
    projectPath: String, obstacle: String? = nil, otherProjects: [String] = [],
    warnings: [String] = []
  ) {
    self.warnings = warnings
    self.projectPath = projectPath
    self.obstacle = obstacle
    self.otherProjects = otherProjects
  }
}

extension HandoverOffer {
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      projectPath: try values.decode(String.self, forKey: .projectPath),
      obstacle: try values.decodeIfPresent(String.self, forKey: .obstacle),
      otherProjects: try values.decode([String].self, forKey: .otherProjects),
      warnings: try values.decodeIfPresent([String].self, forKey: .warnings) ?? [])
  }
}

/// How far one handover or one return is.
public struct HandoverProgress: Codable, Equatable, Sendable {
  public enum Direction: String, Codable, Sendable {
    case toHost, toMac
  }

  /// The engine's steps as a person sees them, in this order.
  public enum Phase: String, Codable, CaseIterable, Sendable {
    case check, prepare, pause, copy, switchOwner, start
  }

  public enum Outcome: Codable, Equatable, Sendable {
    case finished
    /// The project is where it was before.
    case undone(reason: String)
  }

  public var projectPath: String
  public var direction: Direction
  public var phase: Phase
  /// What is going on, in words.
  public var explanation: String
  /// Whether it is on its way back to where it began.
  public var isUndoing: Bool
  public var mayCancel: Bool
  /// What it waits for. It is tried again without a person.
  public var trouble: String?
  /// Present once, in the last event about it.
  public var outcome: Outcome?

  public init(
    projectPath: String, direction: Direction, phase: Phase, explanation: String,
    isUndoing: Bool = false, mayCancel: Bool, trouble: String? = nil, outcome: Outcome? = nil
  ) {
    self.projectPath = projectPath
    self.direction = direction
    self.phase = phase
    self.explanation = explanation
    self.isUndoing = isUndoing
    self.mayCancel = mayCancel
    self.trouble = trouble
    self.outcome = outcome
  }
}
