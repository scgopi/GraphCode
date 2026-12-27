import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// The command line's side: it takes the daemon's answer to its own command, and nobody else's.
@Suite(.timeLimit(.minutes(1)))
struct DaemonExchangeTests {
  private static let path = "/tmp/exchange"
  private static let command = DaemonCommand.graphCommand(
    projectPath: path, command: .memoNode(UUID(), text: "x", from: nil))
  private static let opened = graph("opened")

  private static func graph(_ name: String) -> LoopGraph {
    LoopGraph(project: ProjectRef(path: path, name: name))
  }

  /// A client whose daemon answers each frame with what `answers` says to its id.
  private func connected(
    timeout: TimeInterval = 10, knowsReplies: Bool = true,
    _ answers: @escaping @Sendable (UUID?) -> [DaemonEvent]
  ) -> DaemonSocketClient {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let daemon = pair[1]
    var on: Int32 = 1
    setsockopt(daemon, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    Thread.detachNewThread {
      defer { close(daemon) }
      var isOpen = false
      while let data = try? FramedMessageIO.readFrame(from: daemon) {
        let id = CommandFrame.replyID(in: data)
        let events: [DaemonEvent] =
          if isOpen {
            answers(id)
          } else if knowsReplies, let id {
            [
              .reply(id: id, .received), .graphChanged(Self.opened),
              .reply(id: id, .accepted(waitsForHost: nil)),
            ]
          } else {
            [.graphChanged(Self.opened)]
          }
        isOpen = true
        for event in events {
          guard let frame = try? JSONEncoder().encode(event) else { continue }
          try? FramedMessageIO.writeFrame(frame, to: daemon)
        }
      }
    }
    return DaemonSocketClient(fileDescriptor: pair[0], timeout: timeout)
  }

  private func run(
    _ command: DaemonCommand = Self.command, knowsReplies: Bool = true,
    _ answers: @escaping @Sendable (UUID?) -> [DaemonEvent]
  ) throws -> DaemonExchange.Answer {
    let client = connected(knowsReplies: knowsReplies, answers)
    defer { client.closeConnection() }
    let exchange = DaemonExchange(client)
    #expect(try exchange.ask(.openProject(path: Self.path)) == .done(Self.opened, nil))
    return try exchange.ask(command)
  }

  @Test
  func whatOthersDoIsNotTheAnswer() throws {
    let refused = try run { id in
      [
        .graphChanged(Self.graph("somebody's")), .errorOccurred("somebody's"),
        .reply(id: UUID(), .accepted(waitsForHost: nil)), .reply(id: id!, .refused("yours")),
      ]
    }
    #expect(refused == .refused("yours"))
    let mine = Self.graph("mine")
    let done = try run { id in
      [
        .errorOccurred("somebody's"), .graphChanged(mine), .reply(id: UUID(), .refused("theirs")),
        .reply(id: id!, .accepted(waitsForHost: nil)),
      ]
    }
    #expect(done == .done(mine, nil))
  }

  /// The mail is marked read by now, so an error of somebody else must not hide it.
  @Test
  func mailIsNotLostToSomebodysError() throws {
    let mailbox = Mailbox(
      posts: [], bodiesTrimmed: false, digest: MailroomDigest(count: 0, latestID: 0, fingerprint: 0)
    )
    let query = DaemonCommand.mailbox(
      projectPath: Self.path, query: MailboxQuery(selection: .board))
    let answer = try run(query) { id in
      [
        .errorOccurred("somebody's"), .mailbox(projectPath: Self.path, mailbox: mailbox),
        .reply(id: id!, .accepted(waitsForHost: nil)),
      ]
    }
    #expect(answer == .done(Self.opened, mailbox))
  }

  @Test
  func aSavedMessageSaysWhomItWaitsForWhateverGraphCameLast() throws {
    let answer = try run { id in
      [.graphChanged(Self.graph("somebody's")), .reply(id: id!, .accepted(waitsForHost: "box"))]
    }
    guard case .done(let graph?, _) = answer else {
      Issue.record("\(answer)")
      return
    }
    #expect(GraphcodeCommand.renderWaiting(graph)?.contains("box") == true)
  }

  @Test
  func whatMayHaveBeenDoneIsNoRefusal() throws {
    let answer = try run { id in [.reply(id: id!, .refused("silent", isUnknown: true))] }
    #expect(answer == .unknown("silent"))
    #expect(try run { id in [.reply(id: id!, .refused("no", isUnknown: false))] } == .refused("no"))
  }

  @Test
  func aNoteBelongsToOneAnswer() throws {
    let notes = LockedNotes(["who", nil])
    let client = connected { id in
      [.reply(id: id!, .accepted(waitsForHost: nil, note: notes.next()))]
    }
    defer { client.closeConnection() }
    let exchange = DaemonExchange(client)
    _ = try exchange.ask(.openProject(path: Self.path))
    #expect(exchange.note == nil)
    #expect(try exchange.ask(Self.command) == .done(Self.opened, nil))
    #expect(exchange.note == "who")
    _ = try exchange.ask(Self.command)
    #expect(exchange.note == nil)
  }

  @Test
  func anOlderDaemonIsReadAsBeforeAndSentNoID() throws {
    let ids = LockedIDs()
    let answer = try run(knowsReplies: false) { id in
      ids.add(id)
      return [.errorOccurred("no")]
    }
    #expect(answer == .refused("no"))
    #expect(ids.all == [nil])
  }

  /// Each graph of somebody else used to start the wait, or the count of 64 frames, again.
  @Test
  func othersDoNotMakeItWaitLonger() throws {
    let client = connected(timeout: 1) { _ in
      Thread.sleep(forTimeInterval: 0.6)
      return Array(repeating: .graphChanged(Self.graph("somebody's")), count: 200)
    }
    defer { client.closeConnection() }
    let exchange = DaemonExchange(client)
    _ = try exchange.ask(.openProject(path: Self.path))
    let began = ContinuousClock.now
    #expect(throws: DaemonSocketClient.ClientError.timedOut) {
      _ = try exchange.ask(Self.command)
    }
    let waited = ContinuousClock.now - began
    #expect(waited > .milliseconds(900) && waited < .seconds(5))
  }
}

private final class LockedNotes: @unchecked Sendable {
  private let lock = NSLock()
  private var notes: [String?]
  init(_ notes: [String?]) { self.notes = notes }
  func next() -> String? { lock.withLock { notes.removeFirst() } }
}

private final class LockedIDs: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [UUID?] = []
  var all: [UUID?] { lock.withLock { ids } }
  func add(_ id: UUID?) { lock.withLock { ids.append(id) } }
}
