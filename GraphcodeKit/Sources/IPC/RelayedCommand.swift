import Foundation

/// A command one machine's daemon carries to another's on a client's behalf.
///
/// Every field arrives from another machine: call `validated()` before using any of them.
public struct RelayedCommand: Codable, Equatable, Sendable {
  public static let maxHops = 2
  public static let maxOriginBytes = 255

  /// Made once by the first sender and reused on every retry, so a receiver can tell a
  /// second delivery from a second command.
  public let id: UUID
  /// The machine the command was first sent from. Order holds per origin and target.
  public let origin: String
  /// How many daemons have passed this on: 0 from its first sender.
  public let hops: Int
  public let projectPath: String
  public let command: GraphCommand

  public init(
    id: UUID = UUID(), origin: String, hops: Int = 0, projectPath: String, command: GraphCommand
  ) {
    self.id = id
    self.origin = origin
    self.hops = hops
    self.projectPath = projectPath
    self.command = command
  }

  @discardableResult
  public func validated() throws -> Self {
    guard !origin.isEmpty, origin.utf8.count <= Self.maxOriginBytes,
      !origin.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { throw ValidationError.invalidOrigin }
    guard hops >= 0 else { throw ValidationError.invalidHops(hops) }
    guard hops <= Self.maxHops else { throw ValidationError.tooManyHops(hops) }
    guard !projectPath.isEmpty, !projectPath.contains("\0") else {
      throw ValidationError.invalidProjectPath
    }
    return self
  }

  /// The same command, id and origin included, as the next daemon should receive it.
  /// `projectPath` is the receiving machine's name for the project.
  public func forwarded(toProjectPath projectPath: String) throws -> Self {
    try Self(
      id: id, origin: origin, hops: validated().hops + 1, projectPath: projectPath,
      command: command
    ).validated()
  }

  public enum ValidationError: Error, Equatable, CustomStringConvertible {
    case invalidOrigin
    case invalidHops(Int)
    case tooManyHops(Int)
    case invalidProjectPath

    public var description: String {
      switch self {
      case .invalidOrigin: return "a relayed command must name the machine it came from"
      case .invalidHops(let hops): return "a relayed command cannot have \(hops) hops"
      case .tooManyHops(let hops):
        return
          "a relayed command passed through \(hops) daemons; the limit is \(RelayedCommand.maxHops)"
      case .invalidProjectPath: return "a relayed command must name a project"
      }
    }
  }
}

extension GraphCommand {
  /// Whether this may wait on disk for a machine that is offline. Everything else is
  /// answered now or refused now: an edit applied hours later would land on a graph its
  /// sender never saw.
  public var maySaveForLater: Bool {
    switch self {
    case .messageNode, .broadcastMessage, .mailroomPost: return true
    case .subGraphCommand(_, let command): return command.maySaveForLater
    default: return false
    }
  }

  /// The loop that sent a message or post.
  var sendingLoop: UUID? {
    switch self {
    case .messageNode(_, _, let from, _), .broadcastMessage(_, let from),
      .mailroomPost(_, _, let from):
      return from
    case .subGraphCommand(_, let command): return command.sendingLoop
    default: return nil
    }
  }
}
