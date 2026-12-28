import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@Suite
struct SidePanelLayoutTests {
  /// The layout as every build up to 0.1.93 reads it.
  private struct OldLayout: Codable {
    var tabs: [TabLayout]
    var selectedTabID: UUID
  }

  private func layout() -> (TerminalLayout, terminal: UUID) {
    var layout = TerminalLayout.defaultLayout(forNode: UUID())
    let terminal = SidePanelTab(kind: .terminal)
    layout.side = SidePanel(
      tabs: [SidePanelTab(kind: .browser, url: "http://localhost:3000"), terminal],
      selectedTabID: terminal.id, isVisible: true, width: 512,
      closedChats: [SidePanelTab(kind: .chat, title: "Why?")])
    return (layout, terminal.id)
  }

  @Test
  func aLayoutComesBackAsItWas() throws {
    let (saved, _) = layout()
    let read = try JSONDecoder().decode(TerminalLayout.self, from: JSONEncoder().encode(saved))
    #expect(read == saved)
  }

  @Test
  func aLayoutWithNoPanelIsWrittenAsBefore() throws {
    let plain = TerminalLayout.defaultLayout(forNode: UUID())
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(
      try encoder.encode(plain)
        == encoder.encode(OldLayout(tabs: Array(plain.tabs), selectedTabID: plain.selectedTabID)))
  }

  @Test
  func anOlderBuildSeesTheSideTerminalAsATab() throws {
    let (saved, terminal) = layout()
    let old = try JSONDecoder().decode(OldLayout.self, from: JSONEncoder().encode(saved))
    #expect(old.tabs.flatMap(\.surfaces).map(\.id).contains(terminal))
    #expect(old.tabs.count == 2)

    let resaved = try JSONDecoder().decode(TerminalLayout.self, from: JSONEncoder().encode(old))
    #expect(resaved.terminals.map(\.id).contains(terminal))
    #expect(resaved.side == SidePanel())
  }

  @Test
  func aTabOfAnUnknownKindIsLeftOut() throws {
    let json = """
      {"tabs":[{"id":"\(UUID())","kind":"hologram"},{"id":"\(UUID())","kind":"diff"}],
      "isVisible":true}
      """
    let side = try JSONDecoder().decode(SidePanel.self, from: Data(json.utf8))
    #expect(side.tabs.map(\.kind) == [.diff])
  }
}

@MainActor
@Suite
struct SidePanelFeatureTests {
  private final class Calls: @unchecked Sendable {
    let lock = NSLock()
    var started: [SideChatLaunch] = []
    var stopped: [UUID] = []
    var finishing: [UUID] = []
    var discarded: [UUID] = []
    var killed: [UUID] = []
    var retiredPages: [UUID] = []
    var sent: [NodCommand] = []

    func note(_ body: (Calls) -> Void) {
      lock.lock()
      body(self)
      lock.unlock()
    }
  }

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
      .appendingPathComponent("side-panel-\(UUID())", isDirectory: true)
    let store = TestStore(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: directory)
      $0.terminalSurfaceClient = TerminalSurfaceClient(
        retire: { _ in }, retireAll: {},
        killSessions: { ids, _ in calls.note { $0.killed += ids } })
      $0.sideBrowserClient = SideBrowserClient { ids in calls.note { $0.retiredPages += ids } }
      $0.sideChatClient = SideChatClient(
        start: { launch in calls.note { $0.started.append(launch) } },
        stop: { ids in calls.note { $0.stopped += ids } },
        finish: { ids in calls.note { $0.finishing += ids } }, isRunning: { _ in false },
        discard: { id in calls.note { $0.discarded.append(id) } })
      $0.nodClient = NodClient(
        events: { _ in AsyncStream { $0.finish() } },
        send: { _, command in calls.note { $0.sent.append(command) } })
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 1_780_000_000)
    }
    store.exhaustivity = .off
    return store
  }

  @Test
  func onlyANodLoopHasThePanel() async {
    let store = store(backend: .claudeCode)
    await store.send(.side(.toggled))
    #expect(!store.state.layout.side.isVisible)
  }

  @Test
  func openingShowsTheTabAndTakesTheKeyboard() async {
    let store = store()
    await store.send(.side(.opened(.browser)))
    #expect(store.state.layout.side.isVisible)
    #expect(store.state.layout.side.selectedTab?.kind == .browser)
    #expect(store.state.isSideFocused)
    let main = store.state.layout.tabs[0]
    await store.send(.paneFocused(tabID: main.id, surfaceID: main.primary.id))
    #expect(!store.state.isSideFocused)
  }

  @Test
  func thereIsOneDiffButManyOfTheRest() async {
    let store = store()
    for kind in [SidePanelTab.Kind.diff, .browser, .diff, .browser] {
      await store.send(.side(.opened(kind)))
    }
    #expect(store.state.layout.side.tabs.map(\.kind) == [.diff, .browser, .browser])
    #expect(store.state.sideDiff?.directory == "/tmp/billing")
  }

  @Test
  func closingEndsWhatTheTabHeldAndTheLastOneHidesThePanel() async {
    let calls = Calls()
    let store = store(calls: calls)
    await store.send(.side(.opened(.browser)))
    await store.send(.side(.opened(.terminal)))
    let ids = store.state.layout.side.tabs.map(\.id)
    await store.send(.side(.tabClosed(ids[1])))
    #expect(calls.killed == [ids[1]])
    #expect(store.state.layout.side.selectedTab?.id == ids[0])
    await store.send(.side(.tabClosed(ids[0])))
    #expect(calls.retiredPages == [ids[0]])
    #expect(!store.state.layout.side.isVisible)
    #expect(store.state.layout.tabs.count == 1)
  }

  @Test
  func aSideChatStartsFromTheMainConversation() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    await store.send(.side(.opened(.chat)))
    let id = try #require(store.state.layout.side.tabs.first?.id)
    await store.send(.side(.chatAppeared(id)))
    await store.finish()
    let launch = try #require(calls.started.first)
    let session = try #require(store.state.nodChat?.transcript.session)
    #expect(launch.parentID == store.state.node.id)
    #expect(launch.conversationID == session.conversationID)
    #expect(launch.engine == session.engine)
    #expect(launch.history.contains("Person: "))
    #expect(store.state.sideChats[id: id]?.goal == nil)
  }

  @Test
  func anUnusedSideChatIsForgottenAndAUsedOneCanBeOpenedAgain() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    await store.send(.side(.opened(.chat)))
    let unused = try #require(store.state.layout.side.tabs.first?.id)
    await store.send(.side(.chatAppeared(unused)))
    await store.send(.side(.tabClosed(unused)))
    #expect(calls.discarded == [unused])
    #expect(store.state.layout.side.closedChats.isEmpty)

    await store.send(.side(.opened(.chat)))
    let used = try #require(store.state.layout.side.tabs.first?.id)
    await store.send(.side(.chatAppeared(used)))
    var log = NodLog()
    log.session()
    log.user("Why cents?", id: "s1")
    log.turn(1)
    log.endTurn(1)
    await store.send(.sideChats(.element(id: used, action: .eventsReceived(log.records))))
    await store.send(.side(.tabClosed(used)))
    #expect(calls.stopped == [used])
    #expect(store.state.layout.side.closedChats.map(\.id) == [used])
    #expect(store.state.layout.side.closedChats.first?.title?.isEmpty == false)
    await store.send(.side(.closedChatOpened(used)))
    #expect(store.state.layout.side.splitChat?.id == used)
    #expect(store.state.layout.side.closedChats.isEmpty)
  }

  @Test
  func slashSideAsksAtOnceAndLeavesTheMainChatAlone() async throws {
    let calls = Calls()
    let store = store(calls: calls)
    await store.send(.nodChat(.draftChanged("/side why cents?")))
    await store.send(.nodChat(.returnPressed))
    await store.receive(\.side)
    await store.finish()
    #expect(store.state.layout.side.splitChat?.kind == .chat)
    #expect(store.state.nodChat?.draft.isEmpty == true)
    guard case .send(let sent) = try #require(calls.sent.first) else {
      Issue.record("expected a message")
      return
    }
    #expect(sent.text == "why cents?")
    #expect(calls.sent.count == 1)
  }

  @Test
  func graphVerbsStayInTheMainChat() async throws {
    let store = store()
    await store.send(.side(.opened(.chat)))
    let id = try #require(store.state.layout.side.tabs.first?.id)
    await store.send(.side(.chatAppeared(id)))
    await store.send(
      .sideChats(
        .element(id: id, action: .delegate(.graphCommand(name: "handoff", argument: "x")))))
    #expect(store.state.sideChats[id: id]?.sendError == "That works in the main chat only.")
  }

  @Test
  func answersAndPicksAddToTheDraftWithoutReplacingIt() async throws {
    let store = store { $0.nodChat?.draft = "Mine" }
    await store.send(
      .side(
        .elementPicked(
          SideBrowserPick(
            url: "http://localhost:3000/", selector: "#pay", text: "Pay", html: "<button>",
            imagePath: "/tmp/e.png"))))
    let draft = try #require(store.state.nodChat?.draft)
    #expect(draft.hasPrefix("Mine\n\n"))
    #expect(draft.contains("`#pay`"))
    #expect(store.state.nodChat?.attachments.map(\.kind) == [.image])
  }

  @Test
  func diffCommentsGoToTheMainChatTogether() async throws {
    let calls = Calls()
    let store = store(calls: calls) { $0.nodChat?.draft = "Mine" }
    await store.send(.side(.opened(.diff)))
    let line = SideDiffFile.Line(id: 3, kind: .added, new: 12, text: "  let cap = 5")
    let gone = SideDiffFile.Line(id: 4, kind: .removed, old: 9, text: "old")
    for (line, text) in [(line, "Name this"), (gone, "Keep it")] {
      await store.send(.sideDiff(.commentStarted(path: "Cap.swift", line: line)))
      await store.send(.sideDiff(.commentChanged(text)))
      await store.send(.sideDiff(.commentSaved))
    }
    await store.send(.sideDiff(.sendTapped))
    await store.finish()
    guard case .send(let sent) = try #require(calls.sent.first) else {
      Issue.record("expected a message")
      return
    }
    #expect(sent.text.contains("Cap.swift:12\n> let cap = 5\nName this"))
    #expect(sent.text.contains("Cap.swift, removed line 9\n> old\nKeep it"))
    #expect(store.state.sideDiff?.comments.isEmpty == true)
    #expect(store.state.nodChat?.draft == "Mine")
  }

  @Test
  func theDiffIsReadAgainAfterAToolRan() async {
    let store = store()
    await store.send(.side(.opened(.diff)))
    await store.send(.nodChat(.eventsReceived(NodLog.monetization.records)))
    await store.receive(\.sideDiff.filesTouched)
    await store.receive(\.sideDiff.loaded)
    #expect(store.state.sideDiff?.hasLoaded == true)
  }

  @Test
  func theDiffKnowsWhoWorksInItsFolder() async throws {
    let other = LoopNode(
      title: "Marketing", loopType: .turnBased, checkDescription: "", backend: .claudeCode)
    let store = store {
      $0.graph.nodes.append(other)
      $0.nodChat?.transcript = NodTranscript()
    }
    await store.send(.side(.opened(.diff)))
    #expect(store.state.sideDiff?.atWork == nil)

    var main = NodLog(startingAt: Date(timeIntervalSince1970: 1_790_000_000))
    main.session()
    main.user("Price it", id: "m1")
    main.turn(1)
    await store.send(.nodChat(.eventsReceived(main.records)))
    #expect(store.state.sideDiff?.atWork == "Nod")
    main.endTurn(1)
    await store.send(.nodChat(.eventsReceived(main.records)))
    #expect(store.state.sideDiff?.atWork == nil)

    await store.send(.side(.opened(.chat)))
    let id = try #require(store.state.layout.side.tabs.last?.id)
    await store.send(.side(.chatAppeared(id)))
    var log = NodLog(startingAt: Date(timeIntervalSince1970: 1_790_000_000))
    log.session()
    log.user("Why?", id: "s1")
    log.turn(1)
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(store.state.sideDiff?.atWork == "A side chat")
    log.endTurn(1)
    await store.send(.sideChats(.element(id: id, action: .eventsReceived(log.records))))
    #expect(store.state.sideDiff?.atWork == nil)
  }

  @Test
  func anotherLoopAtWorkInTheFolderCountsAndOneElsewhereDoesNot() {
    let node = LoopNode(
      title: "Billing", loopType: .turnBased, checkDescription: "", backend: .nod)
    var other = LoopNode(
      title: "Marketing", loopType: .turnBased, checkDescription: "", backend: .claudeCode)
    other.presence = PresenceReading(presence: .busy, confidence: .reported)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/billing",
      projectName: "billing")
    state.graph.nodes = [node, other]
    #expect(state.atWork == "Marketing")
    other.worktreeBinding = WorktreeRef(
      id: "w1", repositoryPath: "/tmp/billing", worktreePath: "/tmp/elsewhere", branch: "x")
    state.graph.nodes = [node, other]
    #expect(state.atWork == nil)
  }

  @Test
  func aPaneShownAgainDoesNotRepeatItsLog() async {
    let records = NodLog.monetization.records
    let once = NodLog.monetization.transcript
    let store = TestStore(
      initialState: NodChatFeature.State(nodeID: UUID(), loopTitle: "x", loopType: .turnBased)
    ) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = NodClient(
        events: { _ in
          AsyncStream {
            $0.yield(records)
            $0.finish()
          }
        }, send: { _, _ in })
    }
    store.exhaustivity = .off
    for _ in 0..<2 {
      await store.send(.task)
      await store.finish()
    }
    #expect(store.state.transcript == once)
  }

  @Test
  func theChatKeepsRoomBesideThePanel() {
    #expect(LoopWorkspaceView.sideWidth(wanted: nil, available: 1200) == 600)
    #expect(LoopWorkspaceView.sideWidth(wanted: nil, available: 1000) == 500)
    #expect(LoopWorkspaceView.sideWidth(wanted: 2000, available: 1200) == 820)
    #expect(LoopWorkspaceView.sideWidth(wanted: 100, available: 1200) == 380)
    #expect(LoopWorkspaceView.sideWidth(wanted: 500, available: 600) == 280)
  }
}
