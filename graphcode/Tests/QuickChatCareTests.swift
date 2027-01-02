import Foundation
import Testing

@testable import GraphcodeKit

/// The care of the quick chats asks `zmx`, which can take many seconds: nothing a client asks
/// for waits for it, and it ends no session it is not sure of.
@Suite(.serialized)
struct QuickChatCareTests {
  private actor Chats {
    private(set) var started: [UUID] = []
    private(set) var ended: [UUID] = []
    private(set) var rounds = 0
    private(set) var said: [String] = []

    func note(_ prompt: String?) { prompt.map { said.append($0) } }
    private var isHeld: Bool
    private var endsAreHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let live: [UUID]

    init(held: Bool = false, live: [UUID] = []) {
      isHeld = held
      self.live = live
    }

    func release() {
      isHeld = false
      for one in waiting { one.resume() }
      waiting = []
    }

    private func pass() async {
      if isHeld { await withCheckedContinuation { waiting.append($0) } }
    }

    func start(_ id: UUID) async {
      started.append(id)
      await pass()
    }

    func end(_ id: UUID) async {
      ended.append(id)
      while endsAreHeld { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func holdEnds(_ held: Bool) { endsAreHeld = held }

    func enumerate() async -> [UUID] {
      rounds += 1
      await pass()
      return live
    }
  }

  private final class Client: DaemonConnection, @unchecked Sendable {
    let id = UUID()
    let endpoint = DaemonEndpoint.unixSocket(URL(fileURLWithPath: ""))
    private let lock = NSLock()
    private var frames: [Data] = []

    func receiveFrame() async throws -> Data { throw FramedMessageIO.IOError.connectionClosed }
    func sendFrame(_ data: Data) async throws { lock.withLock { frames.append(data) } }
    func close() async throws {}

    var text: String {
      lock.withLock { frames.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") }
    }
  }

  private func withRegistry(
    _ chats: Chats, saved: [QuickChat],
    presence: (@Sendable (LoopNode, String?) async -> PresenceReading)? = nil,
    _ body: (ProjectRegistry, QuickChatStore, URL) async throws -> Void
  ) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-chat-care-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = QuickChatStore(baseDirectory: folder)
    try store.save(saved)
    let registry = ProjectRegistry(
      persistenceDirectory: folder, ensureSession: { _, _ in }, restoreRebootedSessions: nil,
      terminateSession: { _, _ in }, restartSession: nil, evaluatePredicate: { _ in false },
      checkPredicate: nil, deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil,
      readUsage: nil, readGoalVerdict: nil, readActivity: nil, readSummary: nil,
      readSessionTitle: nil, readCurrentSessionTitle: nil, readPresence: presence,
      sessionAlive: nil,
      sessionLiveness: nil, composeBoard: nil,
      startQuickChat: { node, _ in
        await chats.note(node.sessionPrompt)
        await chats.start(node.id)
        return .success(.started)
      },
      terminateQuickChat: { node, _ in
        await chats.end(node.id)
        return .success(())
      },
      quickChatExists: { _, _ in false }, enumerateQuickChatSessions: { await chats.enumerate() },
      releaseRemoteHost: nil, admitRemoteHost: nil)
    try await body(registry, store, folder)
    await chats.release()
  }

  private func until(_ condition: () async -> Bool) async throws {
    for _ in 0..<500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("not within 5 s")
  }

  /// Lets the held care go after 3 s, as a slow `zmx ls` does: a connection that waits is late
  /// and not stuck.
  private func seconds(_ chats: Chats, _ work: () async -> Void) async -> Double {
    let slow = Task {
      try? await Task.sleep(for: .seconds(3))
      await chats.release()
    }
    let clock = ContinuousClock()
    let took = await clock.measure { await work() }
    slow.cancel()
    return took / .seconds(1)
  }

  @Test func aClientHasItsAnswerAndItsChatsWhileTheCareIsStillAtWork() async throws {
    let chats = Chats(held: true)
    let saved = [QuickChat(title: "First words"), QuickChat(title: "Second words")]
    try await withRegistry(chats, saved: saved) { registry, _, _ in
      let client = Client()
      let took = await seconds(chats) {
        await registry.addConnection(id: client.id, connection: client)
        await registry.handle(.listQuickChats, connectionID: client.id)
      }
      #expect(took < 2)
      #expect(client.text.contains("First words") && client.text.contains("Second words"))
      await chats.release()
      try await until { await chats.rounds == 1 }
      #expect(await chats.started == saved.map(\.id))
      #expect(await chats.said.isEmpty, "the agent would answer what nobody asked")
    }
  }

  /// A session is only ended as nobody's when it is certain whose the others are.
  @Test(arguments: [
    (#"[{"id":"%@","title":"From a newer version","backend":"someNewAgent","createdAt":1}]"#, 0),
    (#"[{"id":"%@","title":"cut off","#, 0), ("[]", 1),
  ])
  func aSessionWhoseChatCannotBeReadIsNotEnded(_ file: String, _ ends: Int) async throws {
    let owner = UUID()
    let chats = Chats(live: [owner])
    try await withRegistry(chats, saved: []) { registry, _, folder in
      try file.replacingOccurrences(of: "%@", with: owner.uuidString)
        .write(to: folder.appending(path: "quick-chats.json"), atomically: true, encoding: .utf8)
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      if ends > 0 {
        try await until { await chats.ended == [owner] }
      } else {
        try await Task.sleep(for: .milliseconds(300))
        #expect(await chats.ended.isEmpty)
      }
    }
  }

  @Test func manyConnectionsCauseOneRound() async throws {
    let chats = Chats(held: true)
    try await withRegistry(chats, saved: []) { registry, _, _ in
      func connect() async {
        for _ in 0..<5 {
          let client = Client()
          await registry.addConnection(id: client.id, connection: client)
          await registry.removeConnection(client.id)
        }
      }
      let took = await seconds(chats) { await connect() }
      #expect(took < 2)
      try await until { await chats.rounds == 1 }
      await chats.release()
      try await Task.sleep(for: .milliseconds(100))
      await connect()
      try await Task.sleep(for: .milliseconds(100))
      #expect(await chats.rounds == 1)
    }
  }

  @Test func theCareIsDueAgainAfterFiveMinutes() {
    let now = ContinuousClock.now
    #expect(ProjectRegistry.isQuickChatCareDue(last: nil, now: now))
    #expect(!ProjectRegistry.isQuickChatCareDue(last: now - .seconds(299), now: now))
    #expect(ProjectRegistry.isQuickChatCareDue(last: now - .seconds(300), now: now))
  }

  @Test func aChatDeletedDuringTheCareIsNotStartedAgain() async throws {
    let chats = Chats(held: true)
    let saved = [QuickChat(title: "at work"), QuickChat(title: "still to come")]
    try await withRegistry(chats, saved: saved) { registry, store, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.started == [saved[0].id] }
      await registry.handle(.deleteQuickChat(id: saved[1].id), connectionID: client.id)
      let first = Task {
        await registry.handle(.deleteQuickChat(id: saved[0].id), connectionID: client.id)
      }
      try await Task.sleep(for: .milliseconds(200))
      #expect(await chats.ended == [saved[1].id])
      await chats.release()
      await first.value
      try await until { await chats.rounds == 1 }
      #expect(await chats.started == [saved[0].id])
      #expect(await chats.ended == [saved[1].id, saved[0].id])
      #expect(store.load().isEmpty)
    }
  }

  @Test func aChatWhoseDeletionIsUnderWayIsNotStarted() async throws {
    let chats = Chats(held: true)
    let saved = [QuickChat(title: "at work"), QuickChat(title: "being deleted")]
    try await withRegistry(chats, saved: saved) { registry, store, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.started == [saved[0].id] }
      await chats.holdEnds(true)
      let deletion = Task {
        await registry.handle(.deleteQuickChat(id: saved[1].id), connectionID: client.id)
      }
      try await until { await chats.ended == [saved[1].id] }
      await chats.release()
      try await until { await chats.rounds == 1 }
      await chats.holdEnds(false)
      await deletion.value
      #expect(await chats.started == [saved[0].id])
      #expect(store.load().map(\.id) == [saved[0].id])
    }
  }

  @Test func aChatOpenedWhileTheCareStartsItWaitsForThatStart() async throws {
    let chats = Chats(held: true)
    let chat = QuickChat(title: "opened at once")
    try await withRegistry(chats, saved: [chat]) { registry, _, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.started == [chat.id] }
      let opening = Task {
        await registry.handle(.openQuickChat(id: chat.id), connectionID: client.id)
      }
      try await Task.sleep(for: .milliseconds(200))
      #expect(await chats.started == [chat.id])
      await chats.release()
      await opening.value
      #expect(await chats.started == [chat.id, chat.id])
      #expect(client.text.contains("opened at once"))
    }
  }

  @Test func onlyASessionNoChatOwnsIsEnded() async throws {
    let lost = UUID()
    let new = QuickChat(title: "made during the care")
    let chats = Chats(held: true, live: [new.id, lost])
    try await withRegistry(chats, saved: []) { registry, store, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.rounds == 1 }
      try store.create(new)
      await chats.release()
      try await until { await chats.ended == [lost] }
      try await Task.sleep(for: .milliseconds(100))
      #expect(await chats.ended == [lost])
    }
  }

  @Test func aListOfChatsThatCannotBeReadEndsNothing() async throws {
    let chats = Chats(held: true, live: [UUID()])
    try await withRegistry(chats, saved: []) { registry, _, folder in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.rounds == 1 }
      try Data("{".utf8).write(to: folder.appendingPathComponent("quick-chats.json"))
      await chats.release()
      try await Task.sleep(for: .milliseconds(200))
      #expect(await chats.ended.isEmpty)
    }
  }

  @Test func onlyTheNoteOfASessionThatIsGoneIsForgotten() async {
    let ids = (0..<5).map { _ in UUID() }
    let names = ids.map { SurfaceRef(id: $0, launchesClaudeCode: true).zmxSessionName }
    let output = """
      name=\(names[0])\tpid=1\tclients=0
      name=\(names[1])\tpid=2\tclients=0\tended=5\texit_code=0
      name=\(names[2])\terr=Timeout\tstatus=unreachable
      name=\(names[3])\terr=ConnectionRefused\tstatus=cleaning up
      """
    var forgotten: [UUID] = []
    let live = await ZmxSessionLauncher.liveSessions(
      among: ids, forget: { forgotten.append($0) },
      listing: { ZmxSessionLauncher.ZmxResult(status: 0, output: output) })
    #expect(live == [ids[0]])
    #expect(forgotten == [ids[3], ids[4]])
  }

  @Test func aListingThatFailedForgetsNothingAndNoNoteAsksForNone() async {
    for failed in [nil, ZmxSessionLauncher.ZmxResult(status: 1, output: "")] {
      let live = await ZmxSessionLauncher.liveSessions(
        among: [UUID()], forget: { _ in Issue.record("forgotten") }, listing: { failed })
      #expect(live.isEmpty)
    }
    let none = await ZmxSessionLauncher.liveSessions(
      among: [], forget: { _ in },
      listing: {
        Issue.record("asked")
        return nil
      })
    #expect(none.isEmpty)
  }

  /// A chat that nobody used for a week is only not started again. Its session is not ended.
  @Test func onlyChatsUsedInTheLastSevenDaysAreStartedAgain() async throws {
    func chat(_ title: String, days: Double?, pinned: Int? = nil) -> QuickChat {
      QuickChat(
        title: title, pinnedPlace: pinned,
        lastUsedAt: days.map { Date().addingTimeInterval(-$0 * 86400) })
    }
    let saved = [
      chat("six days", days: 6), chat("eight days", days: 8), chat("no date yet", days: nil),
      chat("eight days and pinned", days: 8, pinned: 0),
    ]
    let chats = Chats(live: saved.map(\.id))
    try await withRegistry(chats, saved: saved) { registry, store, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      try await until { await chats.rounds == 1 }
      #expect(await chats.started == [saved[0].id, saved[2].id])
      #expect(store.load().allSatisfy { $0.lastUsedAt != nil })

      await registry.handle(.openQuickChat(id: saved[1].id), connectionID: client.id)
      #expect(await chats.started.last == saved[1].id)
      #expect(await chats.ended.isEmpty)
    }
  }

  @Test func whatAChatDoesIsToldWhenItChanges() async throws {
    let now = LockedPresence()
    let chat = QuickChat(title: "asks", lastUsedAt: Date().addingTimeInterval(-3 * 86400))
    let presence: @Sendable (LoopNode, String?) async -> PresenceReading = { _, _ in now.reading }
    try await withRegistry(Chats(), saved: [chat], presence: presence) {
      registry, store, _ in
      let client = Client()
      await registry.addConnection(id: client.id, connection: client)
      func told() -> Int { client.text.components(separatedBy: "quickChatActivity").count - 1 }
      await registry.readQuickChats()
      #expect(told() == 1)
      await registry.readQuickChats()
      #expect(told() == 1, "the same is not told twice")
      #expect(store.load()[0].lastUsedAt == chat.lastUsedAt, "being looked at is no use")

      now.set(.busy)
      await registry.readQuickChats()
      #expect(told() == 2)
      let used = try #require(store.load()[0].lastUsedAt)
      #expect(used > Date().addingTimeInterval(-60))
      now.set(.awaitingInput)
      await registry.readQuickChats()
      #expect(store.load()[0].activity?.presence?.presence == .awaitingInput)
      now.set(.unknown)
      await registry.readQuickChats()
      #expect(told() == 3, "a session that gave no answer changes nothing")
    }
  }

  private final class LockedPresence: @unchecked Sendable {
    private let lock = NSLock()
    private var presence = Presence.idle
    func set(_ next: Presence) { lock.withLock { presence = next } }
    var reading: PresenceReading {
      lock.withLock { PresenceReading(presence: presence, confidence: .reported) }
    }
  }
}
