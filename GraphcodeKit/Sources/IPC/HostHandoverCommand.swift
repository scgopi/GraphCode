import Foundation

/// What a process made for one call of a handover (`HandoverCallRunner`) asks of the host's
/// running daemon, on the same machine. Only a daemon marked as a host takes it.
public struct HostHandoverCommand: Codable, Equatable, Sendable {
  public enum Action: String, Codable, Sendable {
    case freeze, thaw, start, letGo, delivered
  }

  public var action: Action
  /// The project's real path here.
  public var projectPath: String
  /// Seconds until the daemon has to have answered.
  public var limit: Double

  public init(action: Action, projectPath: String, limit: Double) {
    self.action = action
    self.projectPath = projectPath
    self.limit = limit
  }
}
