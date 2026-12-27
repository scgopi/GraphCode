import Foundation

/// What became of the one command that a client sent with a `replyID`. Graphs and errors on
/// its connection may be about what others did.
///
/// The id stands beside the command in the frame and not in `DaemonCommand`: it is between a
/// client and its own daemon, and nothing that saves or passes on a command can take it along.
/// A daemon that does not know it ignores it, and a client that sends none is sent no reply.
public enum OwnReply: Codable, Sendable, Equatable {
  /// The first answer to an open, before its graph: this daemon replies. Without it the
  /// client has to take the first graph or error for the answer.
  case received
  /// `waitsForHost` names the machine a saved message waits for. `note` is what else the sender
  /// should know, though the command was carried out.
  case accepted(waitsForHost: String?, note: String? = nil)
  /// `isUnknown` when it may have been carried out all the same. Optional, like `note`: daemons
  /// and clients of before do not send or read them, and a case of its own would end the Python
  /// command line of before.
  case refused(String, isUnknown: Bool? = nil)
}

public struct CommandFrame: Encodable, Sendable {
  private enum Key: String, CodingKey { case replyID }
  private struct Asked: Decodable { let replyID: UUID? }

  let command: DaemonCommand
  let replyID: UUID?

  public init(_ command: DaemonCommand, replyID: UUID?) {
    self.command = command
    self.replyID = replyID
  }

  public func encode(to encoder: any Encoder) throws {
    try command.encode(to: encoder)
    var container = encoder.container(keyedBy: Key.self)
    try container.encodeIfPresent(replyID, forKey: .replyID)
  }

  public static func replyID(in data: Data) -> UUID? {
    guard data.range(of: Data(#""replyID""#.utf8)) != nil else { return nil }
    return (try? JSONDecoder().decode(Asked.self, from: data))?.replyID
  }
}

/// Gives one client its reply, once: whoever knows the outcome first says it.
actor ReplySlip {
  private let send: @Sendable (OwnReply) async -> Void
  private var isGiven = false

  init(send: @escaping @Sendable (OwnReply) async -> Void) { self.send = send }

  func give(_ reply: OwnReply) async {
    guard !isGiven else { return }
    isGiven = true
    await send(reply)
  }
}
