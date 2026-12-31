import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Going back to a message, the versions that leaves, forks from older messages, and what a
/// stopped or full chat offers.
@MainActor
@Suite
struct NodMessageEditingTests {
  static func threeTurns(_ commands: String = "editMessage") -> NodLog {
    var log = NodLog()
    log.session()
    log.offers(commands, "setMode", "undoEdits", "startFresh", "stopCommand")
    for turn in 1...3 {
      log.user("Question \(turn)", id: "u\(turn)")
      log.turn(turn)
      log.say("Answer \(turn)", turn: turn, id: "m\(turn)")
      log.endTurn(turn, mark: "k\(turn)")
    }
    return log
  }

  /// The second message was changed, which took the third turn too.
  static func edited() -> NodLog {
    var log = threeTurns()
    log.rewound(from: 2, through: 3)
    log.user("Question 2, better", id: "u4")
    log.turn(4)
    log.say("Answer 4", turn: 4, id: "m4")
    log.endTurn(4, mark: "k4")
    return log
  }

  private func store(
    _ log: NodLog, sent: LockIsolated<[NodCommand]> = LockIsolated([]), fails: Bool = false,
    configure: (inout NodChatFeature.State) -> Void = { _ in },
    dependencies: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<NodChatFeature> {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(filePath: "/tmp/nod-edit-unused"), loopTitle: "Spike",
      loopType: .sketch)
    state.transcript = log.transcript
    configure(&state)
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient.send = { _, command in
        sent.withValue { $0.append(command) }
        if fails { throw NodControlError.rejected("Nod is still working") }
      }
      dependencies(&$0)
    }
    store.exhaustivity = .off
    return store
  }

  // MARK: Editing

  @Test
  func aSentMessageIsChangedInItsPlaceAndClosesOnceItIsInTheLog() async {
    let sent = LockIsolated<[NodCommand]>([])
    let store = store(Self.threeTurns(), sent: sent)
    await store.send(.message(.editTapped(turn: 2)))
    #expect(store.state.editingMessage?.text == "Question 2")
    #expect(store.state.transcript.answers(from: 2) == 2)
    await store.send(.message(.editChanged("  Question 2, better ")))
    await store.send(.message(.editSent))
    await store.skipReceivedActions()
    #expect(sent.value == [.editMessage(.init(turn: 2, text: "Question 2, better"))])
    #expect(store.state.editingMessage?.isSending == true)

    let news = Self.edited().records.dropFirst(Self.threeTurns().records.count)
    await store.send(.eventsReceived(Array(news)))
    #expect(store.state.editingMessage == nil)
    #expect(store.state.transcript.turns.map(\.number) == [1, 4])
    #expect(!store.state.isSending)
  }

  @Test
  func anEditThatIsRefusedStaysOpenWithItsWords() async {
    let store = store(Self.threeTurns(), fails: true)
    await store.send(.message(.editTapped(turn: 3)))
    await store.send(.message(.editChanged("Another way")))
    await store.send(.message(.editSent))
    await store.skipReceivedActions()
    #expect(
      store.state.editingMessage == NodMessageEdit(turn: 3, text: "Another way", attachments: []))
    #expect(!store.state.isSending)
    #expect(store.state.sendError != nil)
    await store.send(.escapePressed)
    await store.skipReceivedActions()
    #expect(store.state.editingMessage == nil)
  }

  @Test
  func onlyWhatTheEngineCanGoBackToIsOfferedForEditing() {
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "a", loopType: .sketch)
    state.transcript = Self.threeTurns().transcript
    #expect(state.canEdit(1) && state.canEdit(3))
    state.transcript = Self.threeTurns("send").transcript
    #expect(!state.canEdit(3))
    var running = Self.threeTurns()
    running.user("More", id: "u9")
    running.turn(4)
    state.transcript = running.transcript
    #expect(!state.canEdit(1))
    var unmarked = Self.threeTurns()
    unmarked.user("Old", id: "u9")
    unmarked.turn(4)
    unmarked.endTurn(4)
    state.transcript = unmarked.transcript
    #expect(!state.canEdit(4))
    var ofLoop = Self.threeTurns()
    ofLoop.user("[graphcode] Pricing: done", id: "u9")
    ofLoop.turn(4)
    ofLoop.endTurn(4, mark: "k4")
    state.transcript = ofLoop.transcript
    #expect(!state.canEdit(4))
  }

  // MARK: Versions

  private func rows(_ log: NodLog, _ shown: [Int: Int] = [:]) -> [NodRow] {
    NodRowBuilder().allRows(
      NodRowInput(
        transcript: log.transcript, hasAfterTurn: false,
        style: NodMarkdownStyle(), shownVersions: shown))
  }

  private func prompts(_ rows: [NodRow]) -> [(String, NodVersion?)] {
    rows.compactMap {
      if case .prompt(let message, _, _, _, let version) = $0.content {
        return (message.text, version)
      }
      return nil
    }
  }

  @Test
  func theOlderVersionShowsTheChatAsItWas() async {
    let newest = prompts(rows(Self.edited()))
    #expect(newest.map(\.0) == ["Question 1", "Question 2, better"])
    #expect(newest.map(\.1) == [nil, NodVersion(index: 1, count: 2)])

    let older = rows(Self.edited(), [2: 2])
    #expect(prompts(older).map(\.0) == ["Question 1", "Question 2", "Question 3"])
    #expect(prompts(older)[1].1 == NodVersion(index: 0, count: 2))
    #expect(older.last?.id == "earlier")
    let canFork = older.compactMap { row -> Bool? in
      if case .answerActions(let answer) = row.content { return answer.canFork } else { return nil }
    }
    #expect(canFork == [false, false, false])

    let store = store(Self.edited())
    await store.send(.message(.versionStepped(turn: 4, by: -1)))
    #expect(store.state.shownVersions == [2: 2])
    await store.send(.message(.versionStepped(turn: 2, by: 1)))
    #expect(store.state.shownVersions == [:])
    await store.send(.message(.versionStepped(turn: 4, by: 1)))
    #expect(store.state.shownVersions == [:])
  }

  @Test
  func aNewMessageGoesBackToTheNewestVersion() async {
    let store = store(Self.edited()) { $0.shownVersions = [2: 2] }
    await store.send(.draftChanged("Next"))
    await store.send(.returnPressed)
    #expect(store.state.shownVersions == [:])
  }

  @Test
  func everyAnswerThatCanBeCopiedUpToOffersAFork() {
    let answers = rows(Self.threeTurns()).compactMap { row -> NodAnswer? in
      if case .answerActions(let answer) = row.content { return answer } else { return nil }
    }
    #expect(answers.map(\.canFork) == [true, true, true])
    #expect(answers.map(\.isNewest) == [false, false, true])
    let transcript = Self.threeTurns().transcript
    #expect(transcript.forkPlace("m1") == NodForkPlace(messageID: "m1", mark: "k2"))
    #expect(transcript.forkPlace("m3") == NodForkPlace(messageID: "m3"))
    #expect(
      transcript.forkPlace("u2") == NodForkPlace(messageID: "u2", mark: "k2", asked: "Question 2"))
    func known(_ messageID: String) -> [Int]? {
      transcript.forkPlace(messageID).map { transcript.upTo($0).turns.map(\.number) }
    }
    #expect(known("m1") == [1] && known("u2") == [1] && known("m3") == [1, 2, 3])
  }

  @Test
  func aForkLeavesALineWhereItBegan() {
    let log = Self.threeTurns()
    let fork = NodForkMark(
      id: UUID(), title: "Spike2", at: log.transcript.turns[1].startedAt.addingTimeInterval(1))
    let rows = NodRowBuilder().allRows(
      NodRowInput(
        transcript: log.transcript, hasAfterTurn: false,
        style: NodMarkdownStyle(), forks: [fork]))
    let index = rows.firstIndex { $0.id == "fork.\(fork.id)" }
    #expect(index.map { rows[$0].turn } == 2)
  }

  // MARK: Commands

  @Test(arguments: [
    ("/review", true), ("/review\nthis", true), ("  /plugin:do-it.now_2 this", true),
    ("/Users/me/pic.png look at this", false), ("/tmp/a", false), ("/review/this", false),
    ("/ review", false), ("//", false), ("/2", false), ("look at /review", false),
  ])
  func onlyOneWordAfterTheSlashIsACommand(text: String, isCommand: Bool) {
    #expect(NodSlashCommand.begins(text) == isCommand)
  }

  @Test
  func aMessageThatBeginsWithAPathIsSent() async {
    let sent = LockIsolated<[NodCommand]>([])
    let store = store(Self.threeTurns(), sent: sent)
    await store.send(.draftChanged("/Users/me/pic.png look at this"))
    await store.send(.returnPressed)
    await store.finish()
    #expect(
      sent.value == [
        .send(.init(text: "/Users/me/pic.png look at this", delivery: .steer, openCards: []))
      ])
  }

  @Test
  func slashPlanChangesTheModeAndSendsTheWords() async {
    let sent = LockIsolated<[NodCommand]>([])
    let store = store(Self.threeTurns(), sent: sent)
    #expect(NodSlashCommand.all.first?.name == "plan")
    await store.send(.draftChanged("/plan Move the cap"))
    await store.send(.returnPressed)
    await store.finish()
    #expect(
      sent.value == [
        .setMode(.init(mode: .plan)),
        .send(.init(text: "Move the cap", delivery: .steer, openCards: [])),
      ])
    #expect(store.state.draft == "")
  }

  @Test
  func slashPlanSaysWhenItCannotPlanYet() async {
    let store = store(NodLog())
    await store.send(.draftChanged("/plan Move the cap"))
    await store.send(.returnPressed)
    #expect(store.state.sendError != nil)
    #expect(store.state.draft == "/plan Move the cap")
  }

  @Test
  func anotherServiceIsForThisChatOnlyAndSignsInFirstWhenItMust() async {
    let chosen = LockIsolated<[NodEngine]>([])
    let isSignedIn = LockIsolated(true)
    func make() -> TestStoreOf<NodChatFeature> {
      store(Self.threeTurns()) {
        $0.nodSettings.isSignedIn = { _ in isSignedIn.value }
        $0.nodSettings.chooseEngine = { engine, _, _, _ in chosen.withValue { $0.append(engine) } }
      }
    }
    let ready = make()
    await ready.send(.message(.engineChosen(.copilotSDK)))
    await ready.finish()
    await ready.skipReceivedActions()
    #expect(chosen.value == [.copilotSDK])
    #expect(ready.state.signInEngine == nil)

    isSignedIn.setValue(false)
    let locked = make()
    await locked.send(.message(.engineChosen(.copilotSDK)))
    await locked.skipReceivedActions()
    #expect(locked.state.isSigningIn && locked.state.signInEngine == .copilotSDK)
    #expect(chosen.value.count == 1)
    await locked.send(.signInDeferred)
    #expect(locked.state.signInEngine == nil)
  }

  private func store(
    _ log: NodLog, _ dependencies: (inout DependencyValues) -> Void
  ) -> TestStoreOf<NodChatFeature> {
    store(log, configure: { _ in }, dependencies: dependencies)
  }

  @Test
  func undoIsOfferedOnlyWhileAnEditIsStillThere() {
    func stopped(_ decision: String?) -> (String, Bool)? {
      var log = NodLog()
      log.session()
      log.user("Go", id: "u1")
      log.turn(1)
      log.hunk(
        "h1", turn: 1, file: "a.swift", header: "@@", diff: "+a", added: 1, removed: 0, auto: true)
      if let decision { log.add("hunkResolved", ["hunkID": "h1", "decision": decision]) }
      log.endTurn(1, mark: "k", stopped: true, files: 1)
      return rows(log).lazy.compactMap { row -> (String, Bool)? in
        if case .stopped(let text, _, let canUndo) = row.content { return (text, canUndo) }
        return nil
      }.first
    }
    #expect(stopped(nil)?.1 == true)
    #expect(stopped("reject")?.1 == false)
    #expect(stopped("reject")?.0.hasSuffix("Its edits were undone.") == true)
  }

  // MARK: VoiceOver

  @Test
  func aCardIsSaidAtOnceAndAnAnswerOnceWhenItIsDone() {
    var log = NodLog()
    log.session()
    log.user("Go", id: "u1")
    log.turn(1)
    func said(_ change: (inout NodLog) -> Void) -> [NodAnnouncer.Announcement] {
      let before = log
      change(&log)
      return NodAnnouncer.announcements(
        before: before.transcript, after: log.transcript,
        records: Array(log.records.dropFirst(before.records.count)))
    }
    #expect(said { $0.say("It is ", turn: 1, id: "m1", final: false) }.isEmpty)
    let card = said { $0.ask("a1", subject: "git push", reason: "Uses the network.") }
    #expect(card.count == 1 && card[0].isUrgent && card[0].words.contains("git push"))
    #expect(said { $0.say("on", turn: 1, id: "m1", final: false) }.isEmpty)
    let answer = said {
      $0.add("permissionResolved", ["askID": "a1", "decision": "allowOnce"])
      $0.say("It is **on**.", turn: 1, id: "m1")
      $0.endTurn(1, mark: "k")
    }
    #expect(answer.count == 1 && !answer[0].isUrgent && answer[0].words.contains("Nod answered."))
  }

  @Test
  func anOpenedChatIsNotReadOut() async {
    let said = LockIsolated(0)
    let log = Self.threeTurns()
    let store = store(NodLog()) {
      $0.nodAnnouncer.say = { _ in said.withValue { $0 += 1 } }
      $0.nodClient.events = { _ in
        AsyncStream {
          $0.yield(log.records)
          $0.finish()
        }
      }
      $0.nodFiles.list = { _ in [] }
    }
    await store.send(.task)
    await store.finish()
    #expect(said.value == 0)
    var more = log
    more.user("More", id: "u4")
    more.turn(4)
    more.say("Yes.", turn: 4, id: "m4")
    more.endTurn(4, mark: "k4")
    await store.send(.eventsReceived(Array(more.records.dropFirst(log.records.count))))
    await store.finish()
    #expect(said.value == 1)
  }

}

// MARK: Text size, bubbles, sources, links, tables

extension NodMessageEditingTests {
  /// The smallest text a person can choose makes the answer smaller, not the hints under it.
  @Test
  func wordsNeverGoUnderTwelvePoints() {
    let scale = NodMarkdownStyle.bodyRange.lowerBound / NodTextSize.usual
    let typography = NodTokens.Typography.self
    for style in [
      typography.heading3, typography.body, typography.tableCell, typography.tableHeader,
      typography.activity, typography.hint, typography.code, typography.cardText,
      typography.cardNote,
    ] {
      let small = style.scaled(by: scale)
      #expect(small.size >= 12)
      #expect(small.lineHeight >= small.size + 4)
    }
    let answer = NodMarkdownStyle(scale: scale)
    #expect(answer.body.size == 12 && answer.header.size == 12 && answer.code.size == 12)
    // An icon keeps the size it was drawn at, and everything still grows.
    #expect(CGFloat(9).nodScaled(by: scale) == 9)
    #expect(CGFloat(12).nodScaled(by: 1.5) == 18)
  }

  /// The chat's own answer stays the largest plain text.
  @Test
  func wordsInABoxAreQuieterThanAnAnswer() {
    let answer = NodMarkdownStyle()
    var boxed = answer
    boxed.isBoxed = true
    #expect(boxed.body.size < answer.body.size)
    #expect(NodTokens.Typography.cardNote.size < boxed.body.size)
    #expect(boxed != answer)
  }

  @Test
  func onlyALongMessageFromALoopIsFolded() {
    let line = NodTokens.Typography.cardText.lineHeight
    #expect(!NodInlineMailCard.folds(height: 0, line: line))
    #expect(!NodInlineMailCard.folds(height: 10 * line + 3, line: line))
    #expect(NodInlineMailCard.folds(height: 11 * line, line: line))
    #expect(NodInlineMailCard.foldTo < NodInlineMailCard.foldAbove)
  }

  @Test
  func aLongMessageFromALoopFoldsUntilItIsOpenedOrSearched() async throws {
    let lines = (1...20).map { "Line \($0)" }.joined(separator: "\n")
    let mail = try #require(
      NodInboundMail.classify(
        NodInboundMailTests.message("[graphcode] BillingUI: \(lines)"),
        nodeID: NodGraphVerbTests.me.id, in: NodGraphVerbTests.graph))
    func height(isOpen: Bool, marks: NodMarks = NodMarks()) async throws -> CGFloat {
      let host = NSHostingView(
        rootView: NodInlineMailCard(
          mail: mail, draft: nil, onSendReply: { _, _ in }, onAnswerMyself: { _ in },
          onOpenTranscript: { _ in }
        )
        .environment(\.nodIsOpen, .constant(isOpen))
        .environment(\.nodMarks, marks)
        .frame(width: 600))
      host.frame = NSRect(x: 0, y: 0, width: 600, height: 900)
      for _ in 0..<20 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
      }
      return host.fittingSize.height
    }
    let line = NodTokens.Typography.cardText.lineHeight
    let folded = try await height(isOpen: false)
    let opened = try await height(isOpen: true)
    let searched = try await height(isOpen: false, marks: NodMarks(query: "Line 15", current: 0))
    #expect(abs(opened - folded - 14 * line) < line)
    #expect(searched > opened - 2 * line)
    #expect(searched < opened)
  }

  @Test
  func theTextSizeStaysInItsRangeAndIsKept() throws {
    let name = "dev.graphcode.tests.nod-text-size"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let size = NodTextSize(defaults: defaults)
    #expect(size.points == 14 && size.scale == 1)
    for _ in 0..<20 { size.step(by: 1) }
    #expect(size.points == 24)
    #expect(NodTextSize(defaults: defaults).points == 24)
    for _ in 0..<20 { size.step(by: -1) }
    #expect(size.points == 12)
    size.reset()
    #expect(size.points == 14)
  }

  @Test(arguments: [false, true])
  func aBubbleIsAsWideAsItsWordsAndKeepsItsDistance(isNarrow: Bool) throws {
    let style = NodMarkdownStyle(isNarrow: isNarrow)
    let width: CGFloat = isNarrow ? 380 : NodTokens.Width.block
    func bubble(_ text: String) throws -> NSRect {
      let prompt = NodEvent.UserMessage(
        id: "u", text: text, delivery: .queue, attachments: [], fromNodeID: nil)
      let host = NSHostingView(
        rootView: NodPromptBand(
          message: prompt, origin: .user, text: NodMarkdown(text, style: style),
          isOpen: .constant(true)
        )
        .environment(\.nodMarkdownStyle, style)
        .frame(width: width, height: 400, alignment: .top))
      host.frame = NSRect(x: 0, y: 0, width: width, height: 400)
      host.layoutSubtreeIfNeeded()
      let view = try #require(Self.first(NSTextView.self, in: host))
      return view.convert(view.bounds, to: host)
    }
    let short = try bubble("Is it free?")
    #expect(short.width < 140)
    #expect(abs(short.maxX - (width - 16)) <= 1)
    let long = try bubble(String(repeating: "Bind it to the side panel. ", count: 30))
    #expect(long.minX >= NodOwnSide.gap(isNarrow: isNarrow) + 15)
    #expect(long.maxX <= width - 15)
  }

  private static func first<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
    if let found = view as? View { return found }
    for child in view.subviews {
      if let found = first(type, in: child) { return found }
    }
    return nil
  }

  @Test
  func anAnswerFromTheWebListsItsPages() {
    var log = NodLog()
    log.session()
    log.user("Look it up", id: "u1")
    log.turn(1)
    log.tool("t1", turn: 1, tool: "WebFetch", title: "https://swift.org/blog")
    log.say(
      "See [the notes](https://example.com/a) and [again](https://example.com/a), or https://example.org/b.",
      turn: 1, id: "m1")
    log.endTurn(1)
    let sources = NodSource.all(in: log.transcript.turns[0])
    #expect(sources.map(\.number) == Array(1...sources.count))
    #expect(
      sources.prefix(2).map(\.url.absoluteString) == [
        "https://example.com/a", "https://example.org/b",
      ])
    #expect(sources.first?.title == "the notes")
    #expect(NodSource.all(in: Self.threeTurns().transcript.turns[0]).isEmpty)
  }

  @Test
  func aLinkToAMessageComesBackAsItWas() throws {
    let link = NodMessageLink(loop: UUID(), message: "msg_01/a b")
    let url = try #require(URL(string: link.address))
    #expect(NodMessageLink(url) == link)
    let loop = UUID()
    #expect(NodMessageLink(try #require(URL(string: "graphcode://loop/\(loop)")))?.message == nil)
    #expect(NodMessageLink(try #require(URL(string: "https://loop/\(loop)"))) == nil)
  }

  @Test
  func aPullRequestSaysWhatBecameOfIt() {
    #expect(NodPullRequests.word(Data(#"{"state":"MERGED","isDraft":false}"#.utf8)) == "Merged")
    #expect(NodPullRequests.word(Data(#"{"state":"OPEN","isDraft":true}"#.utf8)) == "Draft")
    let address = "https://github.com/a/b/pull/12"
    let facts = NodFileFacts(pullRequests: [address: "Merged"])
    let text = NodMarkdown("Done in \(address)/files.", style: NodMarkdownStyle(), files: facts)
      .blocks.first.flatMap {
        if case .prose(let prose) = $0.content { return prose } else { return nil }
      }
    #expect(text?.string.contains("Merged") == true)
    #expect(
      text.map { $0.nodCopied(NSRange(location: 0, length: $0.length)).string.contains("Merged") }
        == false)
  }

  @Test
  func aTableIsPastedAsATableAndCodeIsNot() {
    #expect(
      NodPastedTable.markdown("Plan\tCap\r\nFree\t\"10\t|\nmore\"\r\n")
        == "| Plan | Cap |\n| --- | --- |\n| Free | 10\t\\|<br>more |\n")
    #expect(NodPastedTable.markdown("one\ttwo") == nil)
    #expect(NodPastedTable.markdown("a\tb\nc") == nil)
    let board = NSPasteboard(name: .init("nod-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    board.setString("a\tb\nc\td", forType: .string)
    #expect(NodPastedTable.markdown(board) == nil)
    board.clearContents()
    board.setString("<table><tr><td>a</td></tr></table>", forType: .html)
    board.setString("a\tb\nc\td", forType: .string)
    #expect(NodPastedTable.markdown(board)?.hasPrefix("| a | b |") == true)
  }
}

@Suite
struct SideWordsTests {
  private func file(_ path: String, _ text: String) -> SideDiffFile {
    SideDiffFile(
      path: path,
      hunks: [
        .init(header: "@@", lines: [.init(id: 0, kind: .added, old: nil, new: 1, text: text)])
      ])
  }

  @Test
  func whatMayHoldASecretIsNamedAndNotSent() {
    let change = SideWordsClient.change([
      file(".env.local", "KEY=abc"), file("a.swift", "let a = 1"),
    ])
    #expect(change.contains(".env.local +1 -0") && !change.contains("abc"))
    #expect(change.contains("+let a = 1"))
    let long = SideWordsClient.change([file("b.swift", String(repeating: "x", count: 90_000))])
    #expect(long.count <= SideWordsClient.longestChange + 2)
  }

  @Test
  func anAnswerBecomesATitleAndADescription() {
    let request = SideWordsClient.request(from: "```\n# Cap the export\n\n- Adds a gate\n```")
    #expect(request?.title == "Cap the export")
    #expect(request?.body == "- Adds a gate")
    #expect(SideWordsClient.cleaned("  \n") == nil)
  }

  @Test
  func whatThePersonTypedIsNotReplaced() {
    var forms = SideGitForms()
    forms.edit(.commitReady(.init(message: "Update a", files: [file("a", "x")])))
    forms.edit(.messageWritten("Cap the export", over: "Update a"))
    #expect(forms.commit?.message == "Cap the export")
    forms.edit(.messageChanged("Mine"))
    forms.edit(.messageWritten("Another", over: "Update a"))
    #expect(forms.commit?.message == "Mine")
  }
}
