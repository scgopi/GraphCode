import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// The message box, the states a chat can be in, and searching it, as the design draws them.
@MainActor
@Suite
struct NodStatesRenderTests {
  private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ view: V)
    async throws
  {
    let host = NSHostingView(
      rootView: view.frame(width: width, height: height).environment(\.colorScheme, .dark))
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    for _ in 0..<3 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(rep.pixelsWide >= Int(width))
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    let png = try #require(rep.representation(using: .png, properties: [:]))
    try png.write(to: folder.appendingPathComponent("\(name).png"))
  }

  func store(_ log: NodLog, configure: (inout NodChatFeature.State) -> Void = { _ in })
    -> StoreOf<NodChatFeature>
  {
    var state = NodChatFeature.State(
      nodeID: UUID(), loopTitle: "Nod chat workspace", loopType: .goalBased,
      branch: "nod-chat-workspace", goal: "The side panel opens from the keyboard and is documented"
    )
    state.transcript = log.transcript
    configure(&state)
    return Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
      $0.nodFiles.list = { _ in [] }
    }
  }

  private func log(ending: Bool = true, startedAgo: TimeInterval = 740) -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-startedAgo))
    log.session(model: "claude-opus-4-5")
    log.user("Is `Option-Command-B` free? If it is, bind it to the side panel.", id: "u1")
    log.turn(1)
    log.tool(
      "t1", turn: 1, tool: "Read", title: "Read Shortcuts.swift", ms: 200)
    log.tool(
      "t2", turn: 1, tool: "Bash", title: "swift test --filter Shortcuts", summary: "exit 0",
      output: "42 tests passed", ms: 16_800)
    log.say("It is free, and it now opens the side panel.", turn: 1, id: "m1")
    if ending { log.endTurn(1) }
    return log
  }

  private var mentions: [NodMention] {
    [
      NodMention(
        title: "permissions",
        kind: .loop(id: UUID(), isRunning: true, detail: "Running, checking the Keychain")),
      NodMention(
        title: "Loops Article",
        kind: .loop(id: UUID(), isRunning: false, detail: "Finished, adds its transcript")),
    ]
  }

  private let from = LoopNode(title: "permissions")
  private let me = LoopNode(title: "Nod chat workspace")
  private let to = LoopNode(title: "Loops Article")

  private func graph(handsIn: Bool = true) -> LoopGraph {
    LoopGraph(
      scope: LoopGraphScope(projectPath: "/repo", name: "repo"), nodes: [from, me, to],
      edges: [LoopEdge(from: me.id, to: to.id, kind: .handoff)]
        + (handsIn ? [LoopEdge(from: from.id, to: me.id, kind: .handoff)] : []))
  }

  private var context: NodGraphContext { NodGraphContext(nodeID: me.id, in: graph()) }

  private func signInModel(refuses: Bool = false) -> NodSetupModel {
    var settings = NodSettings()
    return NodSetupModel(
      credentials: .inMemory(),
      deviceFlow: CopilotDeviceFlow(clientID: "app", transport: { _ in (Data(), 500) }),
      readSettings: { settings }, writeSettings: { settings = $0 }, openURL: { _ in },
      claudeCodeSignInFound: { false }, copilotCLISignInFound: { false },
      isKeyRejected: { _ in refuses })
  }

  private func pane(_ store: StoreOf<NodChatFeature>) -> some View {
    NodChatPaneView(store: store, projectName: "graphcode")
      .environment(
        \.nodGraphSlots,
        NodGraphSlots(goalLine: {
          AnyView(
            NodGoalLine(
              chat: store, context: context, onOpenLoop: { _ in }, onRestart: {},
              onShowInGraph: {}))
        }))
  }

  @Test
  func theMessageBox() async throws {
    let idle = store(NodLog()) {
      $0.attachments = [
        NodAttachment(kind: .file, reference: "/repo/UsageGate.swift"),
        NodAttachment(kind: .image, reference: "/tmp/banner.png"),
        NodAttachment(kind: .loopTranscript, reference: UUID().uuidString, label: "Pricing"),
      ]
      $0.draft = "Make the upgrade banner match this screenshot, using the limits from Pricing."
    }
    var working = log()
    working.user("Then update the shortcuts page.", id: "u2")
    working.turn(2)
    working.user("Use the same name everywhere", id: "u3")
    working.user("Run the whole test suite once more", id: "u4")
    let running = store(working)
    let docked = NodPaneFocus(isActive: false, isSplit: true)
    let column = VStack(spacing: 24) {
      NodComposerView(store: store(log()))
      NodComposerView(store: idle)
      NodComposerView(store: running)
      NodComposerView(store: idle, droppedCount: 2)
      NodComposerView(store: running).environment(\.nodPaneFocus, docked)
    }
    .frame(width: NodTokens.Width.block)
    .padding(40)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("box", width: 940, height: 800, column)
    try await render(
      "box-narrow", width: 380, height: 160,
      NodComposerView(store: store(log()), pane: CGSize(width: 380, height: 600)).padding(8))
  }

  @Test
  func theMenusOfTheMessageBox() async throws {
    let files = NodFileIndex(
      directory: "/repo",
      paths: ["Sources/NodStyle.swift", "Sources/NodPaneView.swift", "docs/PermissionNotes.md"])
    let column = VStack(spacing: 24) {
      NodComposerView(store: store(log()) { $0.draft = "/" }).padding(.top, 330)
      NodComposerView(
        store: store(log()) {
          $0.draft = "Check @p"
          $0.mentionCandidates = mentions
          $0.files = files
          $0.menuIndex = 1
        }
      ).padding(.top, 240)
      NodComposerView(store: store(log()) { $0.draft = "Check @zzz" }).padding(.top, 50)
    }
    .frame(width: NodTokens.Width.block)
    .padding(40)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("box-menus", width: 940, height: 1100, column)
    try await render(
      "box-attach-menu", width: 340, height: 180,
      NodAttachMenu(loops: mentions, onChoose: { _ in }).padding(20))
  }

  @Test
  func aNewChatAndOneThatIsStarting() async throws {
    var new = NodLog()
    new.session()
    try await render(
      "state-new", width: 900, height: 600, pane(store(new) { $0.mentionCandidates = mentions }))
    try await render("state-starting", width: 900, height: 600, pane(store(NodLog())))
  }

  @Test
  func thePersonsOwnInstructions() async throws {
    let files: [[String: Any]] = [
      ["path": "/Users/ann/.graphcode/AGENTS.md"],
      [
        "path": "/Users/ann/.claude/CLAUDE.md",
        "problem": "Too long: only the first 40,000 characters are used.",
      ],
      [
        "path": "/Users/ann/.copilot/copilot-instructions.md",
        "problem": "Not used: it cannot be read.", "isUnused": true,
      ],
    ]
    for (name, files) in [("instructions", Array(files.prefix(1))), ("instructions-odd", files)] {
      var new = NodLog(startingAt: Date().addingTimeInterval(-740))
      new.add(
        "sessionStarted",
        [
          "engine": "claude", "model": "claude-opus-5-5", "conversationID": "c", "resumed": false,
          "instructions": files,
        ])
      try await render("\(name)-new", width: 900, height: 600, pane(store(new)))
      new.user("Is the shortcut free?", id: "u1")
      new.turn(1)
      new.say("It is free.", turn: 1, id: "m1")
      new.endTurn(1)
      try await render("\(name)-chat", width: 900, height: 600, pane(store(new)))
      try await render("\(name)-narrow", width: 380, height: 600, pane(store(new)))
    }
  }

  @Test
  func aChatThatWasStopped() async throws {
    var stopped = log(ending: false)
    stopped.add(
      "turnEnded", ["turn": 1, "filesChanged": 2, "added": 9, "removed": 1, "stopped": true])
    try await render("state-stopped", width: 900, height: 600, pane(store(stopped)))
    var cut = log(ending: false)
    cut.user("Then write the release note.", id: "waits")
    cut.add(
      "turnEnded",
      ["turn": 1, "filesChanged": 2, "added": 9, "removed": 1, "stopped": true, "cut": true])
    cut.session()
    try await render("state-cut", width: 900, height: 600, pane(store(cut)))
    cut.turn(2, origin: "steer")
    cut.say("The type and its test are there. What is left is the shortcut.", turn: 2, id: "on")
    try await render("state-carried-on", width: 900, height: 600, pane(store(cut)))
  }

  @Test
  func whatStandsInTheWay() async throws {
    var signedOut = log()
    signedOut.failure("signInExpired", "Invalid API key")
    var full = log()
    full.offers("startFresh")
    full.failure("contextFull", "Nod could not make room in this chat.")
    var cap = log()
    cap.failure("spendCap", "This run reached its $5.00 limit.")
    var lost = log()
    lost.failure("engineError", "API Error: Connection error (ECONNRESET)")
    for (name, log) in [
      ("signed-out", signedOut), ("full", full), ("cap", cap), ("error", lost),
    ] {
      try await render("state-\(name)", width: 900, height: 600, pane(store(log)))
    }
  }

  @Test
  func signingIn() async throws {
    func view(_ engine: NodEngine, _ model: NodSetupModel) -> some View {
      NodSignInView(model: model, engine: engine, onSignedIn: {}, onLater: {})
    }
    let waiting = signInModel()
    waiting.copilotPhase = .waiting(
      .init(
        deviceCode: "d", userCode: "WDJB-MJHT",
        verificationURL: URL(filePath: "/"), expiresAt: Date() + 900, interval: .seconds(5)))
    try await render("signin-copilot", width: 900, height: 600, view(.copilotSDK, waiting))
    let rejected = signInModel(refuses: true)
    rejected.apiKeyDraft = "sk-ant-api03-not-a-real-key-0000"
    #expect(await rejected.checkAndSaveAPIKey() == false)
    try await render("signin-key", width: 900, height: 600, view(.claudeAgentSDK, signInModel()))
    try await render("signin-key-refused", width: 900, height: 600, view(.claudeAgentSDK, rejected))
  }

  @Test(arguments: [("wide", 1000), ("narrow", 420)])
  func theGoalLineOpened(_ name: String, _ width: Int) async throws {
    var log = log()
    log.goalCheck(
      turn: 1, met: false,
      clauses: [
        ("The shortcut opens and closes the panel", true, "Tried it twice in the running app"),
        ("All tests pass", true, "42 tests passed, 16.8s"),
        ("The shortcut is on the shortcuts page", false, "docs/shortcuts.md does not mention it"),
      ])
    try await render(
      "goal-\(name)", width: CGFloat(width), height: 700, pane(store(log)))
    try await render(
      "goal-open-\(name)", width: CGFloat(width), height: 800,
      pane(store(log) { $0.isGoalExpanded = true }))
  }

  @Test
  func cardsFromOtherLoops() async throws {
    func inbound(_ text: String, handsIn: Bool) throws -> NodInboundMail {
      var log = NodLog()
      log.user(text, id: "u1")
      log.turn(1)
      var message = try #require(log.transcript.turns.first?.prompt)
      message.fromNodeID = from.id
      return try #require(
        NodInboundMail.classify(message, nodeID: me.id, in: graph(handsIn: handsIn)))
    }
    let mail = try inbound(
      "Is `Option-Command-P` still free? I want to use it for the permission mode.",
      handsIn: false)
    let work = try inbound(
      "The Keychain rules are done. Continue with the settings page.", handsIn: true)
    var log = log()
    log.add(
      "mailDraft", ["draftID": "d1", "toNodeID": from.id.uuidString, "text": "Yes, it is free."])
    let draft = log.transcript.turns.flatMap(\.items).lazy.compactMap { item in
      if case .mailDraft(let draft) = item { return draft } else { return nil }
    }.first
    log.goalCheck(
      turn: 1, met: true, clauses: [("The side panel opens with Option-Command-B.", true, nil)])
    let check = try #require(log.transcript.lastGoalCheck)
    let offer = try #require(NodHandoffOffer.make(check: check, nodeID: me.id, in: graph()))
    let column = VStack(spacing: 20) {
      NodInlineMailCard(
        mail: mail, draft: draft, receivedAt: Date(), onSendReply: { _, _ in },
        onAnswerMyself: { _ in }, onOpenTranscript: { _ in })
      NodInlineMailCard(
        mail: mail, draft: draft, receivedAt: Date(), repliedAt: Date(),
        onSendReply: { _, _ in }, onAnswerMyself: { _ in }, onOpenTranscript: { _ in })
      NodInlineMailCard(
        mail: work, draft: nil, receivedAt: Date(), onSendReply: { _, _ in },
        onAnswerMyself: { _ in }, onOpenTranscript: { _ in })
      NodHandoffOfferView(offer: offer, onHandOff: { _ in }, onDismiss: {})
      NodHandedOnLine(handedOn: NodHandedOn(targets: ["Loops Article"], at: Date()))
      ForEach([false, true], id: \.self) { isOpen in
        if let sent = sent(to: from.id, isUnconfirmed: isOpen) {
          NodStepRow(
            step: NodStep(id: "sent", kind: .sent(sent)), isOpen: isOpen, place: NodFramePlace(),
            store: Store(
              initialState: NodChatFeature.State(
                nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
            ) { NodChatFeature() },
            recipient: "Loops Article", showsAll: .constant(false), onToggle: {})
        }
      }
      if let draft {
        NodMailDraftCardView(draft: draft, onSend: {})
        NodMailDraftCardView(draft: draft, isSent: true, onSend: {})
      }
    }
    .frame(width: NodTokens.Width.block).padding(40)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("cards-loops", width: 940, height: 1240, column)
  }

  @Test
  func messageButtonsAndDividers() async throws {
    let markdown = NodMarkdown("Is `Option-Command-B` free?", style: NodMarkdownStyle())
    let message = NodTranscript.Message(id: "m", text: "It is free.", isFinal: true)
    let prompt = try #require(log().transcript.turns.first?.prompt)
    let answer = NodAnswer(
      message: message, endedAt: Date(), seconds: 26, isNewest: true, canFork: true)
    let column = VStack(alignment: .leading, spacing: 24) {
      NodPromptBand(
        message: prompt, origin: .user, text: markdown, isOpen: .constant(true), isActive: true,
        version: NodVersion(index: 1, count: 2))
      NodPromptActions(
        sentAt: Date(), markdown: markdown, source: prompt.text, link: "graphcode://loop/x",
        isForking: .constant(false), onEdit: {}, onFork: {})
      ForEach([false, true], id: \.self) { isSide in
        NodAnswerActions(
          answer: answer, isSideChat: isSide, link: "graphcode://loop/x",
          isForking: .constant(false), markdown: { markdown },
          tableState: { _ in .constant(NodTableState()) }, onAddToMain: {}, onAskOnSide: {},
          onFork: {})
      }
      NodWordsDivider(text: "Yesterday")
      NodWordsDivider(text: "New since you left, 14:02", isStrong: true)
    }
    .frame(width: NodTokens.Width.block)
    .padding(40)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(NodStyle.paneBackground)
    try await render("message-actions", width: 940, height: 560, column)
  }
}

extension NodStatesRenderTests {
  @Test
  func aMessageDuringAReview() async throws {
    var log = NodLog(startingAt: Date().addingTimeInterval(-60))
    log.session()
    log.user("Cap the export at 50 rows.", id: "u1")
    log.turn(1)
    log.hunk(
      "h1", turn: 1, file: "Export.swift", header: "@@ -1 +1 @@",
      diff: "-let cap = 100\n+let cap = 50",
      added: 1, removed: 1)
    log.user("And say so in the docs.", id: "u2", delivery: "steer")
    try await render("state-sent-during-review", width: 900, height: 600, pane(store(log)))
  }

  @Test
  func aShortenedChat() async throws {
    var shortened = NodLog(startingAt: Date().addingTimeInterval(-740))
    shortened.session()
    for (turn, words) in ["Is `Option-Command-B` free?", "Then bind it.", "And the docs?"]
      .enumerated()
    {
      shortened.user(words, id: "u\(turn + 1)")
      shortened.turn(turn + 1)
      shortened.say("Answer \(turn + 1).", turn: turn + 1, id: "m\(turn + 1)")
      shortened.endTurn(turn + 1)
      if turn == 1 { shortened.add("compacted", ["fromTurn": 1, "throughTurn": 2]) }
    }
    shortened.usage(cost: 0.2, context: 0.92)
    try await render("state-shortened", width: 900, height: 600, pane(store(shortened)))
  }

  @Test
  func aSearchMarksWhatItFinds() async throws {
    let search = NodSearch()
    let list = NodListModel()
    var chat = NodLog(startingAt: Date().addingTimeInterval(-60))
    chat.session()
    chat.user("Which shortcut works?", id: "u1")
    chat.turn(1)
    chat.tool(
      "t1", turn: 1, tool: "Bash", title: "grep works", summary: "exit 0", output: "it works here")
    chat.say(
      "This one works.\n\n| What | Works |\n|---|---|\n| Panel | Works |\n| Page | No |\n\n"
        + "```swift\nlet works = true\n```", turn: 1, id: "m1")
    chat.endTurn(1)
    let input = NodRowInput(
      transcript: chat.transcript, hasAfterTurn: false,
      style: NodMarkdownStyle())
    search.open(input)
    search.query = "works"
    #expect(await eventually { search.count == "7 of 7" })
    search.move(by: -2)
    let match = try #require(search.current)
    list.query = "works"
    list.match = (match.row, match.occurrence)
    let store = store(chat) { state in
      for id in search.matches.flatMap(\.opens) { state.folds[id] = true }
    }
    let view = VStack(spacing: 0) {
      NodSearchBar(search: search, isNarrow: false, onClose: {})
      NodMessageList(
        input: NodRowInput(
          transcript: chat.transcript, folds: store.folds,
          hasAfterTurn: false, style: NodMarkdownStyle()),
        slots: NodGraphSlots(), model: list, width: 940, links: NodLinkHandler()
      ) {
        NodRowView(row: $0, store: store, list: list, projectName: "graphcode")
      } bar: { _ in
        EmptyView()
      }
    }
    .background(NodStyle.paneBackground)
    try await render("search", width: 940, height: 640, view)
  }

  private func sent(to loop: UUID, isUnconfirmed: Bool) -> NodTranscript.SentMail? {
    var log = log()
    log.add(
      "mailSent",
      [
        "messageID": "s1", "toNodeID": loop.uuidString, "text": "Yes, it is free.",
        "isUnconfirmed": isUnconfirmed,
      ])
    return log.transcript.turns.flatMap(\.items).lazy.compactMap { item in
      if case .mailSent(let sent) = item { return sent } else { return nil }
    }.first
  }

  @Test
  func aChatOnAnotherMachine() async throws {
    var signedOut = log()
    signedOut.failure("signInExpired", "Not authenticated")
    let hosted = NodHostedLoop(projectPath: "ssh://dev@build-box/srv/app", nodeID: UUID())
    func draw(_ name: String, _ log: NodLog, away: String? = nil, said: String? = nil) async throws
    {
      let chat = store(log) {
        $0.hosted = hosted
        $0.hostAway = away
        $0.sendError = said
      }
      try await render("host-\(name)", width: 900, height: 600, pane(chat))
    }
    try await draw("signed-out", signedOut)
    try await draw("away", log(), away: "the connection to build-box was lost")
    try await draw("not-there", log(), said: "Side chats do not work on build-box yet.")
  }

  @Test(arguments: [
    ("bar-question", NodMessagePart(turn: 2, isPrompt: true)),
    ("bar-answer", NodMessagePart(turn: 2, isPrompt: false)),
  ])
  func oneSetOfButtonsForTheQuestionOrItsAnswer(name: String, part: NodMessagePart) async throws {
    var chat = NodLog(startingAt: Date().addingTimeInterval(-60))
    chat.session()
    chat.user("say hi", id: "u1")
    chat.turn(1)
    chat.say("Hi!", turn: 1, id: "m1")
    chat.endTurn(1)
    chat.user("Create a table of 3 by 3 column with some content", id: "u2")
    chat.turn(2)
    chat.say(
      "| Column 1 | Column 2 | Column 3 |\n|---|---|---|\n| **Apple** | Banana | Cherry |\n"
        + "| **Red** | Green | Blue |\n| **1** | 2 | 3 |\n\n```swift\nlet a = 1\n```",
      turn: 2, id: "m2")
    chat.endTurn(2)
    let store = store(chat)
    let list = NodListModel()
    list.hovered = part
    let view = NodMessageList(
      input: NodRowInput(
        transcript: chat.transcript, hasAfterTurn: false,
        style: NodMarkdownStyle()),
      slots: NodGraphSlots(), model: list, width: 940, links: NodLinkHandler()
    ) {
      NodRowView(row: $0, store: store, list: list, projectName: "graphcode")
    } bar: {
      NodRowBar(row: $0, store: store, list: list, style: NodMarkdownStyle())
    }
    .background(NodStyle.paneBackground)
    try await render(name, width: 940, height: 640, view)
  }
}
