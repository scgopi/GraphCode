import Foundation
import GraphcodeKit
import Testing

@Suite
struct QuickChatProtocolTests {
  @Test
  func commandAndEventCodableRoundTrip() throws {
    let commands: [DaemonCommand] = [
      .listQuickChats,
      .createQuickChat(title: "Scratch", backend: .claudeCode),
      .openQuickChat(id: UUID()),
      .renameQuickChat(id: UUID(), title: "Renamed"),
      .deleteQuickChat(id: UUID()),
    ]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for command in commands {
      #expect(try decoder.decode(DaemonCommand.self, from: encoder.encode(command)) == command)
    }

    let chat = QuickChat(title: "Scratch")
    let events: [DaemonEvent] = [
      .quickChatsListed([chat]),
      .quickChatChanged(chat),
      .quickChatDeleted(chat.id),
      .quickChatActivity(
        id: chat.id,
        activity: QuickChatActivity(sequence: 2, text: "editing", presence: .unknown)),
    ]
    for event in events {
      #expect(try decoder.decode(DaemonEvent.self, from: encoder.encode(event)) == event)
    }
  }

  @Test
  func storeKeepsActivitySequenceOnStableChatIdentity() throws {
    let directory = URL(fileURLWithPath: "quick-chat-protocol-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = QuickChatStore(baseDirectory: directory)
    let chat = QuickChat(title: "Scratch")
    try store.create(chat)
    _ = try store.updateActivity(id: chat.id, activity: QuickChatActivity(sequence: 1, text: "first"))
    _ = try store.updateActivity(id: chat.id, activity: QuickChatActivity(sequence: 2, text: "second"))
    #expect(store.chat(id: chat.id)?.activity?.sequence == 2)
    #expect(store.chat(id: chat.id)?.activity?.text == "second")
  }

  @Test
  func zmxFixtureUsesChatIdentityForAttachAndKill() throws {
    let chat = QuickChat(
      id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
      title: "Scratch",
      backend: .claudeCode)
    let node = LoopNode(
      id: chat.id,
      title: chat.title,
      backend: chat.backend,
      state: .idle,
      createdAt: chat.createdAt)
    let sessionName = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    #expect(sessionName == "graphcode-\(chat.id.uuidString)")
    #expect(SurfaceRef.nodeID(fromZmxSessionName: sessionName) == chat.id)
  }

  @Test
  func launcherFailureIsExplicit() async {
    let backend = CLISessionBackend(
      kind: .claudeCode,
      launch: { _, _ in },
      terminate: { _, _ in },
      sendInput: { _, _, _ in false },
      presence: { _, _ in .unknown },
      usage: { _, _ in nil },
      startResult: { _, _ in .failure(.failed("fixture start failure")) },
      terminateResult: { _, _ in .failure(.failed("fixture terminate failure")) },
      exists: { _, _ in false },
      enumerate: { [] })
    let node = LoopNode(title: "fixture")
    #expect(await backend.startResult(node, nil) == .failure(.failed("fixture start failure")))
    let termination = await backend.terminateResult(node, nil)
    if case .failure(.failed(let message)) = termination {
      #expect(message == "fixture terminate failure")
    } else {
      Issue.record("termination failure was not surfaced")
    }
  }

  @Test
  func aCorruptStoreIsPutAsideAndNeverWrittenOver() throws {
    let directory = URL(fileURLWithPath: "quick-chat-corrupt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let damaged = Data("{not-json".utf8)
    try damaged.write(to: directory.appendingPathComponent("quick-chats.json"))
    let store = QuickChatStore(baseDirectory: directory)
    #expect(throws: QuickChatStoreError.corruptOrUnreadable) {
      try store.loadResult()
    }

    let chat = QuickChat(title: "must not overwrite")
    try store.create(chat)
    #expect(store.load().map(\.id) == [chat.id])
    let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter { $0.hasPrefix("quick-chats.damaged-") }
    #expect(aside.count == 1)
    for name in aside {
      #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == damaged)
    }
    #expect(throws: QuickChatStoreError.corruptOrUnreadable) {
      try store.sessionOwners()
    }
  }

  @Test
  func v1ListQuickChatsReportsCorruptStoreInsteadOfHanging() async throws {
    let directory = URL(fileURLWithPath: "quick-chat-v1-corrupt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("{not-json".utf8).write(to: directory.appendingPathComponent("quick-chats.json"))

    let connection = QuickChatRecordingConnection()
    let registry = ProjectRegistry(
      persistenceDirectory: directory,
      readPresence: nil,
      enumerateQuickChatSessions: { [] })
    await registry.addConnection(id: connection.id, connection: connection)
    await registry.handle(.listQuickChats, connectionID: connection.id)

    let frames = await connection.recordedFrames()
    #expect(frames.count == 1)
    #expect(
      try JSONDecoder().decode(DaemonEvent.self, from: frames[0])
        == .errorOccurred("quick chat store is corrupt or unreadable"))
  }
}

private actor QuickChatRecordingConnection: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .namedPipe("\\\\.\\pipe\\graphcode-quick-chat-test")
  private var frames: [Data] = []

  func receiveFrame() async throws -> Data {
    throw RecordingError.closed
  }

  func sendFrame(_ data: Data) async throws {
    frames.append(data)
  }

  func close() async throws {}

  func recordedFrames() -> [Data] {
    frames
  }

  private enum RecordingError: Error {
    case closed
  }
}
