import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// The whole workspace with chats in tabs of their own. PNGs are written only when
/// `/tmp/nod-chat-renders` exists, as in `NodChatRenderTests`.
@MainActor
@Suite
struct NodChatTabRenderTests {
  private func log(_ question: String, _ answer: String, ended: Bool) -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-90))
    log.session()
    log.user(question, id: "s1")
    log.turn(1)
    log.say(answer, turn: 1, id: "a1", final: ended)
    if ended { log.endTurn(1) }
    return log
  }

  private func chat(_ id: UUID, _ log: NodLog?) -> NodChatFeature.State {
    var chat = NodChatFeature.State(
      nodeID: id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Side chat",
      loopType: .turnBased)
    chat.side = NodSideContext()
    chat.transcript = log?.transcript ?? NodTranscript()
    return chat
  }

  private func state(selecting index: Int) -> LoopWorkspaceFeature.State {
    let node = LoopNode(
      title: "Nod chat workspace", loopType: .turnBased, checkDescription: "", backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/billing",
      projectName: "billing")
    var main = NodChatFeature.State(
      nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: node.title,
      loopType: .turnBased)
    main.transcript = NodLog.monetization.transcript
    state.nodChat = main

    var asks = log("Push the branch when the tests pass", "They pass.", ended: false)
    asks.ask("ask1", subject: "git push", reason: "It leaves this Mac")
    let logs: [NodLog?] = [
      log("Why cents and not dollars?", "Because of rounding.", ended: true),
      log("Rename Cap to SpendCap everywhere", "I look for its uses first.", ended: false),
      asks, nil,
    ]
    for log in logs {
      let tab = SidePanelTab(kind: .chat)
      state.layout.tabs.append(TabLayout(chat: tab))
      state.sideChats.append(chat(tab.id, log))
    }
    state.layout.selectedTabID = state.layout.tabs[index].id
    return state
  }

  private func show(
    _ state: LoopWorkspaceFeature.State, size: CGSize, started: LockIsolated<[UUID]> = .init([])
  ) -> (NSWindow, StoreOf<LoopWorkspaceFeature>) {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("chat-tab-render-\(UUID())", isDirectory: true)
    let store = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.sideChatClient = SideChatClient(
        start: { launch in started.withValue { $0.append(launch.id) } }, stop: { _ in },
        finish: { _ in }, isRunning: { _ in false }, discard: { _ in })
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: directory)
      $0.orchestratorClient.send = { _ in }
      $0.continuousClock = ContinuousClock()
      $0.date = .init { Date() }
    }
    let host = NSHostingView(
      rootView: LoopWorkspaceView(store: store)
        .frame(width: size.width, height: size.height)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    return (window, store)
  }

  private func save(_ view: NSView, _ name: String) throws {
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("chat-tab-\(name).png"))
  }

  @Test(arguments: [(1, 1240.0, "answer"), (4, 1240, "new"), (3, 1240, "asks"), (1, 620, "narrow")])
  func theTabStrip(_ index: Int, _ width: Double, _ name: String) async throws {
    let (window, _) = show(state(selecting: index), size: CGSize(width: width, height: 760))
    let view = try #require(window.contentView)
    #expect(
      await eventually {
        view.layoutSubtreeIfNeeded()
        return window.firstResponder is NSTextView
      }, "the chat's message box has the keyboard")
    try await Task.sleep(for: .milliseconds(400))
    try save(view, name)
  }

  @Test
  func theButtonsMenu() throws {
    for opensChat in [true, false] {
      let host = NSHostingView(
        rootView: NodNewTabMenu(opensChat: opensChat, onChat: {}, onTerminal: {})
          .environment(\.colorScheme, .dark))
      host.appearance = NSAppearance(named: .darkAqua)
      host.frame = CGRect(origin: .zero, size: host.fittingSize)
      try save(host, "menu-\(opensChat ? "chat" : "shell")")
    }
  }

  @Test(arguments: [LoopState.awaitingInput, .running, nil])
  func aNarrowTabStaysOneLine(_ state: LoopState?) {
    let tab = NSHostingController(
      rootView: TabPillView(
        title: "Push the branch when the tests pass", state: state, isSelected: true,
        shortcutHint: "⌘4", onSelect: {}, onClose: {}))
    let wide = tab.sizeThatFits(in: CGSize(width: 400, height: 200)).height
    for width in stride(from: 92.0, to: 260, by: 7) {
      #expect(tab.sizeThatFits(in: CGSize(width: width, height: 200)).height == wide)
    }
  }

  @Test
  func onlyTheOneOnScreenIsStarted() async throws {
    var state = state(selecting: 0)
    state.sideChats = []
    let started = LockIsolated<[UUID]>([])
    let (window, store) = show(state, size: CGSize(width: 1240, height: 760), started: started)
    try await Task.sleep(for: .milliseconds(300))
    #expect(started.value.isEmpty)
    let second = state.layout.tabs[2].id
    store.send(.tabSelected(second))
    #expect(
      await eventually {
        window.contentView?.layoutSubtreeIfNeeded()
        return started.value == [second]
      })
  }

  @Test
  func theKeyboardFollowsOpeningAndClosing() async throws {
    var state = state(selecting: 0)
    state.sideChats = []
    state.layout = .defaultLayout(forNode: state.node.id)
    let (window, store) = show(state, size: CGSize(width: 1240, height: 760))
    func box() -> NSTextView? {
      window.contentView?.layoutSubtreeIfNeeded()
      return window.firstResponder as? NSTextView
    }
    #expect(await eventually { box() != nil })
    let main = box()
    store.send(.newTabButtonTapped)
    #expect(await eventually { box().map { $0 !== main } ?? false }, "the new chat's box")
    let (first, firstTab) = (box(), store.layout.selectedTabID)
    store.send(.newTabButtonTapped)
    #expect(await eventually { box().map { $0 !== main && $0 !== first } ?? false })
    let (second, secondTab) = (box(), store.layout.selectedTabID)
    for (tab, expected) in [
      (firstTab, first), (state.layout.tabs[0].id, main), (secondTab, second), (firstTab, first),
    ] {
      store.send(.tabSelected(tab))
      #expect(await eventually { box() === expected })
      try await Task.sleep(for: .milliseconds(150))
      #expect(box() === expected, "a chat behind it does not take the keyboard")
    }
    store.send(.tabClosed(secondTab))
    store.send(.tabClosed(store.layout.selectedTabID))
    #expect(await eventually { box() === main }, "the main chat's box again")
  }
}
