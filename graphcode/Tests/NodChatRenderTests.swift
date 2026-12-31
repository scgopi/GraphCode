import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the chat pane headless, the way a reviewer sees it. Every run lays each state out
/// and checks something was drawn; PNGs are written only when `/tmp/nod-chat-renders`
/// exists (`mkdir` it, run the suite, look) — environment variables do not reach the test
/// runner through `xcodebuild test`.
@MainActor
@Suite
struct NodChatRenderTests {
  private static let outputDirectory = URL(fileURLWithPath: "/tmp/nod-chat-renders")

  private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ view: V)
    async throws
  {
    let host = NSHostingView(
      rootView: view.frame(width: width, height: height).environment(\.colorScheme, .dark))
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(rep.pixelsWide >= Int(width))
    guard FileManager.default.fileExists(atPath: Self.outputDirectory.path) else { return }
    let png = try #require(rep.representation(using: .png, properties: [:]))
    try png.write(to: Self.outputDirectory.appendingPathComponent("\(name).png"))
  }

  private func store(_ log: NodLog, configure: (inout NodChatFeature.State) -> Void = { _ in })
    -> StoreOf<NodChatFeature>
  {
    var state = NodChatFeature.State(
      nodeID: UUID(), loopTitle: "Monetization", loopType: .goalBased,
      branch: "loop/monetization",
      goal: "Done when every paid route enforces the cap and swift test passes")
    state.transcript = log.transcript
    configure(&state)
    return Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
    }
  }

  @Test
  func theReadingColumn() async throws {
    try await render(
      "1-pane-running", width: 900, height: 1100,
      NodChatPaneView(store: store(.monetization), projectName: "graphcode"))
  }

  @Test(arguments: [
    "sent-1-during-a-tool", "sent-2-while-it-writes", "sent-3-two-quickly", "sent-4-of-a-loop",
    "sent-5-beside-the-queue", "sent-6-a-loop-between-two",
  ])
  func whatIsSentLooksSent(_ name: String) async throws {
    var log = NodLog(startingAt: Date().addingTimeInterval(-90))
    log.session()
    log.user("Block the export once the usage cap is reached.", id: "u1")
    log.turn(1)
    log.say("I'll look at how the export counts usage first.", turn: 1, id: "a1")
    log.pass(20)
    if name == "sent-2-while-it-writes" {
      log.say(
        "The export route reads the counter before it writes the file, so", turn: 1, id: "a2",
        final: false)
    } else {
      log.tool("b1", turn: 1, tool: "Bash", title: "swift test --filter UsageCap", status: nil)
    }
    if name == "sent-4-of-a-loop" {
      log.user(
        "[graphcode] Pricing: the free tier is 50 exports a month now.", id: "m1",
        delivery: "steer")
    } else {
      log.user("Use the **fixture clock**, not `Date()`.", id: "s1", delivery: "steer")
    }
    if name == "sent-6-a-loop-between-two" {
      log.user(
        "[graphcode] Pricing: the free tier is 50 exports a month now.", id: "m1",
        delivery: "steer")
      log.user("Name the tier in the error text.", id: "s2", delivery: "steer")
    }
    if name == "sent-3-two-quickly" {
      log.user("And keep the old error text.", id: "s2", delivery: "steer")
    }
    if name == "sent-5-beside-the-queue" {
      log.user("Then write the release note.", id: "q1")
      log.user("Then open the pull request.", id: "q2")
    }
    try await render(
      name, width: 900, height: 620,
      NodChatPaneView(store: store(log), projectName: "graphcode"))
  }

  private func answer(_ text: String, final: Bool = true) -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-12))
    log.session()
    log.user("Audit the chat pane and show me every kind of Markdown you can draw.", id: "u1")
    log.turn(1)
    log.say(text, turn: 1, id: "m1", final: final)
    if final { log.endTurn(1) }
    return log
  }

  @Test(arguments: [("wide", 940, 2760), ("narrow", 420, 3900)])
  func everyMarkdownElement(_ name: String, _ width: Int, _ height: Int) async throws {
    try await render(
      "md-\(name)", width: CGFloat(width), height: CGFloat(height),
      NodChatPaneView(
        store: store(answer(NodDesignFixtures.everything)) { $0.goal = nil },
        projectName: "graphcode"))
  }

  @Test(arguments: [("wide", 940, 1900), ("narrow", 420, 2300)])
  func everyTable(_ name: String, _ width: Int, _ height: Int) async throws {
    try await render(
      "tables-\(name)", width: CGFloat(width), height: CGFloat(height),
      NodChatPaneView(
        store: store(answer(NodDesignFixtures.tables)) { $0.goal = nil }, projectName: "graphcode"))
  }

  @Test
  func aTableOpenedWide() async throws {
    let markdown = NodMarkdown(NodDesignFixtures.tables, style: NodMarkdownStyle())
    let tables = markdown.blocks.compactMap { block -> NodTable? in
      if case .table(let table) = block.content { return table } else { return nil }
    }
    try await render(
      "table-opened", width: 1240, height: 620,
      NodWideTableView(table: try #require(tables.first), title: "A normal table") {})
  }

  @Test
  func anAnswerStillArriving() async throws {
    let table = answer(NodDesignFixtures.arrivingTable, final: false)
    let code = answer(NodDesignFixtures.arrivingCode, final: false)
    try await render(
      "md-arriving", width: 1240, height: 620,
      HStack(spacing: 1) {
        NodChatPaneView(store: store(table) { $0.goal = nil }, projectName: "graphcode")
        NodChatPaneView(store: store(code) { $0.goal = nil }, projectName: "graphcode")
      })
  }

  @Test
  func whatAutoModeDecided() async throws {
    var log = NodLog()
    log.session()
    log.user("fix the build", id: "u1")
    log.turn(1)
    log.decided("git status --short", decision: "allow", reason: "Only reads.")
    log.tool("c1", turn: 1, tool: "Bash", title: "git status --short", status: "ok")
    log.decided(
      "npx some-unrelated-tool --install", decision: "deny", reason: "Not part of this task.")
    log.say("The build is fixed.", turn: 1, id: "m1")
    log.endTurn(1)
    try await render(
      "11-auto-decisions", width: 900, height: 480,
      NodChatPaneView(store: store(log), projectName: "graphcode"))
  }

  @Test
  func theStepsOfATurn() async throws {
    var log = NodLog(startingAt: Date().addingTimeInterval(-120))
    log.session()
    log.user("Read `README.md` and `PROTOCOL.md`, then run the tests.", id: "u1")
    log.turn(1)
    log.tool("a", turn: 1, tool: "Read", title: "Read README.md", summary: "146 lines", ms: 200)
    log.tool("b", turn: 1, tool: "Read", title: "Read PROTOCOL.md", summary: "146 lines", ms: 200)
    log.tool(
      "c", turn: 1, tool: "Bash", title: "git status --short", summary: "2 files changed",
      output: " M graphcode/Sources/Features/App/GraphcodeCommands.swift\n"
        + " M graphcode/Sources/Features/Nod/NodStyle.swift", ms: 300)
    log.decided("make check", decision: "allow", reason: "Part of this task")
    log.tool("d", turn: 1, tool: "Bash", title: "make check", summary: "Passed", ms: 16_800)
    log.say("Both are read.", turn: 1, id: "m1")
    log.tool("e", turn: 1, tool: "Read", title: "Read NodStyle.swift", summary: "94 lines", ms: 90)
    log.tool(
      "f", turn: 1, tool: "Bash", title: "make test", status: "error", summary: "exit 65",
      output: (1...218).map { "Test Case \($0) passed" }.joined(separator: "\n")
        + "\nNodStyle.swift:29:14: error: invalid redeclaration of 'columnWidth'\n** TEST FAILED **",
      ms: 24_100)
    log.say(
      "I declared the width twice. Removing the old line and running the tests again.", turn: 1,
      id: "m2")
    log.tool("g", turn: 1, tool: "Edit", title: "Edit NodStyle.swift", ms: 100)
    log.tool("h", turn: 1, tool: "Bash", title: "make test", status: nil)
    try await render(
      "act-steps", width: 940, height: 900,
      NodChatPaneView(
        store: store(log) { $0.folds = ["1.act:tool:a": true, "1.tool:c": true] },
        projectName: "graphcode"))
  }

  @Test
  func theGoalHeaderOpenWithAToolCardOpen() async throws {
    let pane = NodChatPaneView(
      store: store(.monetization) {
        $0.isGoalExpanded = true
        $0.folds = ["1.act:tool:c1": true, "1.tool:c3": true]
      }, projectName: "graphcode")
    try await render("2-goal-open-tool-open", width: 900, height: 1300, pane)
  }

  @Test
  func aLongTurnFoldsIntoAWorkBlock() async throws {
    var log = NodLog()
    log.session()
    log.user("Fix /export and add a test that hits the limit.", id: "u1")
    log.turn(4)
    log.say(
      "`ExportRoute` is registered before `UsageGate`. Moving it into the paid group and adding `testExportBlocksPastCap`.",
      turn: 4, id: "m1")
    for (index, file) in ["UsageGate.swift", "Routes.swift", "ExportRoute.swift"].enumerated() {
      log.tool(
        "r\(index)", turn: 4, tool: "Read", title: "Read \(file)", summary: "84 lines", ms: 300)
    }
    log.tool("s1", turn: 4, tool: "Grep", title: "Search \"paid\"", summary: "9 hits", ms: 400)
    log.tool("e1", turn: 4, tool: "Edit", title: "Edit Routes.swift", summary: "+3 −1", ms: 50)
    log.tool(
      "e2", turn: 4, tool: "Edit", title: "Edit UsageCapTests.swift", summary: "+22", ms: 50)
    log.hunk(
      "h2", turn: 4, file: "Tests/UsageCapTests.swift",
      header: "@@ 18,4 @@ testExportBlocksPastCap",
      diff: """
        + for _ in 0..<50 { try await app.export(user) }
        + let res = try await app.export(user)
        + XCTAssertEqual(res.status, .paymentRequired)
        """, added: 3, removed: 0)
    log.tool("b1", turn: 4, tool: "Bash", title: "swift test --filter UsageCap", status: nil)
    log.user("use the fixture clock, not Date()", id: "u2", delivery: "steer")
    log.user("also log when a request is blocked", id: "u3")
    log.usage(cost: 1.18, context: 0.44)

    try await render(
      "3-work-folded", width: 900, height: 900,
      NodChatPaneView(store: store(log), projectName: "graphcode"))
    try await render(
      "4-work-open-commenting", width: 900, height: 1100,
      NodChatPaneView(
        store: store(log) {
          $0.folds = ["4.act:tool:r0": true]
          $0.commentingHunkID = "h2"
          $0.hunkComment = "use 51 so it's past the cap"
        }, projectName: "graphcode"))
  }

  @Test
  func cardsMetResolvedAndForking() async throws {
    var log = NodLog.monetization
    log.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"])
    log.add("hunkResolved", ["hunkID": "h1", "decision": "accept"])
    log.add(
      "toolResult", ["callID": "c4", "status": "ok", "summary": "exit 0", "durationMs": 9000])
    log.say(
      "Two ways to gate /export: move it into the paid group, or check the cap inside the handler.",
      turn: 2, id: "m3")
    log.goalCheck(
      turn: 2, met: true,
      clauses: [
        ("Every paid route goes through UsageGate", true, "4 / 4 routes"),
        ("swift test passes", true, "31 tests pass"),
      ])
    log.endTurn(2, files: 2, added: 25, removed: 1)
    try await render(
      "5-goal-holds-fork-menu", width: 900, height: 1500,
      NodChatPaneView(
        store: store(log) { $0.forkMenuMessageID = "m3" }, projectName: "graphcode"))
  }

  @Test
  func theComposerWithAttachmentsAndItsMenus() async throws {
    let idle = store(NodLog()) {
      $0.attachments = [
        NodAttachment(kind: .file, reference: "/repo/UsageGate.swift"),
        NodAttachment(kind: .image, reference: "/tmp/banner.png"),
        NodAttachment(kind: .loopTranscript, reference: UUID().uuidString, label: "Pricing"),
      ]
      $0.draft = "Make the upgrade banner match this screenshot, using the limits from Pricing."
    }
    let slash = store(.monetization) { $0.draft = "/" }
    let mention = store(.monetization) {
      $0.draft = "Check that @bi"
      $0.mentionCandidates = [
        NodMention(
          title: "Billing UI",
          kind: .loop(id: UUID(), isRunning: true, detail: "Turn · running")),
        NodMention(
          title: "Billing migration",
          kind: .loop(id: UUID(), isRunning: false, detail: "Composite · done 3d")),
        NodMention(title: "BillingBanner.swift", kind: .file(path: "App/BillingBanner.swift")),
      ]
    }
    let column = VStack(spacing: 24) {
      NodComposerView(store: idle).padding(.top, 10)
      NodComposerView(store: slash).padding(.top, 250)
      NodComposerView(store: mention).padding(.top, 170)
    }
    .padding(20)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("7-composer", width: 720, height: 700, column)
  }

  /// Design 2's composer grows with the draft up to five lines, then scrolls.
  @Test
  func theComposerGrowsToFiveLines() async throws {
    let two = store(.monetization) {
      $0.draft =
        "Fix /export and add a test that hits the limit.\nAlso log when a request is blocked."
    }
    let seven = store(.monetization) {
      $0.draft = (1...7).map { "Line \($0) of a long instruction for Nod." }.joined(separator: "\n")
    }
    let column = VStack(spacing: 24) {
      NodComposerView(store: two)
      NodComposerView(store: seven)
    }
    .padding(20)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("10-composer-lines", width: 720, height: 360, column)
  }

  @Test
  func theGraphLayerSlots() async throws {
    var log = NodLog.monetization
    log.goalCheck(turn: 2, met: true, clauses: [("Every paid route is capped", true, "4 / 4")])
    let placeholder = { (text: String) in
      AnyView(
        Text(text)
          .font(.system(size: 12))
          .foregroundStyle(NodStyle.actionInk)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .overlay(
            RoundedRectangle(cornerRadius: 8)
              .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
              .foregroundStyle(NodStyle.actionInk)))
    }
    let slots = NodGraphSlots(
      goalLine: { placeholder("goalLine") },
      afterTurn: { placeholder("afterTurn \($0)") },
      aboveComposer: { placeholder("aboveComposer") },
      inboundMessage: { message, _ in
        message.id == "u1" ? placeholder("inboundMessage: \(message.text)") : nil
      },
      afterGoalCheck: { $0.met ? placeholder("afterGoalCheck: handoff offer") : nil })
    try await render(
      "8-graph-slots", width: 900, height: 1500,
      NodChatPaneView(store: store(log), projectName: "graphcode")
        .environment(\.nodGraphSlots, slots))
  }

  /// The slots as `LoopWorkspaceView` installs them: the context strip, Billing UI's mail
  /// with Nod's draft, the editable plan, and the handoff offer under the held goal.
  @Test
  func theGraphLayerAsTheWorkspaceInstallsIt() async throws {
    let store = Store(initialState: NodGraphLayerFixture.workspace()) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = .replaying(NodGraphLayerFixture.log.records)
    }
    let scoped: StoreOf<NodChatFeature>? = store.scope(state: \.nodChat, action: \.nodChat)
    let chat = try #require(scoped)
    try await render(
      "9-graph-layer-wired", width: 900, height: 1700,
      NodChatPaneView(store: chat, projectName: "repo")
        .environment(\.nodGraphSlots, .workspace(store, chat: chat)))
  }
}
