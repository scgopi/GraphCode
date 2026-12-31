import Foundation

/// What the Mac may ask of one Nod loop on the machine that owns its project, sent only to a
/// daemon that listed `ClientCapability.nodChatV1`.
///
/// No path is ever asked for: the host makes every one itself, from the loop's id.
public enum NodHostRequest: Codable, Equatable, Sendable {
  /// The chat's log from the byte `at` on. `log` is the one that place belongs to.
  case events(log: Data?, at: Int)
  /// Carried out once for each `id`. `keep` is what "Always allow" was agreed to cover; the
  /// host adds it to its own list, for this project.
  case command(id: UUID, NodCommand, keep: [String])
  /// One piece of a file that a message will name, from the byte `at` on.
  case file(id: UUID, name: String, at: Int, data: Data, isLast: Bool)
  case card
}

public enum NodHostAnswer: Codable, Equatable, Sendable {
  public enum Outcome: Codable, Equatable, Sendable {
    case done
    case refused(String)
    /// Nothing runs that could take it, so it was not carried out.
    case notRunning
    /// It may have been carried out. It is not tried again.
    case unknown
  }

  /// `log` names the log this is from: another one than was asked about starts again at 0.
  case events(log: Data?, at: Int, data: Data, size: Int)
  case command(Outcome)
  /// Where the whole file is on the host, once its last piece is there.
  case file(path: String?)
  case card(NodCardState)
}

public enum NodHostLimits {
  /// Encoded in an envelope, this stays under the 1 MiB for one frame.
  public static let piece = 512 * 1024
  public static let command = 256 * 1024
  public static let file = 20 * 1024 * 1024
  /// All files sent to one loop.
  public static let files = 1024 * 1024 * 1024
  /// One record of the log. More than this is not a log.
  public static let record = 32 * 1024 * 1024
  static let logName = 256
}
