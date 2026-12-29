import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws each kind of tab beside the chat. PNGs are written only when
/// `/tmp/nod-chat-renders` exists, as in `NodChatRenderTests`.
@MainActor
@Suite
struct SidePanelRenderTests {
  private func render(_ name: String, configure: (inout LoopWorkspaceFeature.State) -> Void)
    async throws
  {
    let node = LoopNode(
      title: "Monetization", loopType: .goalBased, checkDescription: "", backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/billing",
      projectName: "billing")
    var chat = NodChatFeature.State(
      nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"),
      loopTitle: "Monetization", loopType: .goalBased, goal: "Every paid route enforces the cap")
    chat.transcript = NodLog.monetization.transcript
    state.nodChat = chat
    configure(&state)
    let store = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = .replaying(NodLog.monetization.records)
      $0.continuousClock = ContinuousClock()
      $0.sideDiffClient = SideDiffClient { _, _ in Self.files }
      $0.sideGitClient.branch = { _ in
        SideBranch(name: "loop/monetization", repository: "a/billing", hasRemote: true)
      }
      $0.sideServersClient = SideServersClient {
        [
          SideServer(port: 3000, program: "Vite", session: node.id, age: 5),
          SideServer(port: 8080, program: "python3", session: nil, age: 7_300),
        ]
      }
      $0.date.now = Date()
    }
    let size = CGSize(width: 1240, height: 760)
    let scoped: StoreOf<NodChatFeature>? = store.scope(state: \.nodChat, action: \.nodChat)
    let main = try #require(scoped)
    let host = NSHostingView(
      rootView: HStack(spacing: 0) {
        NodChatPaneView(store: main, projectName: "billing")
        SidePanelView(store: store) { _ in
          Color.black
        } loop: {
          Color.clear
        }
        .frame(width: 540)
      }
      .frame(width: size.width, height: size.height)
      .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    #expect(
      await eventually {
        host.cacheDisplay(in: host.bounds, to: rep)
        return NodSetupRenderTests.distinctColours(rep) > 3
      })
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("side-\(name).png"))
  }

  private nonisolated static var files: [SideDiffFile] {
    SideDiffParser.files(
      from: """
        diff --git a/Sources/Billing/Cap.swift b/Sources/Billing/Cap.swift
        --- a/Sources/Billing/Cap.swift
        +++ b/Sources/Billing/Cap.swift
        @@ -10,4 +10,5 @@ struct Cap {
           let plan: Plan
        -  let limit: Double
        +  let limitCents: Int
        +  let resetsAt: Date
         
           func allows(_ cents: Int) -> Bool {
        diff --git a/Sources/Billing/Routes.swift b/Sources/Billing/Routes.swift
        new file mode 100644
        --- /dev/null
        +++ b/Sources/Billing/Routes.swift
        @@ -0,0 +1,2 @@
        +import Vapor
        +func routes(_ app: Application) throws {}
        """)
  }

  private func side(_ kind: SidePanelTab.Kind) -> SidePanel {
    let tabs = [
      SidePanelTab(kind: .browser), SidePanelTab(kind: .terminal), SidePanelTab(kind: .diff),
      SidePanelTab(kind: .chat, title: "Why cents and not dollars?"),
    ]
    return SidePanel(
      tabs: tabs, selectedTabID: tabs.first { $0.kind == kind }?.id, isVisible: true)
  }

  @Test
  func theDiff() async throws {
    try await render("diff") { state in
      state.layout.side = side(.diff)
      var diff = SideDiffFeature.State(directory: "/tmp/billing")
      diff.files = Self.files
      diff.hasLoaded = true
      let lines = Self.files[0].hunks[0].lines
      diff.comments = [.init(path: Self.files[0].path, line: lines[2], text: "Say which currency")]
      diff.editing = .init(path: Self.files[0].path, line: lines[3], text: "")
      state.sideDiff = diff
    }
  }

  @Test
  func theSideChat() async throws {
    try await render("chat") { state in
      state.layout.side = side(.chat)
      let id = state.layout.side.selectedTab?.id ?? UUID()
      var chat = NodChatFeature.State(
        nodeID: id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Side chat",
        loopType: .goalBased)
      chat.transcript = NodLog.monetization.transcript
      state.sideChats = [chat]
    }
  }

  @Test
  func theBrowsersStart() async throws {
    try await render("browser") { $0.layout.side = side(.browser) }
  }

  @Test
  func theMenu() async throws {
    try await render("menu") {
      $0.layout.side = SidePanel(
        isVisible: true, closedChats: [SidePanelTab(kind: .chat, title: "Why cents?")])
    }
  }

  private func renderSplit(_ name: String, side: NodLog?, width: CGFloat = 1160) async throws {
    let started = Date()
    let node = LoopNode(
      title: "Nod chat workspace", loopType: .turnBased, checkDescription: "", backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: "/tmp/billing",
      projectName: "billing")
    var main = NodLog(startingAt: Date().addingTimeInterval(-200))
    main.session()
    main.user(
      "Read `README.md` and `PROTOCOL.md`, then tell me which tools you really have.", id: "u1")
    main.turn(1)
    main.say(
      NodDesignFixtures.arrivingTable + "ks | Ran `git status` once |", turn: 1, id: "m1",
      final: true)
    main.endTurn(1)
    var chat = NodChatFeature.State(
      nodeID: node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: node.title,
      loopType: .turnBased)
    chat.transcript = main.transcript
    if side != nil {
      chat.quotes = [NodQuote(title: "Why not make the text as wide as the pane?", text: "x")]
      chat.draft = "Use these two widths everywhere."
    }
    state.nodChat = chat
    let split = SidePanelTab(kind: .chat, startedAt: started, usedAt: started, fromTurn: 1)
    state.layout.side.splitChat = split
    state.isSideFocused = true
    var other = NodChatFeature.State(
      nodeID: split.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Side chat",
      loopType: .turnBased)
    other.side = NodSideContext(knowsUpTo: started)
    other.transcript = side?.transcript ?? NodTranscript()
    state.sideChats = [other]
    let store = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.continuousClock = ContinuousClock()
    }
    let scoped: StoreOf<NodChatFeature>? = store.scope(state: \.nodChat, action: \.nodChat)
    let mainStore = try #require(scoped)
    let host = NSHostingView(
      rootView: NodSplitView(store: store) {
        NodChatPaneView(store: mainStore, projectName: "billing")
          .environment(
            \.nodGraphSlots,
            NodGraphSlots(sideMarks: [
              NodSideMark(id: UUID(), turn: 1, messages: 2),
              NodSideMark(id: UUID(), turn: 1, messages: 1, state: .working),
              NodSideMark(id: UUID(), turn: 1, messages: 1, state: .needsYou),
            ]))
      }
      .frame(width: width, height: 800)
      .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(x: 0, y: 0, width: width, height: 800)
    let window = NSWindow(
      contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    #expect(
      await eventually {
        host.layoutSubtreeIfNeeded()
        return window.firstResponder is NSTextView
      }, "the side chat's message box has the keyboard")
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    guard FileManager.default.fileExists(atPath: "/tmp/nod-chat-renders") else { return }
    try rep.representation(using: .png, properties: [:])?
      .write(to: URL(fileURLWithPath: "/tmp/nod-chat-renders/\(name).png"))
  }

  @Test
  func aSideChatJustOpened() async throws { try await renderSplit("split-new", side: nil) }

  @Test
  func aSideChatWithAnAnswer() async throws {
    var log = NodLog(startingAt: Date())
    log.session()
    log.user("Why not make the text as wide as the pane?", id: "s1")
    log.turn(1)
    log.say(
      """
      Because long lines are hard to follow back. At 15 px, an 860 px line holds about 120 characters.

      So I would keep one width:

      - **Everything** stops at \(Int(NodTokens.Width.block)) px, so all edges line up.
      - **Wide tables and long lines of code** scroll sideways inside it.
      """, turn: 1, id: "a1", final: true)
    log.endTurn(1)
    try await renderSplit("split-answer", side: log)
  }

  @Test
  func aSideChatInANarrowWindow() async throws {
    try await renderSplit("split-narrow", side: nil, width: 600)
  }

  @Test
  func theMenuOfSideChats() async throws {
    let now = Date()
    let host = NSHostingView(
      rootView: NodSideChatMenu(
        chats: [
          SidePanelTab(kind: .chat, title: "Why not make the text as wide", usedAt: now),
          SidePanelTab(
            kind: .chat, title: "Does Copilot support effort",
            usedAt: now.addingTimeInterval(-86_400)),
        ], onNew: {}, onOpen: { _ in }
      ).environment(\.colorScheme, .dark))
    host.frame = CGRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    guard FileManager.default.fileExists(atPath: "/tmp/nod-chat-renders") else { return }
    try rep.representation(using: .png, properties: [:])?
      .write(to: URL(fileURLWithPath: "/tmp/nod-chat-renders/split-menu.png"))
  }
}
