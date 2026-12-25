import Foundation

/// The mail a daemon still owes its own loops, kept in the graph file so that a restart
/// delays it instead of losing it.
///
/// Only the copy written to disk carries it (`LoopGraph.savedMail`).
public struct SavedMail: Codable, Equatable, Sendable {
  public struct FollowUp: Codable, Equatable, Sendable {
    public let id: UUID
    public let nodeID: UUID
    public let text: String
    public let watchedPostID: Int?
    public let recorded: Bool
    public let resumesIfAbsent: Bool

    public init(
      id: UUID, nodeID: UUID, text: String, watchedPostID: Int?, recorded: Bool,
      resumesIfAbsent: Bool
    ) {
      self.id = id
      self.nodeID = nodeID
      self.text = text
      self.watchedPostID = watchedPostID
      self.recorded = recorded
      self.resumesIfAbsent = resumesIfAbsent
    }
  }

  /// In the order they are to be typed.
  public var followUps: [FollowUp]

  public init(followUps: [FollowUp] = []) {
    self.followUps = followUps
  }

  public var isEmpty: Bool { followUps.isEmpty }
}
