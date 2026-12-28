import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodSideChatSplitTests {
  private static let now = Date(timeIntervalSince1970: 1_780_000_000)

  private func store(
    backend: CLISessionBackendKind = .nod,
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
      $0.sideChatClient = SideChatClient(start: { _ in }, stop: { _ in }, discard: { _ in })
      $0.nodClient = NodClient(
        events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.continuousClock = ImmediateClock()
      $0.date.now = Self.now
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
    await nod.send(.newTabButtonTapped)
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

  @Test
  func shiftCommandDStartsAnotherAndKeepsTheFirst() async throws {
    let store = store()
    let first = try await openUsedChat(store)
    await store.send(.splitButtonTapped(direction: .vertical))
    await store.receive(\.side)
    let second = try #require(store.state.splitChat?.id)
    #expect(second != first)
    #expect(store.state.layout.side.closedChats.map(\.id) == [first])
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
        text: "From a side chat, \"\(title)\":\n> Two\n>\n> widths\n\nUse this", delivery: .queue))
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
