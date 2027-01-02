import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite(.serialized)
@MainActor
final class LeftSidebarChatTests {
  typealias Bench = LeftSidebarBench

  private let folder = FileManager.default.temporaryDirectory
    .appending(path: "gc-left-chats-\(UUID().uuidString.prefix(8))")
  private lazy var file = QuickChatStore(baseDirectory: folder)
  private let asked = LockIsolated<[UUID]>([])
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  deinit { try? FileManager.default.removeItem(at: folder) }

  private func app(_ chats: [QuickChat]) throws -> TestStoreOf<AppFeature> {
    try file.save(chats)
    var state = AppFeature.State()
    state.quickChats = IdentifiedArray(uniqueElements: chats)
    let app = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: { [file, folder, asked, now] in
      $0.quickChatStore = file
      $0.date = .constant(now)
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.loopHistoryStore = LoopHistoryStore(baseDirectory: folder)
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.orchestratorClient.send = { command in
        if case .openQuickChat(let id) = command { asked.withValue { $0.append(id) } }
      }
    }
    app.exhaustivity = .off
    return app
  }

  private func titles(_ app: TestStoreOf<AppFeature>, pinned: Bool = false) -> [String] {
    let list = ChatList(app.state.quickChats, open: nil, showsAll: true)
    return (pinned ? list.pinned : list.recents).map(\.title)
  }

  // MARK: Names

  @Test(arguments: [
    ("How do I restart launchd?", "How do I restart launchd?"),
    ("\n\n  ## Fix the **build** \nand more", "Fix the build"),
    ("- [ ] `make check` fails", "[ ] make check fails"),
    ("> 1. See [the docs](https://a.b/c) first", "See the docs first"),
    ("```swift\nlet a = 1", "let a = 1"),
    ("snake_case and 2 * 3 * 4 stay", "snake_case and 2 * 3 * 4 stay"),
    (
      "Please compare Postgres, and SQLite for a small desktop app",
      "Please compare Postgres, and SQLite for a small…"
    ),
    (String(repeating: "x", count: 80), String(repeating: "x", count: 47) + "…"),
    ("日本語で説明してください", "日本語で説明してください"),
  ])
  func aNameIsTheFirstLineWithWords(_ message: String, _ name: String) {
    #expect(ChatName.from(message) == name)
  }

  @Test(arguments: ["", " \n ", "---\n***", "👍"])
  func aMessageWithoutWordsNamesNothing(_ message: String) {
    #expect(ChatName.from(message) == nil)
  }

  private func say(_ text: String, in app: TestStoreOf<AppFeature>) async {
    let events: [NodEvent] = [
      .turnStarted(.init(turn: 1, origin: .user)),
      .userMessage(.init(id: "m1", text: text, delivery: .queue)),
    ]
    await app.send(
      .openLoop(
        .nodChat(
          .eventsReceived(
            events.enumerated().map { NodEventRecord(seq: $0 + 1, at: now, event: $1) }))))
  }

  private func openNod(_ chat: QuickChat, _ app: TestStoreOf<AppFeature>) async {
    await app.send(.quickChatTapped(chat.id))
    await app.send(.openLoop(.chatSurfaceAppeared))
    #expect(app.state.openLoop?.nodChat != nil)
  }

  @Test func aNewChatIsNamedByItsFirstMessage() async throws {
    let chat = QuickChat(title: "Chat — Jan 1", backend: .nod, awaitsName: true)
    let app = try app([chat])
    await openNod(chat, app)
    await say("# Names for the next release\nThree of them.", in: app)
    #expect(app.state.quickChats[id: chat.id]?.title == "Names for the next release")
    #expect(app.state.openLoop?.node.title == "Names for the next release")
    #expect(file.load()[0].title == "Names for the next release")
    #expect(file.load()[0].awaitsName == nil)
  }

  @Test func aChatOfTodayKeepsItsNameAndSoDoesOneThatAPersonNamed() async throws {
    let old = QuickChat(title: "Chat — Dec 3", backend: .nod)
    let new = QuickChat(title: "Chat — Jan 1", backend: .nod, awaitsName: true)
    let app = try app([old, new])
    await openNod(old, app)
    await say("Something else", in: app)
    #expect(app.state.quickChats[id: old.id]?.title == "Chat — Dec 3")

    await app.send(.quickChatRenameRequested(new.id))
    await app.send(.quickChatRenameTitleChanged("Mine"))
    await app.send(.quickChatRenameConfirmed)
    await openNod(new, app)
    await say("Something else", in: app)
    #expect(app.state.quickChats[id: new.id]?.title == "Mine")
    #expect(file.load().map(\.title) == ["Chat — Dec 3", "Mine"])
  }

  @Test func aNameGivenInAnotherProgramMeanwhileStays() async throws {
    let chat = QuickChat(title: "Chat — Jan 1", backend: .nod, awaitsName: true)
    let app = try app([chat])
    await openNod(chat, app)
    _ = try file.rename(id: chat.id, title: "From the other one")
    await say("Something else", in: app)
    #expect(file.load()[0].title == "From the other one")
  }

  // MARK: Order

  @Test func theLastUsedIsOnTopAndLookingIsNotUsing() async throws {
    let chats = (0..<3).map {
      QuickChat(
        title: "\($0)", backend: .nod, createdAt: now.addingTimeInterval(-Double($0) * 60 - 60))
    }
    let app = try app(chats)
    await openNod(chats[2], app)
    #expect(titles(app) == ["0", "1", "2"])
    await app.send(.openLoop(.nodChat(.messageSent("Hello"))))
    #expect(titles(app) == ["2", "0", "1"])
    #expect(file.load()[2].lastUsedAt == now)
  }

  @Test func anAnswerIsAUseAndAQuestionNeedsYou() async throws {
    let chats = (0..<2).map {
      QuickChat(
        title: "\($0)", backend: .codex, createdAt: now.addingTimeInterval(-Double($0) * 60 - 60))
    }
    let app = try app(chats)
    #expect(app.state.waitingTabs.isEmpty)
    await app.send(.daemonEvent(.quickChatActivity(id: chats[1].id, activity: Bench.doing(.busy))))
    #expect(titles(app) == ["1", "0"])
    #expect(ChatList(app.state.quickChats, open: nil, showsAll: true).recents[0].isWriting)

    await app.send(
      .daemonEvent(.quickChatActivity(id: chats[0].id, activity: Bench.doing(.awaitingInput))))
    #expect(app.state.attentionItems.map(\.nodeID) == [chats[0].id])
    #expect(app.state.waitingTabs == [.chats])
    await app.send(.reviewAttentionTapped)
    await app.receive(\.attentionItemTapped)
    await app.receive(\.quickChatTapped)
    #expect(app.state.openLoop?.node.id == chats[0].id)
    #expect(app.state.sidebarTab == .chats)
  }

  @Test func loopsAndChatsThatWaitAreCountedTogether() {
    let state = Bench.state()
    #expect(state.waitingTabs == [.chats, .code])
    #expect(state.attentionItems.count == state.waitingChats.count + 2)
    #expect(state.waitingChats.map(\.nodeTitle) == ["Plan for the weekend build"])
  }

  // MARK: Pins

  @Test func chatsArePinnedInThePersonsOrder() async throws {
    let chats = ["a", "b", "c", "d"].map { QuickChat(title: $0, createdAt: now) }
    let app = try app(chats)
    for index in [2, 0, 3] { await app.send(.sidebar(.pinToggled(chats[index].id))) }
    #expect(titles(app, pinned: true) == ["c", "a", "d"])
    #expect(titles(app) == ["b"])

    let order = SidebarReorder.moving(
      chats[3].id, .before, chats[2].id, in: [chats[2].id, chats[0].id, chats[3].id])
    await app.send(.sidebar(.pinsOrdered(order)))
    #expect(titles(app, pinned: true) == ["d", "c", "a"])
    await app.send(.sidebar(.pinToggled(chats[2].id)))
    #expect(titles(app, pinned: true) == ["d", "a"])
    #expect(file.load().map(\.pinnedPlace) == [1, nil, nil, 0])
  }

  @Test func arrowKeysGoThroughThePinnedOnesFirst() {
    let list = ChatList(Bench.state().quickChats, open: nil, showsAll: false)
    #expect(list.items.prefix(3) == [.new, .search, .chat(list.pinned[0].id)])
    #expect(list.items.count == 2 + list.pinned.count + list.recents.count)
  }

  // MARK: Opening one whose session ended

  @Test func aChatThatIsOpenedIsBroughtBackByTheDaemon() async throws {
    let old = QuickChat(
      title: "old", backend: .copilotCLI, createdAt: now, pinnedPlace: 0,
      lastUsedAt: now.addingTimeInterval(-8 * 86400))
    let app = try app([old])
    await app.send(.jumpPaletteRequested)
    await app.send(.jumpQueryChanged("old"))
    #expect(asked.value.isEmpty, "typing starts nothing")
    await app.send(.quickChatTapped(old.id))
    await app.finish()
    #expect(asked.value == [old.id])
    #expect(app.state.openLoop?.waitsForDaemon == true)
  }

  @Test func aNewChatIsStartedByItsPaneAlone() async throws {
    let app = try app([])
    await app.send(.newQuickChatTapped)
    await app.finish()
    #expect(asked.value.isEmpty)
    #expect(app.state.openLoop?.waitsForDaemon == false)
    #expect(file.load()[0].awaitsName == true)
  }

  @Test func aNodChatAsksForItsOwnSession() async throws {
    let old = QuickChat(title: "old", backend: .nod)
    let app = try app([old])
    await openNod(old, app)
    await app.finish()
    #expect(asked.value == [old.id])
  }

  // MARK: The file

  @Test func aChatFromBeforeIsReadAndDatedOnce() throws {
    let id = UUID()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let old =
      #"[{"id":"\#(id.uuidString)","title":"Chat — Dec 3","backend":"claudeCode","createdAt":1}]"#
    try old.write(
      to: folder.appending(path: "quick-chats.json"), atomically: true, encoding: .utf8)
    #expect(file.load()[0].isKeptRunning(at: now))
    try file.noteUseOfUndated(at: now)
    try file.noteUseOfUndated(at: now.addingTimeInterval(86400))
    #expect(file.load()[0].lastUsedAt == now)
    #expect(file.load()[0].title == "Chat — Dec 3")
  }

  @Test(arguments: [(6.0, true), (8.0, false)])
  func sevenDays(_ days: Double, _ isKept: Bool) {
    let chat = QuickChat(title: "", lastUsedAt: now.addingTimeInterval(-days * 86400))
    #expect(chat.isKeptRunning(at: now) == isKept)
  }
}
