import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

private actor Replies {
  private(set) var all: [RelayReply] = []
  func add(_ reply: RelayReply) { all.append(reply) }
}

/// Protocol v2 on the Unix socket, over a real socket pair.
@Suite
struct DaemonConnectionSessionTests {
  private final class Client: @unchecked Sendable {
    let descriptor: Int32
    let session: Task<Void, Never>
    let registry: ProjectRegistry
    let root: URL

    init(firstByteTimeout: TimeInterval = 5) throws {
      var pair: [Int32] = [0, 0]
      #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
      descriptor = pair[0]
      var timeout = timeval(tv_sec: 5, tv_usec: 0)
      setsockopt(
        descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
      root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-session-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
      let replayStore = DaemonReplayStore()
      let registry = ProjectRegistry(
        persistenceDirectory: root, replayStore: replayStore, ensureSession: { _, _ in },
        restoreRebootedSessions: nil, terminateSession: { _, _ in }, restartSession: nil,
        evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
        awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
        readActivity: nil, readSummary: nil, readSessionTitle: nil,
        readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil,
        sessionLiveness: nil, composeBoard: nil,
        startQuickChat: { _, _ in .failure(.unavailable("test")) },
        terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
        enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
      self.registry = registry
      let connection = BufferedUnixSocketConnection(
        fileDescriptor: pair[1], closesDescriptorOnClose: false)
      let running = DaemonConnectionSession(
        connection: connection, registry: registry, replayStore: replayStore, policy: .unix,
        reader: DaemonConnectionSession.Reader(
          firstFrame: {
            try await connection.receiveFrame(
              firstByteTimeout: firstByteTimeout, stallTimeout: 5)
          },
          nextFrame: { try await connection.receiveFrame(firstByteTimeout: nil, stallTimeout: 5) },
          discard: { try await connection.discard($0, stallTimeout: 5) },
          isTimeout: {
            $0 as? FramedMessageIO.IOError == .readFailed(errno: ETIMEDOUT)
          }))
      session = Task {
        let outcome = await running.run()
        await registry.removeConnection(connection.id)
        if outcome == .refused { await connection.flush(timeout: 2) }
        connection.closeDescriptor()
      }
    }

    deinit {
      close(descriptor)
      try? FileManager.default.removeItem(at: root)
    }

    var projectPath: String { root.appendingPathComponent("project").path }

    func send(_ value: some Encodable) throws { try send(raw: JSONEncoder().encode(value)) }
    func send(raw data: Data) throws {
      try FramedMessageIO.writeFrame(data, to: descriptor, maxPayloadBytes: Int(Int32.max))
    }
    func receive() throws -> Data { try FramedMessageIO.readFrame(from: descriptor) }
    func envelope() throws -> DaemonWireEnvelope {
      try JSONDecoder().decode(DaemonWireEnvelope.self, from: receive()).validated()
    }
    func greet() throws -> DaemonWireEnvelope {
      try send(DaemonWireEnvelope.hello(supportedVersions: [1, 2]))
      return try envelope()
    }
    func reply(to id: UUID) throws -> DaemonWireEnvelope {
      while true {
        let next = try envelope()
        if next.requestID == id { return next }
      }
    }
    func request(_ command: DaemonCommand) throws -> DaemonWireEnvelope {
      let id = UUID()
      try send(DaemonWireEnvelope.request(id: id, command: command))
      return try reply(to: id)
    }
  }

  @Test
  func helloSelectsV2AndListsWhatTheDaemonUnderstands() throws {
    let client = try Client()
    let hello = try client.greet()
    #expect(hello.selectedVersion == 2)
    #expect(hello.capabilities == ["relay.v1", "settings.v1", "templates.v1"])
    let listed = try client.request(.listRecentProjects)
    #expect(listed.event == .recentProjectsListed([]))
    #expect(DaemonConnectionSession.Policy.unix.capabilities?.contains("nod.v1") == false)
    #expect(
      DaemonConnectionSession.Policy.unix.forHost.capabilities?.suffix(3) == [
        "nod.v1", "nodChat.v1", "nodModels.v1",
      ])
  }

  @Test
  func capabilitiesAreLeftOutWhenEmptyAndRefusedOutsideAHelloResponse() throws {
    let plain = try JSONEncoder().encode(DaemonWireEnvelope.helloResponse(selectedVersion: 2))
    let object = try #require(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
    #expect(Set(object.keys) == ["version", "kind", "supportedVersions", "selectedVersion"])

    var offered = DaemonWireEnvelope.hello(supportedVersions: [2])
    offered.capabilities = ["relay.v1"]
    var others = [offered]
    others.append(.request(id: UUID(), command: .listRecentProjects))
    others.append(.success(id: UUID()))
    others.append(.response(id: UUID(), event: .errorOccurred("x")))
    others.append(.event(sequence: 1, event: .errorOccurred("x")))
    others.append(.error(id: nil, code: "x", message: "x"))
    for var envelope in others {
      envelope.capabilities = ["relay.v1"]
      #expect(throws: DaemonWireEnvelope.ValidationError.unexpectedField) {
        try envelope.validated()
      }
    }
  }

  @Test
  func aClientBuiltBeforeCapabilitiesStillReadsTheHello() throws {
    struct OldEnvelope: Decodable {
      var version: Int
      var kind: DaemonWireEnvelope.Kind
      var supportedVersions: [Int]?
      var selectedVersion: Int?
    }
    let hello = try JSONEncoder().encode(
      DaemonWireEnvelope.helloResponse(
        selectedVersion: 2, capabilities: ["relay.v1", "from.the.future"]))
    let old = try JSONDecoder().decode(OldEnvelope.self, from: hello)
    #expect(old.version == 2 && old.kind == .hello && old.selectedVersion == 2)
    let new = try JSONDecoder().decode(DaemonWireEnvelope.self, from: hello).validated()
    #expect(new.capabilities == ["relay.v1", "from.the.future"])
  }

  @Test
  func aFrameThatCannotBeReadIsRefusedUnderItsID() throws {
    let client = try Client()
    let id = UUID()
    try client.send(raw: Data(#"{"fromTheFuture":{},"replyID":"\#(id.uuidString)"}"#.utf8))
    let message = DaemonWireProtocol.unrecognizedCommandMessage
    for expected in [DaemonEvent.errorOccurred(message), .reply(id: id, .refused(message))] {
      #expect(try JSONDecoder().decode(DaemonEvent.self, from: client.receive()) == expected)
    }
    try client.send(CommandFrame(.listRecentProjects, replyID: nil))
    let listed = try JSONDecoder().decode(DaemonEvent.self, from: client.receive())
    #expect(listed == .recentProjectsListed([]))
  }

  @Test
  func anUndecodableFirstFrameGetsTheV1AnswerAndTheConnectionStays() throws {
    let client = try Client()
    try client.send(raw: Data(#"{"commandFromTheFuture":{}}"#.utf8))
    let refused = try JSONDecoder().decode(DaemonEvent.self, from: client.receive())
    #expect(refused == .errorOccurred(DaemonWireProtocol.unrecognizedCommandMessage))
    try client.send(DaemonCommand.listRecentProjects)
    let listed = try JSONDecoder().decode(DaemonEvent.self, from: client.receive())
    #expect(listed == .recentProjectsListed([]))
  }

  @Test
  func theErrorBeforeACloseReachesTheClient() throws {
    for _ in 0..<50 {
      let client = try Client()
      try client.send(DaemonWireEnvelope.request(id: UUID(), command: .listRecentProjects))
      #expect(try client.envelope().error?.code == DaemonWireErrorCode.expectedHello.rawValue)
      #expect(throws: FramedMessageIO.IOError.connectionClosed) { try client.receive() }
    }
  }

  @Test
  func aRequestOverTheLimitIsAnsweredAndTheConnectionStays() throws {
    let client = try Client()
    _ = try client.greet()
    let id = UUID()
    let path = "/" + String(repeating: "a", count: FramedMessageIO.v2MaxPayloadBytes)
    try client.send(DaemonWireEnvelope.request(id: id, command: .openProject(path: path)))
    #expect(try client.reply(to: id).error?.code == DaemonWireErrorCode.payloadTooLarge.rawValue)

    try client.send(raw: Data(repeating: 0x78, count: FramedMessageIO.legacyMaxPayloadBytes + 1))
    #expect(try client.envelope().error?.code == DaemonWireErrorCode.payloadTooLarge.rawValue)
    #expect(try client.request(.listRecentProjects).kind == .response)
  }

  @Test
  func anOversizedHelloMayBeSentAgain() throws {
    let client = try Client()
    let path = String(repeating: "a", count: FramedMessageIO.v2MaxPayloadBytes)
    try client.send(
      DaemonWireEnvelope.hello(
        supportedVersions: [2], subscription: DaemonWireSubscription(projectPaths: [path])))
    #expect(try client.envelope().error?.code == DaemonWireErrorCode.payloadTooLarge.rawValue)
    #expect(try client.greet().selectedVersion == 2)
  }

  @Test
  func aGraphOverTheLimitIsReportedAndTheClientIsKept() async throws {
    let client = try Client()
    let writer = UUID()
    await client.registry.addConnection(
      id: writer, connection: BufferedUnixSocketConnection(id: writer, fileDescriptor: -1))
    await client.registry.handle(.openProject(path: client.projectPath), connectionID: writer)
    let brief = String(repeating: "b", count: FramedMessageIO.v2MaxPayloadBytes)
    await client.registry.handle(
      .graphCommand(
        projectPath: client.projectPath,
        command: .createNode(
          NodeDraft(title: "Big", loopType: .turnBased, firstInstruction: brief))),
      connectionID: writer)

    _ = try client.greet()
    let opened = try client.request(.openProject(path: client.projectPath))
    #expect(opened.error?.code == DaemonWireErrorCode.payloadTooLarge.rawValue)
    #expect(try client.request(.listRecentProjects).kind == .response)
  }

  @Test
  func aRelayedCommandIsRefusedWithAReason() throws {
    let client = try Client()
    _ = try client.greet()
    let relayed = RelayedCommand(
      origin: "mac", projectPath: client.projectPath, command: .restartSessions)
    let refused = try client.request(.relayedCommand(relayed))
    #expect(refused.error?.code == DaemonWireErrorCode.requestFailed.rawValue)
    #expect(refused.error?.message.isEmpty == false)
  }

  /// `RelayReply` as the sender's end reads the answer.
  private func relay(_ command: RelayedCommand, over client: Client) -> RelayReply {
    guard let answer = try? client.request(.relayedCommand(command)) else { return .unreachable }
    guard let error = answer.error else { return .applied }
    return error.code == DaemonWireErrorCode.relayRefused.rawValue
      ? .refused(error.message) : .retryLater(error.message)
  }

  @Test
  func aRelayedCommandIsAppliedOnceOverTheWire() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let client = try Client()
      _ = try client.greet()
      _ = try client.request(.openProject(path: client.projectPath))
      let post = RelayedCommand(
        origin: "mac", projectPath: client.projectPath,
        command: .mailroomPost(text: "over the wire", topic: nil, from: nil))
      for _ in 0..<2 { #expect(relay(post, over: client) == .applied) }

      let lost = RelayedCommand(
        origin: "mac", projectPath: client.projectPath,
        command: .messageNode(UUID(), text: "nobody", from: nil, followUp: false))
      guard case .refused = relay(lost, over: client) else {
        Issue.record("a message to a loop that is not there was not refused for good")
        return
      }
      let read = try client.request(.openProject(path: client.projectPath))
      guard case .graphChanged? = read.event else {
        Issue.record("no graph")
        return
      }
      client.registry.flushPersistence()
      let saved = ProjectPersistence(baseDirectory: client.root)
        .loadGraph(path: ProjectRegistry.canonicalize(client.projectPath))
      #expect(saved?.mailroom.map(\.body) == ["over the wire"])
    }
  }

  @Test
  func aMessageTheHostCannotTakeYetStaysSavedUntilItCan() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let client = try Client()
      _ = try client.greet()
      let outbox = try RelayOutbox(
        host: "build", directory: client.root.appendingPathComponent("sender"))
      let post = RelayedCommand(
        origin: "mac", projectPath: client.projectPath,
        command: .mailroomPost(text: "patient", topic: nil, from: nil))
      try await outbox.save(post)

      func drain() async -> [RelayReply] {
        let replies = Replies()
        await outbox.drain(
          send: { command in
            let reply = relay(command, over: client)
            await replies.add(reply)
            return reply
          },
          onRefused: { _, reason in Issue.record("given up: \(reason)") })
        return await replies.all
      }
      guard case .retryLater(let reason)? = await drain().first else {
        Issue.record("a closed project was not answered with a retry")
        return
      }
      #expect(reason.contains("isn't open"))
      #expect(await outbox.waiting.map(\.id) == [post.id])

      _ = try client.request(.openProject(path: client.projectPath))
      #expect(await drain() == [.applied])
      #expect(await outbox.waiting.isEmpty)
    }
  }

  @Test
  func anUnusableLedgerKeepsTheMessageWithTheSender() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let client = try Client()
      _ = try client.greet()
      _ = try client.request(.openProject(path: client.projectPath))
      let relayFolder = client.root.appendingPathComponent("relay")
      try Data("a file where the folder goes".utf8).write(to: relayFolder)
      let post = RelayedCommand(
        origin: "mac", projectPath: client.projectPath,
        command: .mailroomPost(text: "x", topic: nil, from: nil))
      guard case .retryLater = relay(post, over: client) else {
        Issue.record("applied without a ledger")
        return
      }
      try FileManager.default.removeItem(at: relayFolder)
      #expect(relay(post, over: client) == .applied)
    }
  }

  @Test
  func aRelayedCommandWithTheFlagOffReadsAsUnknown() async throws {
    let client = try Client()
    let id = UUID()
    await client.registry.addConnection(
      id: id, connection: BufferedUnixSocketConnection(id: id, fileDescriptor: -1))
    let relayed = DaemonCommand.relayedCommand(
      RelayedCommand(origin: "mac", projectPath: "/p", command: .restartSessions))
    let off = await RemoteDaemons.$rampOverride.withValue(false) {
      await client.registry.apply(relayed, connectionID: id)
    }
    #expect(off?.error == DaemonWireProtocol.unrecognizedCommandMessage)
    let v1 = await RemoteDaemons.$rampOverride.withValue(true) {
      await client.registry.apply(relayed, connectionID: id)
    }
    #expect(v1?.error == "relayed commands require daemon protocol v2.")
  }

  @Test
  func aClientThatNeverSpeaksIsLetGo() throws {
    let client = try Client(firstByteTimeout: 0.2)
    let started = Date()
    #expect(throws: FramedMessageIO.IOError.connectionClosed) { try client.receive() }
    #expect(Date().timeIntervalSince(started) < 4)
  }

  @Test
  func anIdleClientIsKeptAfterItsFirstFrame() throws {
    let client = try Client(firstByteTimeout: 0.2)
    _ = try client.greet()
    Thread.sleep(forTimeInterval: 0.6)
    #expect(try client.request(.listRecentProjects).kind == .response)
  }
}
