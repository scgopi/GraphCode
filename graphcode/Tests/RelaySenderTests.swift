import Foundation
import Testing

@testable import GraphcodeKit

@Suite(.timeLimit(.minutes(1)))
struct RelaySenderTests {
  private actor Peer {
    var reply: RelayReply
    var delay: Duration = .zero
    private(set) var texts: [String] = []

    init(_ reply: RelayReply) { self.reply = reply }

    func take(_ command: RelayedCommand) async -> RelayReply {
      let answer = reply
      try? await Task.sleep(for: delay)
      if answer == .applied, case .mailroomPost(let text, _, _) = command.command {
        texts.append(text)
      }
      return answer
    }

    func now(_ reply: RelayReply, after delay: Duration = .zero) {
      self.reply = reply
      self.delay = delay
    }
  }

  private actor News {
    private(set) var heard: [String] = []

    func add(_ command: GraphCommand, _ reason: String) {
      guard case .mailroomPost(let text, _, _) = command else { return }
      heard.append("\(text): \(reason)")
    }
  }

  private func withSender(
    _ reply: RelayReply, _ body: (RelaySender, Peer) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-sender-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let peer = Peer(reply)
    let sender = RelaySender(
      to: "box", directory: directory, isReachable: { true },
      transmit: { .init(reply: await peer.take($0)) }, onRefused: { _, _ in })
    try await body(sender, peer)
  }

  private func post(_ text: String, _ sender: RelaySender) async -> RelaySender.Answer {
    await sender.send(
      .mailroomPost(text: text, topic: nil, from: nil), in: "ssh://box/srv/app",
      limit: .seconds(8))
  }

  @Test
  func whatWaitsForADeletedProjectIsDroppedAndItsSendersHear() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-sender-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let news = News()
    let peer = Peer(.applied)
    let away = RelaySender(
      to: "box", directory: directory, isReachable: { false },
      transmit: { .init(reply: await peer.take($0)) }, onRefused: { await news.add($0, $1) })
    for (text, path) in [("one", "app"), ("two", "else"), ("three", "app")] {
      let answer = await away.send(
        .mailroomPost(text: text, topic: nil, from: nil), in: "ssh://box/srv/\(path)",
        limit: .seconds(8))
      #expect(answer == .saved)
    }
    await away.discard(projectPath: "ssh://box/srv/app", because: "deleted")
    #expect(await news.heard == ["one: deleted", "three: deleted"])

    // Also not after a restart.
    let back = RelaySender(
      to: "box", directory: directory, isReachable: { true },
      transmit: { .init(reply: await peer.take($0)) }, onRefused: { _, _ in })
    await back.drain()
    #expect(await peer.texts == ["two"])
  }

  /// The older message ends the pass, so the newer one is never tried.
  @Test(arguments: [RelayReply.unreachable, .retryLater("closed")])
  func aSenderBehindAnOlderMessageIsToldAtOnce(reply: RelayReply) async throws {
    try await withSender(reply) { sender, peer in
      let started = ContinuousClock.now
      #expect(await post("one", sender) == .saved)
      #expect(await post("two", sender) == .saved)
      #expect(ContinuousClock.now - started < .seconds(2))

      await peer.now(.applied)
      await sender.drain()
      #expect(await peer.texts == ["one", "two"])
    }
  }

  /// One that comes while a pass is running is sent by it, and must not be told it waits.
  @Test
  func sendersAtTheSameTimeAreAllToldItArrived() async throws {
    try await withSender(.applied) { sender, peer in
      await peer.now(.applied, after: .milliseconds(20))
      let answers = await withTaskGroup(of: RelaySender.Answer.self) { group in
        for index in 0..<20 { group.addTask { await post("\(index)", sender) } }
        return await group.reduce(into: [RelaySender.Answer]()) { $0.append($1) }
      }
      #expect(answers.allSatisfy { $0 == .done })
      #expect(await peer.texts.count == 20)
    }
  }

  @Test
  func aMessageNobodyKnowsToBeSavedIsNotCalledFailed() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-sender-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    struct DiskFull: Error {}
    for tearsTheFile in [true, false] {
      let outbox = try RelayOutbox(
        host: "\(tearsTheFile)", directory: directory,
        append: { data, url in
          if tearsTheFile { try data.prefix(5).write(to: url) }
          throw DiskFull()
        },
        replace: { _, _ in throw DiskFull() })
      let sender = RelaySender(
        to: "box", directory: directory, isReachable: { true },
        transmit: { _ in .init(reply: .applied) }, onRefused: { _, _ in }, outbox: outbox)
      let answer = await post("one", sender)
      switch answer {
      case .unknown(let reason): #expect(tearsTheFile && reason.contains("may still go out"))
      case .failed(let reason): #expect(!tearsTheFile && reason.contains("could not be saved"))
      default: Issue.record("\(answer)")
      }
      let passedOn = await sender.forward(relayed("two"), limit: .seconds(5)).reply
      guard case .retryLater = passedOn else {
        Issue.record("\(passedOn)")
        continue
      }
    }
  }

  /// The save goes on when its sender stops waiting.
  @Test
  func aMessageThatIsStillBeingSavedIsNotCalledFailed() async throws {
    try await withSender(.unreachable) { sender, _ in
      var answers: [RelaySender.Answer] = []
      for _ in 0..<50
      where !answers.contains(where: { if case .unknown = $0 { true } else { false } }) {
        answers.append(
          await sender.send(
            .mailroomPost(text: "x", topic: nil, from: nil), in: "ssh://box/srv/app", limit: .zero))
      }
      guard case .unknown? = answers.last else {
        Issue.record("\(answers)")
        return
      }
      #expect(answers.dropLast().allSatisfy { $0 == .saved })
    }
  }

  /// The same on a host, where the client's own daemon turns it into the reply.
  @Test
  func aHostDoesNotCallAMessageRefusedThatIsStillBeingSaved() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-sender-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let gateway = HubGateway(
      directory: directory, graphs: HostedGraphs(directory: directory), onRefused: { _, _ in })
    let command = DaemonCommand.graphCommand(
      projectPath: "ssh://box/srv/app", command: .mailroomPost(text: "x", topic: nil, from: nil))
    var replies: [OwnReply] = []
    for _ in 0..<50 where replies.last?.reason == nil {
      replies.append(await gateway.run(command, for: UUID(), by: .now) { _ in })
    }
    #expect(replies.last?.isUnknown == true, "\(replies)")
    #expect(replies.last?.reason?.contains("may still go out") == true)
  }

  private func relayed(_ text: String, hops: Int = 0) -> RelayedCommand {
    RelayedCommand(
      origin: "other", hops: hops, projectPath: "ssh://box/srv/app",
      command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  /// The host that sent it keeps a message this Mac has no room for, and gives up one that
  /// will never fit.
  @Test
  func whatIsPassedOnIsRefusedOnlyWhenItCanNeverGo() async throws {
    try await withSender(.unreachable) { sender, peer in
      let large = String(repeating: "x", count: 1_000_000)
      for _ in 0..<8 {
        let kept = await sender.forward(relayed(large), limit: .seconds(5))
        #expect(kept.reply == .applied)
        #expect(kept.isWaiting)
      }
      guard
        case .retryLater(let reason) = await sender.forward(relayed(large), limit: .seconds(5))
          .reply
      else {
        Issue.record("a full outbox must ask for another try")
        return
      }
      #expect(reason.contains("no more fit"))
      guard case .refused = await sender.forward(relayed(large + large), limit: .seconds(5)).reply
      else {
        Issue.record("a message that never fits must be refused")
        return
      }
      await peer.now(.applied)
      let through = await sender.forward(relayed("last"), limit: .seconds(5))
      #expect(through.reply == .applied)
      #expect(!through.isWaiting)
    }
  }
}
