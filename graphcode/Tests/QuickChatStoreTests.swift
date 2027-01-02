import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The app and the daemon write the same list of chats, and none of them may lose one.
@Suite(.serialized)
final class QuickChatStoreTests {
  private let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("gc-chats-\(UUID().uuidString.prefix(8))", isDirectory: true)
  private let store: QuickChatStore

  init() { store = QuickChatStore(baseDirectory: folder) }

  deinit { try? FileManager.default.removeItem(at: folder) }

  private var file: URL { folder.appendingPathComponent("quick-chats.json") }

  private func damaged() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path)
      .filter { $0.hasPrefix("quick-chats.damaged-") }
  }

  @MainActor
  private func app(_ chats: [QuickChat]) -> TestStoreOf<AppFeature> {
    var state = AppFeature.State()
    state.quickChats = IdentifiedArray(uniqueElements: chats)
    let app = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.quickChatStore = store
      $0.continuousClock = ImmediateClock()
      $0.orchestratorClient.send = { _ in }
      $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.loopHistoryStore = LoopHistoryStore(baseDirectory: folder)
    }
    app.exhaustivity = .off
    return app
  }

  @Test @MainActor func theAppKeepsWhatAnotherProgramAdded() async throws {
    let mine = QuickChat(title: "Mine")
    try store.create(mine)
    let app = app([mine])
    let theirs = QuickChat(title: "From another program")
    try store.create(theirs)

    await app.send(.newChat(.textChanged("Hello you")))
    await app.send(.newChat(.sendTapped))
    await app.send(.quickChatRenameRequested(mine.id))
    await app.send(.quickChatRenameTitleChanged("Mine, renamed"))
    await app.send(.quickChatRenameConfirmed)
    #expect(store.load().map(\.title).prefix(2) == ["Mine, renamed", "From another program"])
    #expect(store.load().count == 3)

    await app.send(.quickChatDeleteRequested(mine.id))
    await app.send(.quickChatDeleteConfirmed)
    #expect(store.load().count == 2)
    #expect(store.load().contains { $0.id == theirs.id })
  }

  @Test func manyWritersAtOnceLoseNothing() async throws {
    let old = QuickChat(title: "Old")
    try store.create(old)
    let folder = folder
    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 0..<40 {
        group.addTask {
          let store = QuickChatStore(baseDirectory: folder)
          try store.create(QuickChat(title: "\(index)"))
          _ = try store.updateActivity(
            id: old.id, activity: QuickChatActivity(sequence: UInt64(index)))
        }
      }
      try await group.waitForAll()
    }
    #expect(store.load().count == 41)
  }

  @Test @MainActor func aListHeldByAnotherProgramIsNotWaitedForWithoutEnd() async throws {
    let chat = QuickChat(title: "Kept")
    try store.create(chat)
    let lock = open(folder.appendingPathComponent("quick-chats.lock").path, O_RDWR)
    try #require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
    defer { close(lock) }
    let app = app([chat])
    let clock = ContinuousClock()
    let took = await clock.measure {
      await app.send(.quickChatDeleteRequested(chat.id))
      await app.send(.quickChatDeleteConfirmed)
    }
    #expect(took < .seconds(3))
    #expect(app.state.quickChats[id: chat.id] != nil, "a chat that is still saved is still shown")
    #expect(app.state.welcome.errorMessage == "The chat could not be deleted.")
    await app.send(.newChat(.textChanged("Hello you")))
    await app.send(.newChat(.sendTapped))
    #expect(app.state.openLoop == nil)
    #expect(store.load() == [chat])
  }

  @Test @MainActor func aDamagedFileIsPutAsideAndNotWrittenOver() async throws {
    let words = #"[{"id":"cut off"#
    try words.write(to: file, atomically: true, encoding: .utf8)
    #expect(throws: QuickChatStoreError.corruptOrUnreadable) {
      try self.store.rename(id: UUID(), title: "x")
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == words)

    let known = QuickChat(title: "Still in the app")
    let app = app([known])
    await app.send(.newChat(.textChanged("Hello you")))
    await app.send(.newChat(.sendTapped))
    #expect(store.load().count == 2)
    #expect(store.load().first == known)
    let aside = try #require(try damaged().first)
    #expect(
      try String(contentsOf: folder.appendingPathComponent(aside), encoding: .utf8) == words)
    #expect(throws: QuickChatStoreError.corruptOrUnreadable) { try self.store.sessionOwners() }
    #expect(OrphanedSessionReaper.liveSessionIDs(workspaceDirectories: [folder]) == nil)
  }

  @Test func whatANewerVersionWroteStays() throws {
    let chat = QuickChat(title: "Known")
    let unknown = UUID()
    let words = """
      [{"id":"\(chat.id)","title":"Known","backend":"claudeCode","createdAt":5,"pinnedAt":7.5},
       {"id":"\(unknown)","title":"Other","backend":"someNewAgent","createdAt":6}]
      """
    try words.write(to: file, atomically: true, encoding: .utf8)
    #expect(store.load().map(\.title) == ["Known"])
    #expect(try store.sessionOwners() == [chat.id, unknown])
    #expect(
      OrphanedSessionReaper.liveSessionIDs(workspaceDirectories: [folder]) == [chat.id, unknown])

    #expect(try store.rename(id: chat.id, title: "Renamed")?.title == "Renamed")
    try store.create(QuickChat(title: "Third"))
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.contains("someNewAgent") && text.contains("7.5") && text.contains("Renamed"))
    #expect(try damaged().isEmpty)
  }

  @Test func theFileReadsAsBefore() throws {
    let chat = QuickChat(
      title: "Zoë \"quoted\" 🙂", backend: .codex,
      activity: QuickChatActivity(sequence: .max, text: "a\nb"))
    try store.create(chat)
    let plain = try JSONDecoder().decode([QuickChat].self, from: Data(contentsOf: file))
    #expect(plain == [chat])
    #expect(store.load() == [chat])
  }

  @Test func anEmptySessionOnlyTakesThePlaceOfNoConversation() {
    let failure = LaunchFailure(
      executable: "claude", backend: .claudeCode, reason: "ended", keepsConversation: true)
    #expect(ZmxSessionLauncher.resumed(.nothingToResume, isAlive: false) == nil)
    for outcome in [
      ZmxSessionLauncher.StartOutcome.settled, .notStarted, .directoryMissing, .failing(failure),
    ] {
      #expect(ZmxSessionLauncher.resumed(outcome, isAlive: true) == .success(.started))
      guard case .failure = ZmxSessionLauncher.resumed(outcome, isAlive: false) else {
        Issue.record("\(outcome) would start an empty chat")
        continue
      }
    }
  }

  @Test(arguments: [CLISessionBackendKind.claudeCode, .copilotCLI, .codex, .antigravity])
  func aChatWithoutAConversationOpensWithNothingSaid(_ agent: CLISessionBackendKind) throws {
    let node = LoopNode(title: "Chat", loopType: .sketch, backend: agent)
    #expect(node.sessionPrompt == nil)
    let quiet = try #require(ZmxSessionLauncher.quietArguments(forNode: node, resuming: nil))
    let resumed = try #require(
      ZmxSessionLauncher.resumeArguments(forNode: node, sessionID: "an-id"))
    #expect(!quiet.joined(separator: " ").contains("an-id"))
    #expect(resumed.joined(separator: " ").contains("an-id"))
    #expect(!(quiet + resumed).contains { $0.contains("Work in turns") })
  }
}
