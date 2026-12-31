import Foundation
import MailroomKit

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
    /// When it was sent. Absent in what 0.1.94-beta11 and older saved.
    public let sentAt: Date?

    public init(
      id: UUID, nodeID: UUID, text: String, watchedPostID: Int?, recorded: Bool,
      resumesIfAbsent: Bool, sentAt: Date? = nil
    ) {
      self.id = id
      self.nodeID = nodeID
      self.text = text
      self.watchedPostID = watchedPostID
      self.recorded = recorded
      self.resumesIfAbsent = resumesIfAbsent
      self.sentAt = sentAt
    }

    /// The words to type. Nobody should take one that waited over a day for new.
    func textToType(now: Date = Date()) -> String {
      let days = sentAt.map { Int(now.timeIntervalSince($0) / 86400) } ?? 0
      guard days >= 1 else { return text }
      let tag = "[graphcode] "
      let words = text.hasPrefix(tag) ? String(text.dropFirst(tag.count)) : text
      return "\(tag)(sent \(days) day\(days == 1 ? "" : "s") ago) \(words)"
    }
  }

  /// A message from another machine that is typed without waiting for its loop to go idle.
  public struct Send: Codable, Equatable, Sendable {
    public let id: UUID
    public let nodeID: UUID
    public let text: String
    public let isBroadcast: Bool

    public init(id: UUID, nodeID: UUID, text: String, isBroadcast: Bool) {
      self.id = id
      self.nodeID = nodeID
      self.text = text
      self.isBroadcast = isBroadcast
    }
  }

  /// A relayed command whose result is in this graph but whose id is not yet known to be in
  /// `RelayLedger`. Its posts are here too, because the Mailroom is a second file and a crash
  /// can come between the two.
  public struct Relayed: Codable, Equatable, Sendable {
    public let id: UUID
    public let posts: [MailroomPost]

    public init(id: UUID, posts: [MailroomPost]) {
      self.id = id
      self.posts = posts
    }
  }

  /// In the order they are to be typed.
  public var followUps: [FollowUp]
  public var sends: [Send]
  public var relayed: [Relayed]

  public init(followUps: [FollowUp] = [], sends: [Send] = [], relayed: [Relayed] = []) {
    self.followUps = followUps
    self.sends = sends
    self.relayed = relayed
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    followUps = try container.decodeIfPresent([FollowUp].self, forKey: .followUps) ?? []
    sends = try container.decodeIfPresent([Send].self, forKey: .sends) ?? []
    relayed = try container.decodeIfPresent([Relayed].self, forKey: .relayed) ?? []
  }

  public var isEmpty: Bool { followUps.isEmpty && sends.isEmpty && relayed.isEmpty }
}
