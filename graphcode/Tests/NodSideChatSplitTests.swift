import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodSideChatSplitTests {
  private final class Calls: Sendable {
    let stopped = LockIsolated<[UUID]>([])
    let finishing = LockIsolated<Set<UUID>>([])
    let running = LockIsolated<Set<UUID>>([])
    let ended = AsyncStream.makeStream(of: Void.self)
  }

  private static let now = Date(timeIntervalSince1970: 1_780_000_000)

  private func store(
    backend: CLISessionBackendKind = .nod, calls: Calls = Calls(),
    configure: (inout LoopWorkspaceFeature.State) -> Void = { _ in }
  ) -> TestStoreOf<LoopWorkspaceFeature> {
    let node = LoopNode(
      title: "Billing", loopType: .turnBased, checkDescription: "", backend: backend)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/billing",
      projectName: "billing")
    var chat = NodChatFeature.State(
      nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Billing",
      loopType: .turnBased)
    chat.transcript = NodLog.monetization.transcript
    state.nodChat = chat
    configure(&state)
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("split-\(UUID())", isDirectory: true)
    let store = TestStore(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: directory)
      $0.terminalSurfaceClient = TerminalSurfaceClient(
        retire: { _ in }, retireAll: {}, killSessions: { _, _ in })
      $0.sideChatClient = SideChatClient(
        start: { _ in }, stop: { ids in calls.stopped.withValue { $0 += ids } },
        finish: { ids in calls.finishing.withValue { $0.formUnion(ids) } },
        isRunning: { calls.running.value.contains($0) },
        waitForEnd: { _ in for await _ in calls.ended.stream { return } }, discard: { _ in })
      $0.nodClient = NodClient(
        events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.continuousClock = ImmediateClock()
      $0.date.now = Self.now
      $0.orchestratorClient.send = { _ in }
    }
    store.exhaustivity = .off
    return store
  }

  /// Presses ⌘D, and lets the side chat say something so that closing keeps it.
  private func openUsedChat(_ store: TestStoreOf<LoopWorkspaceFeature>) async throws -> UUID {
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    let id = try #require(store.state.splitChat?.id)
    await store.send(.side(.chatAppeared(id)))
    await store.send(
      .sideChats(.element(id: id, action: .eventsReceived(NodLog.monetization.records))))
    return id
  }

  @Test
  func commandDInAChatOpensASideChatAndNoTerminal() async throws {
    let store = store()
    let focus = store.state.chatFocusRequests
    let id = try await openUsedChat(store)
    #expect(!store.state.layout.tabs[0].isSplit)
    #expect(!store.state.layout.side.isVisible)
    #expect(store.state.isSideFocused)
    #expect(store.state.chatFocusRequests > focus)
    #expect(store.state.layout.side.splitOffset == nil, "half and half")
    #expect(store.state.sideChats[id: id]?.side == NodSideContext(knowsUpTo: Self.now))
  }

  @Test
  func aTerminalLoopAndAShellTabStillSplit() async {
    let terminalLoop = store(backend: .claudeCode)
    await terminalLoop.send(.splitButtonTapped(direction: .horizontal))
    #expect(terminalLoop.state.layout.tabs[0].isSplit)

    let nod = store()
    await nod.send(.newTerminalTabTapped)
    await nod.send(.splitButtonTapped(direction: .vertical))
    #expect(nod.state.layout.tabs[1].isSplit)
    #expect(nod.state.layout.side.splitChat == nil)
  }

  @Test
  func commandWKeepsItAndCommandDBringsTheSameOneBack() async throws {
    let store = store()
    let id = try await openUsedChat(store)
    #expect(store.state.focusedSideTab?.id == id)
    await store.send(.side(.tabClosed(id)))
    #expect(store.state.splitChat == nil)
    #expect(!store.state.isSideFocused)
    let mark = try #require(store.state.sideMarks.first)
    #expect(mark.id == id)
    #expect(mark.turn == store.state.nodChat?.transcript.turns.last?.number)
    #expect(mark.messages > 0)

    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    #expect(store.state.splitChat?.id == id)
    #expect(store.state.sideMarks.isEmpty)
  }

  /// Opens a side chat and leaves it in the middle of an answer.
  private func openBusyChat(_ store: TestStoreOf<LoopWorkspaceFeature>) async throws
    -> (id: UUID, log: NodLog)
  {
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    let id = try #require(store.state.splitChat?.id)
    await store.send(.side(.chatAppeared(id)))
    var log = NodLog(startingAt: Self.now)
    log.session()
    log.user("Why cents?", id: "s1")
    log.turn(1)
    log.say("Because", turn: 1, id: "a1", final: false)
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(store.state.sideChats[id: id]?.isBusy == true)
    return (id, log)
  }

  @Test
  func commandWLetsABusySideChatFinish() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    var (id, log) = try await openBusyChat(store)
    await store.send(.side(.tabClosed(id)))
    await store.receive(\.sideChats)
    #expect(calls.stopped.value.isEmpty)
    #expect(calls.finishing.value == [id])
    #expect(store.state.sideMarks.first?.state == .working)

    log.ask("ask1", subject: "git push", reason: "It leaves this Mac")
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(store.state.sideMarks.first?.state == .needsYou)

    log.say("Because of rounding.", turn: 1, id: "a1", final: true)
    log.endTurn(1)
    await store.send(.sideChats(.element(id: id, action: .task)))
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(store.state.sideChats[id: id] == nil)
    let mark = try #require(store.state.sideMarks.first)
    #expect(mark.state == nil)
    #expect(mark.messages == 2)
    #expect(calls.stopped.value.isEmpty, "the runtime ends itself once its log is quiet")
  }

  @Test
  func shiftCommandDLetsTheFirstSideChatWork() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let (first, _) = try await openBusyChat(store)
    await store.send(.splitButtonTapped(direction: .vertical))
    await store.receive(\.side)
    #expect(store.state.layout.side.tabs.first?.id == first)
    #expect(store.state.sideChats[id: first]?.isBusy == true)
    #expect(calls.stopped.value.isEmpty)
    #expect(calls.finishing.value.isEmpty, "it is still open")
    #expect(store.state.sideMarks.isEmpty)
  }

  @Test
  func reopeningABusySideChatShowsItsLiveTurn() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let (id, _) = try await openBusyChat(store)
    await store.send(.side(.tabClosed(id)))
    await store.receive(\.sideChats)
    await store.send(.side(.closedChatOpened(id)))
    #expect(store.state.splitChat?.id == id)
    #expect(store.state.sideChats[id: id]?.transcript.isRunning == true)
    #expect(store.state.sideMarks.isEmpty)
    #expect(calls.stopped.value.isEmpty)
  }

  @Test
  func aQuestionOnItsWayIsNotLostByClosing() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    let id = try #require(store.state.splitChat?.id)
    await store.send(.side(.chatAppeared(id)))
    await store.send(.sideChats(.element(id: id, action: .draftChanged("Why cents?"))))
    await store.send(.sideChats(.element(id: id, action: .returnPressed)))
    await store.send(.side(.tabClosed(id)))
    #expect(store.state.layout.side.closedChats.map(\.id) == [id])
    #expect(store.state.sideMarks.first?.state == .working)
    #expect(calls.stopped.value.isEmpty)
    #expect(calls.finishing.value.isEmpty, "its log does not show the question yet")

    var log = NodLog(startingAt: Self.now)
    log.session()
    log.user("Why cents?", id: "s1")
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(calls.finishing.value == [id])
    #expect(store.state.sideMarks.first?.state == .working)
  }

  @Test
  func comingBackToTheLoopFollowsAClosedSideChatThatStillRuns() async throws {
    let calls = Calls()
    let chat = SidePanelTab(kind: .chat, title: "Why?", startedAt: Self.now, fromTurn: 1)
    let idle = SidePanelTab(kind: .chat, title: "Old", startedAt: Self.now, fromTurn: 1)
    calls.running.setValue([chat.id])
    let store = store(calls: calls) { $0.layout.side.closedChats = [chat, idle] }
    await store.send(.chatSurfaceAppeared)
    #expect(store.state.sideChats.ids == [chat.id])
  }

  @Test
  func aClosedSideChatWhoseRuntimeEndsSaysItStopped() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let (id, _) = try await openBusyChat(store)
    await store.send(.side(.tabClosed(id)))
    #expect(store.state.sideMarks.first?.state == .working)
    #expect(store.state.layout.side.closedChats.first?.work == .underWay)
    calls.ended.continuation.yield()
    await store.receive(\.side)
    #expect(store.state.sideMarks.first?.state == .stopped)
    #expect(store.state.sideChats[id: id] == nil)

    await store.send(.side(.closedChatOpened(id)))
    #expect(store.state.splitChat?.id == id)
    #expect(store.state.splitChat?.work == nil)
  }

  @Test
  func aSideChatCutShortWhileTheAppWasAwayIsLookedAtAgain() async throws {
    var chat = SidePanelTab(kind: .chat, title: "Why?", startedAt: Self.now, fromTurn: 1)
    chat.work = .underWay
    let store = store { $0.layout.side.closedChats = [chat] }
    await store.send(.chatSurfaceAppeared)
    #expect(store.state.sideChats.ids == [chat.id])
  }

  @Test
  func aRuntimeThatIsGoneIsNoticed() async {
    let start = ContinuousClock.now
    await SideChatProcesses().waitForEnd(UUID(), checkingEvery: .milliseconds(20))
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test
  func theMainChatsOwnLineOpensIt() async throws {
    let store = store()
    let id = try await openUsedChat(store)
    await store.send(.side(.tabClosed(id)))
    await store.send(.nodChat(.delegate(.sideChatReopened(id))))
    await store.receive(\.side)
    #expect(store.state.splitChat?.id == id)
  }

  @Test
  func openingThePanelMakesTheSideChatOneOfItsTabs() async throws {
    let store = store()
    let id = try await openUsedChat(store)
    await store.send(.side(.opened(.browser)))
    #expect(store.state.splitChat == nil)
    #expect(store.state.layout.side.tabs.map(\.kind) == [.browser, .chat])
    #expect(store.state.layout.side.selectedTab?.kind == .browser)
    #expect(store.state.sideChats[id: id] != nil, "it goes on")

    await store.send(.splitButtonTapped(direction: .horizontal))
    await store.receive(\.side)
    #expect(store.state.layout.side.selectedTab?.id == id)
    #expect(store.state.layout.side.tabs.count == 2)
  }

  @Test
  func anAnswerWaitsAsAQuoteAndDoesNotSend() async throws {
    let store = store()
    let id = try await openUsedChat(store)
    await store.send(.nodChat(.draftChanged("Use this")))
    await store.send(
      .sideChats(.element(id: id, action: .delegate(.addToMainChat("Two\n\nwidths")))))
    await store.receive(\.side)
    let chat = try #require(store.state.nodChat)
    #expect(chat.draft == "Use this")
    #expect(chat.quotes.map(\.text) == ["Two\n\nwidths"])
    #expect(!store.state.isSideFocused)

    let title = try #require(chat.quotes.first?.title)
    await store.send(.nodChat(.returnPressed))
    #expect(store.state.nodChat?.quotes.isEmpty == true)
    let sent = NodCommand.send(
      .init(
        text: "From a side chat, \"\(title)\":\n> Two\n>\n> widths\n\nUse this", delivery: .steer,
        openCards: ["a1"]))
    await store.receive(\.nodChat.commandFinished, .sent(sent))
  }

  @Test
  func theBracketKeysGoFromOneChatToTheOther() async throws {
    let store = store()
    _ = try await openUsedChat(store)
    await store.send(.focusPreviousPane)
    #expect(!store.state.isSideFocused)
    await store.send(.focusNextPane)
    #expect(store.state.isSideFocused)
  }

  @Test
  func theEdgeLeavesRoomForBothChats() {
    #expect(NodSplitView<EmptyView>.clamped(500, in: 1000) == 120)
    #expect(NodSplitView<EmptyView>.clamped(-500, in: 1000) == -120)
    #expect(NodSplitView<EmptyView>.clamped(50, in: 700) == 0)
  }

  @Test
  func theSplitIsRemembered() throws {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    layout.side.splitChat = SidePanelTab(
      kind: .chat, title: "Why?", startedAt: Self.now, usedAt: Self.now, fromTurn: 3, messages: 2)
    layout.side.splitOffset = -40
    let read = try JSONDecoder().decode(TerminalLayout.self, from: JSONEncoder().encode(layout))
    #expect(read == layout)
  }

  @Test
  func theLatestChatIsTheOneUsedLast() {
    func chat(_ seconds: Double?) -> SidePanelTab {
      SidePanelTab(kind: .chat, usedAt: seconds.map { Date(timeIntervalSince1970: $0) })
    }
    let old = chat(1)
    let new = chat(9)
    #expect(SidePanel(tabs: [old], closedChats: [new]).latestChat == new)
    #expect(SidePanel(tabs: [new], closedChats: [old]).latestChat == new)
    #expect(SidePanel(closedChats: [chat(nil), old]).latestChat == old)
    #expect(SidePanel().latestChat == nil)
  }
}

/// A second side chat beside the one in the split.
extension NodSideChatSplitTests {
  enum Way: CaseIterable { case keys, plus, menu, slash, closedChat }

  private static let closed = SidePanelTab(
    kind: .chat, title: "Why?", startedAt: now, fromTurn: 1, messages: 2)

  @discardableResult
  private func openSecond(_ store: TestStoreOf<LoopWorkspaceFeature>, by way: Way = .keys)
    async throws -> UUID
  {
    switch way {
    case .keys:
      await store.send(.splitButtonTapped(direction: .vertical))
      await store.receive(\.side)
    case .plus: await store.send(.side(.newChatOpened))
    case .menu: await store.send(.side(.opened(.chat)))
    case .slash: await store.send(.side(.chatAsked("")))
    case .closedChat: await store.send(.side(.closedChatOpened(Self.closed.id)))
    }
    return try #require(store.state.layout.side.selectedTabID)
  }

  @Test(arguments: Way.allCases)
  func aSecondSideChatMakesBothTabsOfThePanel(_ way: Way) async throws {
    let calls = Calls()
    let store = store(calls: calls) { $0.layout.side.closedChats = [Self.closed] }
    await store.send(.side(.newChatOpened))
    let first = try #require(store.state.splitChat?.id)
    await store.send(.side(.chatAppeared(first)))
    await store.send(
      .sideChats(.element(id: first, action: .eventsReceived(NodLog.monetization.records))))
    await store.send(.sideChats(.element(id: first, action: .draftChanged("Half a thought"))))
    let before = try #require(store.state.sideChats[id: first])
    await store.send(.focusPreviousPane)
    let focus = store.state.chatFocusRequests

    let second = try await openSecond(store, by: way)
    let side = store.state.layout.side
    #expect(side.isVisible)
    #expect(store.state.splitChat == nil && side.splitChat == nil, "no third column")
    #expect(side.tabs.map(\.id) == [first, second])
    #expect(side.tabs.allSatisfy { $0.kind == .chat })
    #expect((second == Self.closed.id) == (way == .closedChat))
    #expect(side.closedChats.map(\.id) == (way == .closedChat ? [] : [Self.closed.id]))
    #expect(store.state.focusedSideTab?.id == second)
    #expect(store.state.chatFocusRequests > focus)
    #expect(store.state.isChatTabSelected)
    #expect(store.state.sideChats[id: first]?.draft == before.draft)
    #expect(store.state.sideChats[id: first]?.transcript == before.transcript)
    #expect(calls.stopped.value.isEmpty && calls.finishing.value.isEmpty)
  }

  @Test
  func anUnusedFirstSideChatIsATabTooUntilItIsClosed() async throws {
    let store = store()
    await store.send(.side(.newChatOpened))
    let first = try #require(store.state.splitChat?.id)
    await store.send(.side(.chatAppeared(first)))
    let second = try await openSecond(store)
    #expect(store.state.layout.side.tabs.map(\.id) == [first, second])
    await store.send(.side(.tabClosed(first)))
    #expect(store.state.layout.side.tabs.map(\.id) == [second])
    #expect(store.state.layout.side.closedChats.isEmpty, "nobody wrote in it")
    #expect(store.state.focusedSideTab?.id == second)
  }

  @Test
  func closingOneOfTwoLeavesTheOther() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    let first = try await openUsedChat(store)
    let second = try await openSecond(store)
    await store.send(.side(.chatAppeared(second)))
    await store.send(.side(.tabClosed(second)))
    #expect(store.state.layout.side.isVisible)
    #expect(store.state.focusedSideTab?.id == first)
    #expect(store.state.sideChats.ids == [first])
    #expect(calls.stopped.value.isEmpty)

    await store.send(.side(.tabClosed(first)))
    #expect(!store.state.layout.side.isVisible)
    #expect(store.state.layout.side.closedChats.map(\.id) == [first])
    await store.send(.side(.newChatOpened))
    #expect(store.state.splitChat != nil, "one alone is in the split")
  }

  @Test
  func twoSideChatsAreThereAfterARestart() async throws {
    let store = store()
    let first = try await openUsedChat(store)
    let second = try await openSecond(store)
    let read = try JSONDecoder().decode(
      TerminalLayout.self, from: JSONEncoder().encode(store.state.layout))
    let again = self.store { $0.layout = read }
    #expect(again.state.layout.side.tabs.map(\.id) == [first, second])
    #expect(again.state.layout.side.selectedTabID == second)
    #expect(again.state.layout.side.isVisible)
    for id in [second, first] {
      await again.send(.side(.tabSelected(id)))
      await again.send(.side(.chatAppeared(id)))
    }
    #expect(again.state.sideChats.ids == [second, first])
  }
}
