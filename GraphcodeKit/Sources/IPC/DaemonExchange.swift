import Foundation
import MailroomKit

/// A command line's talk with its daemon: each command gets its own answer, and what others
/// change meanwhile is not taken for it.
///
/// A daemon that does not know `replyID` says so by not answering the open with one. The
/// first graph or error after a command then has to count as its answer, as it always did.
public final class DaemonExchange {
  public enum Answer: Equatable {
    /// The last graph and mail that came before the daemon said it was done.
    case done(LoopGraph?, Mailbox?)
    case refused(String)
    /// The daemon answered, but another machine that may have done it did not.
    case unknown(String)
  }

  private let client: DaemonSocketClient
  private var isTold = false
  private var graph: LoopGraph?
  /// The answer to `DaemonCommand.nodModels`, once `ask` said `done`.
  public private(set) var nodModels: NodModelAnswer?
  /// What the daemon said beside its last answer, which is `done`.
  public private(set) var note: String?

  public init(_ client: DaemonSocketClient) { self.client = client }

  /// Throws `ClientError.timedOut` once the client's timeout is over, counted from here: that
  /// others keep the connection busy does not make this wait longer.
  public func ask(_ command: DaemonCommand) throws -> Answer {
    let id = UUID()
    let deadline = Date().addingTimeInterval(client.timeout)
    var mailbox: Mailbox?
    var answer: Answer?
    let isOpen = if case .openProject = command { true } else { false }
    let isRead =
      switch command {
      case .mailbox, .nodModels: true
      default: false
      }
    try client.send(command, replyID: isTold || isOpen ? id : nil)
    _ = try client.waitForEvent(
      matching: { event in
        switch event {
        case .reply(id, .received): isTold = true
        case .reply(id, .refused(let reason, let isUnknown)):
          answer = isUnknown == true ? .unknown(reason) : .refused(reason)
        case .reply(id, .accepted(let waitsForHost, let said)):
          graph?.waitsForHost = waitsForHost
          note = said
          answer = .done(graph, mailbox)
        case .graphChanged(let changed):
          graph = changed
          if !isTold, !isRead { answer = .done(changed, nil) }
        case .mailbox(_, let mail):
          mailbox = mail
          if !isTold, isRead { answer = .done(graph, mail) }
        case .nodModels(let models):
          nodModels = models
          if !isTold, isRead { answer = .done(graph, nil) }
        case .errorOccurred(let reason):
          if !isTold { answer = .refused(reason) }
        default: break
        }
        return answer != nil
      }, by: deadline)
    guard let answer else { throw DaemonSocketClient.ClientError.timedOut }
    return answer
  }
}
