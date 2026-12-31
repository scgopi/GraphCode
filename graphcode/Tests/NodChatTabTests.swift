import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodChatTabTests {
  private final class Calls: Sendable {
    let started = LockIsolated<[SideChatLaunch]>([])
    let stopped = LockIsolated<[UUID]>([])
    let finishing = LockIsolated<Set<UUID>>([])
    let running = LockIsolated<Set<UUID>>([])
    let discarded = LockIsolated<[UUID]>([])
    let killed = LockIsolated<[UUID]>([])
    let retired = LockIsolated<[UUID]>([])
    let typed = LockIsolated<[UUID]>([])
    let sent = LockIsolated<[NodCommand]>([])
  }

  private static let now = Date(timeIntervalSince1970: 1_780_000_000)

  private let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("chat-tab-\(UUID())", isDirectory: true)

  private func store(
    backend: CLISessionBackendKind = .nod, node: LoopNode? = nil, layout: TerminalLayout? = nil,
    projectPath: String = "/tmp/billing", calls: Calls = Calls(),
    configure: (inout LoopWorkspaceFeature.State) -> Void = { _ in }
  ) -> TestStoreOf<LoopWorkspaceFeature> {
    let node =
      node
      ?? LoopNode(title: "Billing", loopType: .turnBased, checkDescription: "", backend: backend)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: layout ?? .defaultLayout(forNode: node.id), projectPath: projectPath,
      projectName: "billing")
    var chat = NodChatFeature.State(
      nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Billing",
      loopType: .turnBased)
    chat.transcript = NodLog.monetization.transcript
    state.nodChat = chat
    configure(&state)
    let store = TestStore(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: directory)
      $0.terminalSurfaceClient = TerminalSurfaceClient(
        retire: { ids in calls.retired.withValue { $0 += ids } }, retireAll: {},
        killSessions: { ids, _ in calls.killed.withValue { $0 += ids } },
        typeText: { id, _ in calls.typed.withValue { $0.append(id) } })
      $0.sideChatClient = SideChatClient(
        start: { launch in calls.started.withValue { $0.append(launch) } },
        stop: { ids in calls.stopped.withValue { $0 += ids } },
        finish: { ids in calls.finishing.withValue { $0.formUnion(ids) } },
        isRunning: { calls.running.value.contains($0) },
        waitForEnd: { _ in try? await Task.sleep(for: .seconds(3600)) },
        discard: { id in calls.discarded.withValue { $0.append(id) } })
      $0.nodClient = NodClient(
        events: { _ in AsyncStream { $0.finish() } },
        send: { _, command in calls.sent.withValue { $0.append(command) } })
      $0.continuousClock = ImmediateClock()
      $0.date.now = Self.now
      $0.orchestratorClient.send = { _ in }
    }
    store.exhaustivity = .off
    return store
  }

  private func commandT(_ store: TestStoreOf<LoopWorkspaceFeature>) async throws -> TabLayout {
    let before = store.state.layout.tabs.count
    await store.send(.newTabButtonTapped)
    #expect(store.state.layout.tabs.count == before + 1)
    let tab = try #require(store.state.layout.tabs.last)
    #expect(store.state.layout.selectedTabID == tab.id)
    #expect(!store.state.isSideFocused)
    return tab
  }

  private func chatTab(_ store: TestStoreOf<LoopWorkspaceFeature>) async throws -> UUID {
    let tab = try await commandT(store)
    let chat = try #require(tab.chat)
    await store.send(.side(.chatAppeared(chat.id)))
    return chat.id
  }

  private func log(_ question: String, ended: Bool) -> NodLog {
    var log = NodLog(startingAt: Self.now)
    log.session()
    log.user(question, id: "s1")
    log.turn(1)
    log.say("Because", turn: 1, id: "a1", final: ended)
    if ended { log.endTurn(1) }
    return log
  }

  private func say(
    _ log: NodLog, in id: UUID, _ store: TestStoreOf<LoopWorkspaceFeature>
  ) async {
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
  }

  // MARK: What ⌘T opens

  @Test
  func inTheMainChatItOpensAChat() async throws {
    let store = store()
    let focus = store.state.chatFocusRequests
    #expect(store.state.newTabTitle == "New Chat")
    let tab = try await commandT(store)
    #expect(tab.chat?.kind == .chat)
    #expect(store.state.selectedChatTab?.id == tab.id)
    #expect(store.state.chatFocusRequests > focus)
    #expect(store.state.layout.side == SidePanel(), "it is no side chat of the main one")
  }

  @Test
  func inASideChatItOpensAChatAndLeavesTheSideChatOpen() async throws {
    let store = store()
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    let side = try #require(store.state.splitChat?.id)
    #expect(store.state.newTabTitle == "New Chat")
    #expect(try await commandT(store).chat != nil)
    #expect(store.state.layout.side.splitChat?.id == side)
  }

  @Test
  func inASideChatOfThePanelItOpensAChatAndPutsThePanelAway() async throws {
    let store = store()
    await store.send(.side(.opened(.browser)))
    await store.send(.side(.opened(.chat)))
    #expect(store.state.newTabTitle == "New Chat")
    #expect(try await commandT(store).chat != nil)
    #expect(!store.state.layout.side.isVisible)
    #expect(store.state.layout.side.tabs.map(\.kind) == [.browser, .chat])
  }

  @Test
  func inAChatTabItOpensAnother() async throws {
    let store = store()
    let first = try await chatTab(store)
    #expect(store.state.newTabTitle == "New Chat")
    let second = try await commandT(store)
    #expect(second.chat != nil)
    #expect(second.id != first)
    #expect(store.state.layout.chatTabs.map(\.id) == [first, second.id])
  }

  @Test
  func inAShellTabItOpensAShell() async throws {
    let store = store()
    await store.send(.newTerminalTabTapped)
    #expect(store.state.newTabTitle == "New Terminal")
    let tab = try await commandT(store)
    #expect(tab.chat == nil)
    #expect(!tab.primary.launchesClaudeCode)
  }

  @Test(arguments: [SidePanelTab.Kind.browser, .diff, .files, .loop])
  func inTheRestOfThePanelItOpensAChat(_ kind: SidePanelTab.Kind) async throws {
    let store = store()
    await store.send(.newTerminalTabTapped)
    await store.send(.side(.opened(kind)))
    #expect(store.state.newTabTitle == "New Chat")
    #expect(try await commandT(store).chat != nil)
  }

  @Test
  func inThePanelsTerminalItOpensAShell() async throws {
    let store = store()
    await store.send(.side(.opened(.terminal)))
    #expect(store.state.newTabTitle == "New Terminal")
    #expect(try await commandT(store).chat == nil)
    #expect(store.state.layout.side.isVisible)
  }

  @Test
  func thePanelComesBackWithTheMainChat() async throws {
    let store = store()
    let main = store.state.layout.tabs[0].id
    await store.send(.side(.opened(.browser)))
    _ = try await chatTab(store)
    let second = try await chatTab(store)
    #expect(!store.state.layout.side.isVisible)
    await store.send(.tabSelected(main))
    #expect(store.state.layout.side.isVisible)
    #expect(!store.state.isSideFocused)

    await store.send(.side(.toggled))
    await store.send(.tabSelected(second))
    await store.send(.tabSelected(main))
    #expect(!store.state.layout.side.isVisible, "the person put it away")
  }

  @Test
  func aPanelOpenedAndClosedInTheChatTabStaysClosed() async throws {
    let store = store()
    await store.send(.side(.opened(.browser)))
    _ = try await chatTab(store)
    await store.send(.side(.toggled))
    #expect(store.state.layout.side.isVisible)
    await store.send(.side(.toggled))
    await store.send(.tabSelected(store.state.layout.tabs[0].id))
    #expect(!store.state.layout.side.isVisible)
  }

  @Test
  func commandDFromAChatTabUsesThePanelThatWaits() async throws {
    let store = store()
    await store.send(.side(.opened(.browser)))
    _ = try await chatTab(store)
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    #expect(store.state.isChatTabSelected)
    #expect(store.state.layout.side.isVisible)
    #expect(store.state.layout.side.splitChat == nil)
    #expect(store.state.focusedSideTab?.kind == .chat)
  }

  @Test
  func aSavedChatStartsNothingOnceItsProjectRunsElsewhere() async {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let chat = SidePanelTab(kind: .chat, title: "Why cents?")
    layout.tabs.append(TabLayout(chat: chat))
    let calls = Calls()
    calls.running.setValue([chat.id])
    let store = store(layout: layout, projectPath: "ssh://me@box/srv/billing", calls: calls)
    await store.send(.chatSurfaceAppeared)
    #expect(store.state.sideChats.isEmpty)
    await store.send(.tabSelected(chat.id))
    await store.send(.side(.chatAppeared(chat.id)))
    await store.finish()
    #expect(calls.started.value.isEmpty)
    #expect(store.state.layout.chatTabs == [chat])
    #expect(store.state.newTabTitle == "New Tab")
  }

  @Test
  func anOpenChatStartsNothingOnceItsProjectRunsElsewhere() async {
    let id = UUID()
    let calls = Calls()
    let store = store(projectPath: "ssh://me@box/srv/billing", calls: calls) {
      $0.layout.tabs.append(TabLayout(chat: SidePanelTab(id: id, kind: .chat)))
      $0.sideChats = [NodChatFeature.State(nodeID: id, loopTitle: "x", loopType: .turnBased)]
    }
    await store.send(.sideChats(.element(id: id, action: .delegate(.runtimeNeeded))))
    await store.finish()
    #expect(calls.started.value.isEmpty)
  }

  @Test(arguments: [CLISessionBackendKind.claudeCode, .copilotCLI, .codex])
  func aTerminalLoopIsAsItWas(_ backend: CLISessionBackendKind) async throws {
    let store = store(backend: backend)
    #expect(store.state.newTabTitle == "New Tab")
    #expect(try await commandT(store).chat == nil)
    await store.send(.newChatTabTapped)
    #expect(store.state.layout.chatTabs.isEmpty)
  }

  @Test
  func onAnotherMachineItOpensAShell() async throws {
    let store = store(projectPath: "ssh://me@box/srv/billing")
    #expect(store.state.nodRefusal != nil)
    #expect(store.state.newTabTitle == "New Tab")
    #expect(try await commandT(store).chat == nil)
  }

  @Test
  func theButtonOpensEitherFromAnywhere() async {
    let store = store()
    await store.send(.newTerminalTabTapped)
    #expect(store.state.layout.tabs.last?.chat == nil)
    await store.send(.newChatTabTapped)
    #expect(store.state.layout.tabs.last?.chat != nil)
    await store.send(.newTerminalTabTapped)
    #expect(store.state.layout.tabs.last?.chat == nil)
  }

  // MARK: The chat itself

  @Test
  func itStartsEmptyWithTheLoopsFolderAndTheMainChatsModel() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    await store.finish()
    let launch = try #require(calls.started.value.first)
    let main = try #require(store.state.nodChat)
    #expect(main.transcript.session?.conversationID != nil)
    #expect(launch.id == id)
    #expect(launch.parentID == store.state.node.id)
    #expect(launch.workingDirectory == "/tmp/billing")
    #expect(launch.conversationID == nil)
    #expect(launch.history.isEmpty)
    #expect(launch.engine == main.engine)
    #expect(launch.model == main.model)
    #expect(store.state.sideChats[id: id]?.isBesideMainChat == false)
    #expect(store.state.sideChats[id: id]?.editPolicy == main.editPolicy)
  }

  @Test
  func itsTabSaysWhichChatItIsAndWhetherItWaits() async throws {
    let store = store()
    let first = try await chatTab(store)
    let second = try await chatTab(store)
    func title(_ id: UUID) -> String? {
      store.state.layout.tabs[id: id]?.chat.map(store.state.chatTabTitle)
    }
    func state(_ id: UUID) -> LoopState? {
      store.state.layout.tabs[id: id]?.chat.flatMap(store.state.chatTabState)
    }
    #expect(title(first) == "New chat")
    #expect(title(second) == "New chat 2")
    #expect(state(first) == nil)

    var log = log("Why cents?", ended: false)
    await say(log, in: first, store)
    #expect(title(first) == "Why cents?")
    #expect(title(second) == "New chat")
    #expect(state(first) == .running)
    #expect(state(second) == nil)
    #expect(store.state.layout.tabs[id: first]?.chat?.title == "Why cents?")

    log.ask("ask1", subject: "git push", reason: "It leaves this Mac")
    await say(log, in: first, store)
    #expect(state(first) == .awaitingInput)
  }

}

extension NodChatTabTests {
  // MARK: Closing

  private func commandW(_ store: TestStoreOf<LoopWorkspaceFeature>) async throws {
    #expect(store.state.focusedSideTab == nil)
    let focused = try #require(store.state.layout.focusedSurface)
    await store.send(
      .paneClosed(tabID: store.state.layout.selectedTabID, surfaceID: focused.id))
    await store.receive(\.tabClosed)
  }

  @Test
  func anUnusedOneIsForgotten() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    let focus = store.state.chatFocusRequests
    try await commandW(store)
    #expect(calls.discarded.value == [id])
    #expect(store.state.layout.side.closedChats.isEmpty)
    #expect(store.state.sideChats.isEmpty)
    #expect(store.state.isChatTabSelected)
    #expect(store.state.chatFocusRequests > focus)
  }

  @Test
  func oneAtRestIsKeptAndTheLoopGoesOn() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    await say(log("Why cents?", ended: true), in: id, store)
    try await commandW(store)
    #expect(calls.stopped.value == [id])
    #expect(calls.killed.value.isEmpty)
    #expect(calls.retired.value.isEmpty)
    #expect(store.state.nodChat != nil)
    let mark = try #require(store.state.sideMarks.first)
    #expect(mark.id == id)
    #expect(mark.state == nil)
    #expect(store.state.layout.side.closedChats.map(\.title) == ["Why cents?"])

    await store.send(.side(.closedChatOpened(id)))
    #expect(store.state.splitChat?.id == id)
    await store.send(.side(.chatAppeared(id)))
    await store.finish()
    #expect(calls.started.value.last?.conversationID == nil, "it still knows nothing of main")
  }

  @Test
  func oneAtWorkGoesOnAndSaysWhenItNeedsAnAnswer() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    var log = log("Why cents?", ended: false)
    await say(log, in: id, store)
    try await commandW(store)
    #expect(calls.stopped.value.isEmpty)
    #expect(calls.finishing.value == [id])
    #expect(store.state.sideMarks.first?.state == .working)

    log.ask("ask1", subject: "git push", reason: "It leaves this Mac")
    await say(log, in: id, store)
    #expect(store.state.sideMarks.first?.state == .needsYou)
    await store.skipInFlightEffects()
  }

  @Test
  func oneWithAnOpenQuestionIsKeptWithIt() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    var log = log("Why cents?", ended: false)
    log.ask("ask1", subject: "git push", reason: "It leaves this Mac")
    await say(log, in: id, store)
    try await commandW(store)
    #expect(calls.stopped.value.isEmpty)
    #expect(store.state.sideMarks.first?.state == .needsYou)
    await store.send(.side(.closedChatOpened(id)))
    #expect(store.state.sideChats[id: id]?.transcript.openCard != nil)
    await store.skipInFlightEffects()
  }

  @Test
  func theLastTabStillAsks() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let main = store.state.layout.tabs[0].id
    let id = try await chatTab(store)
    await store.send(.tabClosed(main))
    #expect(calls.killed.value.isEmpty)
    #expect(store.state.layout.selectedTabID == id)
    try await commandW(store)
    await store.receive(\.lastTabClosed)
    #expect(store.state.layout.chatTabs.map(\.id) == [id])
    #expect(calls.discarded.value.isEmpty)
  }

  @Test
  func theLoopsEndIsTheirEnd() {
    let calls = Calls()
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let chat = SidePanelTab(kind: .chat)
    layout.tabs.append(TabLayout(chat: chat))
    withDependencies {
      $0.sideChatClient = SideChatClient(
        start: { _ in }, stop: { ids in calls.stopped.withValue { $0 += ids } },
        finish: { _ in }, isRunning: { _ in false }, discard: { _ in })
      $0.sideBrowserClient = SideBrowserClient { _ in }
    } operation: {
      AppFeature().endSidePanel(layout)
    }
    #expect(calls.stopped.value == [chat.id])
  }

  // MARK: After a restart

  @Test
  func afterARestartItIsBackAndStartsOnlyWhenLookedAt() async throws {
    let before = store()
    let node = before.state.node
    let used = try await chatTab(before)
    await say(log("Why cents?", ended: true), in: used, before)
    let unused = try await chatTab(before)
    await before.send(.tabSelected(used))

    let saved = TerminalLayoutStore(baseDirectory: directory).load(forNode: node.id)
    #expect(saved == before.state.layout)
    let calls = Calls()
    let after = store(
      node: node, layout: .opening(forNode: node.id, saved: saved), calls: calls)
    await after.send(.chatSurfaceAppeared)
    #expect(after.state.selectedChatTab?.id == used)
    #expect(
      after.state.layout.chatTabs.map(after.state.chatTabTitle) == ["Why cents?", "New chat"])
    #expect(after.state.sideChats.isEmpty)
    #expect(calls.started.value.isEmpty)

    await after.send(.side(.chatAppeared(used)))
    await after.finish()
    #expect(calls.started.value.map(\.id) == [used])
    #expect(calls.started.value.first?.conversationID == nil)

    await after.send(.tabClosed(unused))
    #expect(calls.discarded.value == [unused])
    #expect(after.state.layout.side.closedChats.isEmpty)
  }

  @Test
  func oneNotLookedAtSinceTheRestartIsKeptWithItsName() async throws {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let chat = SidePanelTab(kind: .chat, title: "Why cents?")
    layout.tabs.append(TabLayout(chat: chat))
    let calls = Calls()
    let store = store(layout: layout, calls: calls)
    await store.send(.tabClosed(chat.id))
    #expect(calls.discarded.value.isEmpty)
    #expect(store.state.layout.side.closedChats.map(\.title) == ["Why cents?"])
  }

  @Test
  func oneThatStillWorksIsFollowedWhenTheLoopComesBack() async {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let chats = [
      SidePanelTab(kind: .chat, title: "Busy"), SidePanelTab(kind: .chat, title: "Idle"),
    ]
    for chat in chats { layout.tabs.append(TabLayout(chat: chat)) }
    let calls = Calls()
    calls.running.setValue([chats[0].id])
    let store = store(layout: layout, calls: calls)
    await store.send(.chatSurfaceAppeared)
    #expect(store.state.sideChats.ids == [chats[0].id])
  }

}

extension NodChatTabTests {
  // MARK: The other keys

  @Test
  func commandDOpensASideChatBesideTheMainOne() async throws {
    let store = store()
    let id = try await chatTab(store)
    #expect(store.state.isChatInFront)
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    #expect(store.state.isChatTabSelected)
    let side = try #require(store.state.splitChat)
    #expect(side.id != id)
    #expect(side.startedAt == Self.now)
    #expect(store.state.layout.tabs[id: id]?.isSplit == false)

    await store.send(.tabSelected(id))
    await store.send(.splitButtonTapped(direction: .vertical))
    await store.receive(\.side)
    #expect(store.state.isChatTabSelected)
    #expect(store.state.layout.side.tabs.map(\.id).first == side.id)
    #expect(store.state.layout.side.tabs.count == 2)
    #expect(store.state.layout.chatTabs.map(\.id) == [id])
  }

  @Test
  func theNextTabGetsTheKeyboardFromASideChat() async throws {
    let store = store()
    let id = try await chatTab(store)
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    #expect(store.state.isSideFocused)
    let focus = store.state.chatFocusRequests
    await store.send(.selectNextTab)
    #expect(store.state.selectedChatTab?.id == id)
    #expect(!store.state.isSideFocused)
    #expect(store.state.chatFocusRequests > focus)
    await store.send(.selectPreviousTab)
    #expect(store.state.isChatTabSelected)
  }

  @Test
  func whatThePanelAddsGoesToTheChatInFront() async throws {
    let calls = Calls()
    let store = store(calls: calls) {
      $0.sideDiff = SideDiffFeature.State(directory: "/tmp/billing")
    }
    let id = try await chatTab(store)
    let main = store.state.nodChat
    await store.send(.side(.fileQuoted(NodQuote(title: "a.swift", text: "x", file: "a.swift"))))
    await store.send(
      .side(
        .elementPicked(
          SideBrowserPick(
            url: "http://localhost:3000/", selector: "#pay", text: "Pay", html: "<button>",
            imagePath: "/tmp/e.png"))))
    let chat = try #require(store.state.sideChats[id: id])
    #expect(chat.quotes.count == 1)
    #expect(chat.attachments.count == 1)
    #expect(chat.draft.contains("`#pay`"))
    #expect(store.state.nodChat == main)

    await store.send(.sideDiff(.delegate(.send("Name this"))))
    await store.receive(\.sideChats)
    #expect(store.state.nodChat == main)
  }

  @Test
  func anAnswerForTheMainChatBringsItForward() async throws {
    let store = store()
    let id = try await chatTab(store)
    await store.send(.sideChats(.element(id: id, action: .delegate(.addToMainChat("Two")))))
    await store.receive(\.side)
    #expect(store.state.isChatTabSelected)
    #expect(store.state.nodChat?.quotes.map(\.text) == ["Two"])
  }

  @Test
  func aCommandForTheShellIsNotTypedIntoAChat() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let id = try await chatTab(store)
    await store.send(
      .sideChats(.element(id: id, action: .delegate(.openInShellTab(command: "ls")))))
    let shell = try #require(store.state.layout.tabs.last)
    #expect(shell.chat == nil)
    #expect(calls.typed.value == [shell.primary.id])
  }
}

@Suite
struct NodChatTabLayoutTests {
  private func layout(selected: Bool = true) -> (TerminalLayout, chats: [SidePanelTab]) {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let said = SidePanelTab(
      kind: .chat, title: "Why cents?", usedAt: Date(timeIntervalSince1970: 9), fromTurn: 2)
    let empty = SidePanelTab(kind: .chat)
    layout.tabs.append(TabLayout(chat: said))
    layout.tabs.append(TabLayout(primary: SurfaceRef(id: UUID(), launchesClaudeCode: false)))
    layout.tabs.append(TabLayout(chat: empty))
    layout.side = SidePanel(
      tabs: [SidePanelTab(kind: .terminal)],
      closedChats: [SidePanelTab(kind: .chat, title: "Older")])
    if selected { layout.selectedTabID = said.id }
    return (layout, [said, empty])
  }

  @Test(arguments: [true, false])
  func itComesBackAsItWas(_ selected: Bool) throws {
    let (saved, _) = layout(selected: selected)
    let read = try JSONDecoder().decode(TerminalLayout.self, from: JSONEncoder().encode(saved))
    #expect(read == saved)
  }

  /// What 0.1.94-beta3 decodes, which knows `tabs`, `selectedTabID` and `side`.
  private struct Beta3: Codable {
    var tabs: [TabLayout]
    var selectedTabID: UUID
    var side: SidePanel
  }

  @Test
  func anOlderBuildFindsItAmongTheClosedSideChats() throws {
    let (saved, chats) = layout()
    let old = try JSONDecoder().decode(Beta3.self, from: JSONEncoder().encode(saved))
    let surfaces = old.tabs.flatMap(\.surfaces).map(\.id)
    #expect(Set(surfaces) == Set(saved.terminals.map(\.id)))
    #expect(old.selectedTabID == saved.tabs[0].id)
    #expect(old.side.closedChats.map(\.title) == ["Why cents?", "Older"])

    let back = try JSONDecoder().decode(TerminalLayout.self, from: JSONEncoder().encode(old))
    #expect(back.chatTabs.isEmpty)
    #expect(back.side.closedChats.map(\.id).contains(chats[0].id))
    #expect(back.terminals.map(\.id) == saved.terminals.map(\.id))
  }

  @Test
  func aLayoutWithoutChatTabsIsWrittenAsBefore() throws {
    var plain = TerminalLayout.defaultLayout(forNode: UUID())
    plain.side.closedChats = [SidePanelTab(kind: .chat, title: "Older")]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let old = Beta3(
      tabs: Array(plain.tabs), selectedTabID: plain.selectedTabID, side: plain.side)
    #expect(try encoder.encode(plain) == encoder.encode(old))
  }

  @Test
  func aChatIsNoTerminal() {
    let (saved, chats) = layout()
    #expect(Set(saved.terminals.map(\.id)).isDisjoint(with: chats.map(\.id)))
    #expect(saved.chats.count == 3)
  }

  @Test
  func theAgentsTabIsSavedWhenOnlyChatsAreLeft() throws {
    let node = UUID()
    let chat = SidePanelTab(kind: .chat, title: "Why cents?")
    let layout = TerminalLayout(tabs: [TabLayout(chat: chat)], selectedTabID: chat.id)
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("chat-tab-\(UUID())", isDirectory: true)
    let store = TerminalLayoutStore(baseDirectory: directory)
    store.save(layout, forNode: node)
    let data = try Data(
      contentsOf: directory.appendingPathComponent("terminal-layouts/\(node.uuidString).json"))
    let old = try JSONDecoder().decode(Beta3.self, from: data)
    #expect(old.tabs.flatMap(\.surfaces).map(\.id) == [node])
    #expect(old.selectedTabID == old.tabs.first?.id)
    let read = try #require(store.load(forNode: node))
    #expect(read.selectedTabID == chat.id)
    #expect(read.chatTabs == [chat])
  }

  @Test
  func aDamagedChatTabCostsNothingElse() throws {
    let (saved, chats) = layout()
    var json = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
    var placed = try #require(json["chatTabs"] as? [[String: Any]])
    placed[1]["chat"] = ["kind": "hologram"]
    json["chatTabs"] = placed
    let read = try JSONDecoder().decode(
      TerminalLayout.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(read.chatTabs.map(\.id) == [chats[0].id])
    #expect(read.terminals == saved.terminals)
  }
}
