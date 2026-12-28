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
    }
    let size = CGSize(width: 1240, height: 760)
    let scoped: StoreOf<NodChatFeature>? = store.scope(state: \.nodChat, action: \.nodChat)
    let main = try #require(scoped)
    let host = NSHostingView(
      rootView: HStack(spacing: 0) {
        NodChatPaneView(store: main, projectName: "billing")
        SidePanelView(store: store) { _ in Color.black }.frame(width: 540)
      }
      .frame(width: size.width, height: size.height)
      .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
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
}
