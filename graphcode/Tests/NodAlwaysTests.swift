import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

private actor Sent {
  private(set) var commands: [NodCommand] = []
  func append(_ command: NodCommand) { commands.append(command) }
}

/// A chat with its lists, as Settings keeps them.
@MainActor
private final class Rig {
  nonisolated let sent = Sent()
  nonisolated let settings: LockIsolated<NodSettings>
  nonisolated let receipts = LockIsolated(NodRuleReceipts())
  nonisolated let time = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
  nonisolated let failure = LockIsolated<NodControlError?>(nil)
  nonisolated let said = LockIsolated<[String]>([])
  nonisolated let sentToHost = LockIsolated<[(command: NodCommand, keep: [String])]>([])
  var log: NodLog
  let store: TestStoreOf<NodChatFeature>

  init(
    _ log: NodLog, project: String? = "/work/a", settings: NodSettings = NodSettings(),
    policy: NodSettings.EditPolicy = .auto, side: NodSideContext? = nil,
    hosted: NodHostedLoop? = nil
  ) {
    self.log = log
    self.settings = LockIsolated(settings)
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(fileURLWithPath: "/tmp/nod-test"), loopTitle: "Relay",
      loopType: .goalBased)
    state.transcript = log.transcript
    state.projectPath = project
    state.editPolicy = policy
    state.side = side
    state.hosted = hosted
    let (sent, box, receipts, time, failure, said, sentToHost) = (
      self.sent, self.settings, self.receipts, self.time, self.failure, self.said, self.sentToHost
    )
    store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.date = DateGenerator { time.value }
      $0.continuousClock = ImmediateClock()
      $0.nodAnnouncer.say = { word in said.withValue { $0.append(word.words) } }
      $0.nodClient.send = { _, command in
        if let error = failure.value { throw error }
        await sent.append(command)
      }
      $0.nodHostClient = NodHostClient(
        news: { _ in AsyncStream { $0.finish() } },
        send: { _, command, keep in sentToHost.withValue { $0.append((command, keep)) } },
        put: { _, _ in "" })
      $0.nodSettings.addAllowlistPattern = { pattern, project in
        receipts.withValue { list in
          box.withValue { list.add(pattern, project: project, to: &$0) }
        }
      }
      $0.nodSettings.takeBackPattern = { receipt in
        receipts.withValue { list in box.withValue { list.takeBack(receipt, from: &$0) } }
      }
    }
    store.exhaustivity = .off
  }

  func press(_ key: Character) async {
    await store.send(.card(.key(.character(key))))
    await settle()
  }

  func settle() async {
    for _ in 0..<3 {
      await store.finish()
      await store.skipReceivedActions(strict: false)
    }
  }

  /// What the runtime writes once it has the answer.
  func write(_ change: (inout NodLog) -> Void) async {
    let before = log.records.count
    change(&log)
    await store.send(.eventsReceived(Array(log.records.dropFirst(before))))
    await settle()
  }

  func answered(_ id: String, _ decision: String = "alwaysAllow") async {
    await write { $0.add("permissionResolved", ["askID": id, "decision": decision]) }
  }

  func card(_ id: String) -> NodTranscript.PermissionCard? {
    store.state.transcript.permission { $0.ask.askID == id }
  }

  func undo(_ id: String) async {
    guard let key = card(id)?.key else { return }
    await store.send(.card(.alwaysUndoTapped(key)))
    await settle()
  }

  func line(_ id: String) -> String {
    guard let card = card(id) else { return "no card" }
    return NodAlwaysWords.line(card, store.state.keptAlways[card.key]).spoken
  }

  func canUndo(_ id: String) -> Bool { card(id).map(store.state.canUndoAlways) ?? false }
}

private func asking(_ subject: String, kind: String = "shell") -> NodLog {
  var log = NodLog.working
  log.ask("p1", kind: kind, subject: subject, reason: "")
  return log
}

private let forget = NodCommand.forgetPermission(.init(kind: .shell, subject: "make bundle"))
private let always = NodCommand.resolvePermission(.init(askID: "p1", decision: .alwaysAllow))

private func provided(
  _ always: String, kind: String = "shell", subject: String = "make bundle"
) -> NodLog {
  var log = NodLog.working
  log.add(
    "permissionAsked",
    [
      "askID": "p1", "kind": kind, "subject": subject, "reason": "",
      "answerableFromCard": false, "always": always,
    ])
  return log
}

@MainActor
@Suite
struct NodAlwaysTests {
  @Test
  func oneRuleIsKeptAtOnceAndExactlyAsItWasBefore() async {
    // The right side is what the card wrote when it still took two steps.
    let entries: [(kind: String, subject: String, saved: [String])] = [
      ("shell", "rm -rf build", ["rm -rf build"]),
      ("shell", "  make bundle \n", ["make bundle"]),
      ("shell", "swift build && make", ["= swift build && make"]),
      ("shell", "ls *.swift", ["= ls *.swift"]),
      ("shell", "echo \"a  b\" 'c'", ["= echo \"a  b\" 'c'"]),
      ("shell", "echo 'c'", ["echo 'c'"]),
      ("shell", "echo 'a;b'", ["= echo 'a;b'"]),
      ("shell", "python3 - <<'PY'\nprint(1)\nPY", ["= python3 - <<'PY'\nprint(1)\nPY"]),
      ("network", "git push origin topic", ["git push origin topic"]),
      ("network", "https://x.app/a?b=*", ["= https://x.app/a?b=*"]),
      ("mcpTool", "tracker/create_issue", []),
      ("editOutsideWorktree", "/etc/hosts", []),
      ("messageLoop", "Relay", []),
    ]
    for entry in entries {
      let rig = Rig(asking(entry.subject, kind: entry.kind))
      await rig.press("2")
      #expect(rig.store.state.card.rule == nil, "\(entry.subject)")
      #expect(await rig.sent.commands == [always], "\(entry.subject)")
      #expect(rig.settings.value.projectAllowlists["/work/a"] ?? [] == entry.saved)
      #expect(rig.settings.value.shellAllowlist.isEmpty)
    }
  }

  @Test
  func twoRulesStillAskWhichOne() async {
    let rig = Rig(asking("swift test --filter Relay"))
    await rig.press("2")
    #expect(rig.store.state.card.rule == 0)
    #expect(await rig.sent.commands.isEmpty)
    #expect(!rig.store.state.takes(.enter))
    await rig.press("2")
    #expect(await rig.sent.commands.isEmpty)
    await rig.store.send(.card(.ruleAccepted))
    await rig.settle()
    #expect(rig.settings.value.projectAllowlists == ["/work/a": ["swift test *"]])
    await rig.answered("p1")
    #expect(rig.line("p1") == "Always allowed: any command that starts with swift test")
  }

  @Test
  func theButtonPressedTwiceAnswersOnce() async {
    let rig = Rig(asking("make bundle"))
    await rig.store.send(.card(.alwaysTapped))
    await rig.store.send(.card(.alwaysTapped))
    await rig.settle()
    #expect(await rig.sent.commands == [always])
  }

  @Test
  func returnApprovesNothing() {
    let rig = Rig(asking("make bundle"))
    #expect(!rig.store.state.takes(.enter))
    #expect(!rig.store.state.takes(.commandEnter))
  }

  @Test
  func aKeyThatAnsweredMeansNothingToTheNextCardForAMoment() async {
    for key in ["1", "2", "3"] as [Character] {
      var log = asking("make bundle")
      log.ask("p2", subject: "make lint", reason: "")
      let rig = Rig(log)
      await rig.press(key)
      await rig.answered("p1", key == "1" ? "allowOnce" : key == "2" ? "alwaysAllow" : "deny")
      #expect(rig.store.state.transcript.openCard?.id == "p2")
      for _ in 0..<5 {
        rig.time.withValue { $0 += 0.4 }
        await rig.press(key)
      }
      #expect(await rig.sent.commands.count == 1, "\(key)")
      #expect(rig.store.state.takes(.character(key)), "it must not land in the box either")
      rig.time.withValue { $0 += 0.7 }
      await rig.press(key)
      #expect(await rig.sent.commands.count == 2, "\(key)")
    }
  }

  @Test
  func anotherKeyAnswersTheNextCardAtOnce() async {
    var log = asking("make bundle")
    log.ask("p2", subject: "make lint", reason: "")
    let rig = Rig(log)
    await rig.press("2")
    await rig.answered("p1")
    await rig.press("3")
    #expect(
      await rig.sent.commands
        == [always, .resolvePermission(.init(askID: "p2", decision: .deny))])
  }

  // MARK: Undo

  @Test
  func undoTakesTheRuleOffTheListAndOutOfTheRunningNod() async {
    let rig = Rig(asking("make bundle"))
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.line("p1") == "Always allowed: this exact command make bundle")
    #expect(rig.said.value == ["Always allowed: this exact command make bundle"])
    #expect(rig.canUndo("p1"))
    await rig.undo("p1")
    #expect(rig.settings.value.projectAllowlists.isEmpty)
    #expect(await rig.sent.commands == [always, forget])
    await rig.write {
      $0.add("permissionForgotten", ["kind": "shell", "subject": "make bundle"])
    }
    #expect(!rig.canUndo("p1"))
    #expect(
      rig.line("p1")
        == "Taken back: this exact command make bundle. The command had already started.")
    #expect(
      NodAlwaysWords.line(rig.card("p1")!, nil).words == "Taken back: this exact command",
      "the log alone says so too")
  }

  @Test
  func undoPressedTwiceTakesBackOnce() async throws {
    let rig = Rig(asking("make bundle"))
    await rig.press("2")
    await rig.answered("p1")
    let key = try #require(rig.card("p1")?.key)
    await rig.store.send(.card(.alwaysUndoTapped(key)))
    await rig.store.send(.card(.alwaysUndoTapped(key)))
    await rig.settle()
    #expect(await rig.sent.commands == [always, forget])
  }

  @Test
  func undoLeavesWhatWasOnTheListBefore() async {
    for settings in [
      NodSettings(shellAllowlist: ["make bundle"]),
      NodSettings(projectAllowlists: ["/work/a": ["make bundle"]]),
    ] {
      let rig = Rig(asking("make bundle"), settings: settings)
      await rig.press("2")
      await rig.answered("p1")
      #expect(!rig.canUndo("p1"))
      #expect(rig.line("p1").hasSuffix("It was on your list before."))
      await rig.undo("p1")
      #expect(rig.settings.value == settings)
      #expect(await rig.sent.commands == [always])
    }
  }

  @Test
  func undoLeavesOtherRulesAndOtherProjects() async {
    let before = NodSettings(
      shellAllowlist: ["make lint"],
      projectAllowlists: ["/work/a": ["make *"], "/work/b": ["make bundle"]])
    let rig = Rig(asking("make bundle"), settings: before)
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.settings.value.projectAllowlists["/work/a"] == ["make *", "make bundle"])
    await rig.undo("p1")
    #expect(rig.settings.value == before)
  }

  @Test
  func undoLeavesARuleThatSomebodyElseAllowedToo() async {
    let rig = Rig(asking("make bundle"))
    await rig.press("2")
    await rig.answered("p1")
    let other = rig.receipts.withValue { list in
      rig.settings.withValue { list.add("make bundle", project: "/work/a", to: &$0) }
    }
    #expect(other == nil)
    await rig.undo("p1")
    #expect(rig.settings.value.projectAllowlists == ["/work/a": ["make bundle"]])
    #expect(await rig.sent.commands == [always])
    #expect(!rig.canUndo("p1"))
    #expect(rig.line("p1").contains("It stays"))
  }

  @Test
  func aRuleAddedAgainInSettingsIsThePersonsOwn() {
    var settings = NodSettings()
    var receipts = NodRuleReceipts()
    let receipt = receipts.add("make", project: "/work/a", to: &settings)
    settings.removeAllowlistPattern("make", project: "/work/a")
    receipts.follow(settings)
    settings.addAllowlistPattern("make", project: "/work/a")
    receipts.follow(settings)
    let isGone = receipt.map { receipts.takeBack($0, from: &settings) }
    #expect(isGone == false)
    #expect(settings.projectAllowlists == ["/work/a": ["make"]])
  }

  @Test
  func aRuleForEveryProjectKeepsAllowingIt() {
    var settings = NodSettings()
    var receipts = NodRuleReceipts()
    let receipt = receipts.add("make", project: "/work/a", to: &settings)
    settings.addAllowlistPattern("make")
    #expect(receipt.map { receipts.takeBack($0, from: &settings) } == false)
    #expect(settings.projectAllowlists.isEmpty)
    #expect(settings.shellAllowlist == ["make"])
  }

  @Test
  func undoIsNotOfferedByANodThatCannotForget() async {
    var log = NodLog(startingAt: Date())
    log.session(model: "claude-opus-4-8")
    log.options(commands: ["setMode"])
    log.user("Go", id: "u1")
    log.turn(1)
    log.ask("p1", subject: "make bundle", reason: "")
    let rig = Rig(log)
    await rig.press("2")
    await rig.answered("p1")
    #expect(!rig.canUndo("p1"))
    await rig.undo("p1")
    #expect(await rig.sent.commands == [always])
    #expect(rig.settings.value.projectAllowlists == ["/work/a": ["make bundle"]])
  }

  @Test
  func aNodThatDoesNotAnswerIsNotSaidToHaveForgotten() async {
    let rig = Rig(asking("make bundle"))
    await rig.press("2")
    await rig.answered("p1")
    rig.failure.setValue(.unreachable("no reply"))
    await rig.undo("p1")
    #expect(rig.settings.value.projectAllowlists.isEmpty)
    #expect(rig.line("p1").contains("this chat may allow it until Nod restarts"))
    #expect(!rig.store.state.isStartingRuntime)
    rig.failure.setValue(nil)
    #expect(rig.canUndo("p1"))
    await rig.undo("p1")
    #expect(await rig.sent.commands == [always, forget])
  }

  // MARK: Without a rule

  @Test
  func whatHasNoRuleLastsUntilNodRestarts() async {
    let rig = Rig(asking("tracker/create_issue", kind: "mcpTool"))
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.line("p1") == "Allowed until Nod restarts: every use of tracker/create_issue")
    #expect(rig.canUndo("p1"))
    await rig.write {
      $0.add(
        "sessionStarted",
        [
          "engine": "claude", "model": "m", "conversationID": "c", "resumed": false,
          "sameRun": true,
        ])
    }
    #expect(rig.canUndo("p1"), "the same Nod goes on")
    await rig.write { $0.session(model: "claude-opus-4-8") }
    #expect(!rig.canUndo("p1"))
    #expect(rig.line("p1").hasPrefix("Was allowed until Nod restarted"))
  }

  @Test
  func undoingWhatHasNoRuleIsUpToTheRunningNod() async {
    let rig = Rig(asking("/etc/hosts", kind: "editOutsideWorktree"))
    await rig.press("2")
    await rig.answered("p1")
    rig.failure.setValue(.unreachable("no reply"))
    await rig.undo("p1")
    #expect(rig.canUndo("p1"))
    #expect(rig.store.state.sendError != nil)
    rig.failure.setValue(nil)
    await rig.undo("p1")
    #expect(
      await rig.sent.commands.last
        == .forgetPermission(.init(kind: .editOutsideWorktree, subject: "/etc/hosts")))
  }

  @Test
  func nothingChosenForOneAskMeetsTheSameNumberInTheNextRun() async {
    let rig = Rig(asking("swift test --filter Relay"))
    await rig.press("2")
    #expect(rig.store.state.card.rule == 0)
    await rig.write {
      $0.session(model: "claude-opus-4-8")
      $0.user("On", id: "u2")
      $0.turn(2)
      $0.ask("p1", subject: "make bundle", reason: "")
    }
    #expect(rig.store.state.cardDraft("p1").rule == nil)
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.settings.value.projectAllowlists == ["/work/a": ["make bundle"]])
    #expect(rig.store.state.keptAlways.count == 1)
  }

  @Test
  func anAnswerThatNeverArrivedLeavesNoRuleBehind() async {
    let rig = Rig(asking("make bundle"))
    rig.failure.setValue(.rejected("no open ask p1"))
    await rig.press("2")
    #expect(rig.settings.value.projectAllowlists.isEmpty)
    #expect(rig.store.state.rulesToKeep.isEmpty)
    #expect(rig.store.state.sendError == "no open ask p1")
  }

  @Test
  func sideChatsAskAndLoopsWithoutAProjectWorkTheSame() async {
    let rig = Rig(asking("make bundle"), project: nil, policy: .reviewHunks)
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.settings.value.shellAllowlist == ["make bundle"])
    await rig.undo("p1")
    #expect(rig.settings.value.shellAllowlist.isEmpty)
  }

  // MARK: Words

  @Test
  func theCardSaysWhatAlwaysCoversBeforeTheClick() throws {
    func coverage(_ subject: String, _ kind: String = "shell", project: String? = "Relay")
      throws -> String?
    {
      let ask = try #require(asking(subject, kind: kind).transcript.openAsks.first)
      return NodAlwaysWords.coverage(ask, project: project)
    }
    #expect(
      try coverage("a && b") == "Always covers this exact command, in every Nod loop of Relay.")
    #expect(
      try coverage("make", project: nil)
        == "Always covers this exact command, alone or joined with other commands you allow, "
        + "in every Nod loop on this Mac.")
    #expect(
      try coverage("cat <<X\na\nX")
        == "Always covers this exact script, 3 lines, in every Nod loop of Relay.")
    #expect(try coverage("https://x.app", "network")?.contains("this exact address") == true)
    #expect(
      try coverage("tracker/create", "mcpTool")
        == "Allow until Nod restarts covers every use of this tool, whatever Nod gives it, "
        + "in this chat only.")
    #expect(try coverage("swift test --filter X") == nil, "the second card says it")
  }

  @Test
  func aScriptIsNamedByItsLengthAndNeverByItsFirstLine() async throws {
    let script = "python3 - <<'PY'\r\n" + String(repeating: "print(1)\n", count: 26) + "PY\n"
    let rig = Rig(asking(script))
    let rule = try #require(NodAlwaysRule.rules(for: rig.store.state.transcript.openAsks[0]).first)
    #expect(rule.title == "Only this exact script, 28 lines")
    #expect(rule.code == nil)
    await rig.press("2")
    await rig.answered("p1")
    #expect(rig.line("p1") == "Always allowed: this exact script, 28 lines")
    #expect(NodAlwaysRule.script("make && make") == nil)
  }

  @Test
  func aChatOfAnEarlierVersionStillReads() throws {
    for (subject, words) in [
      ("make", "Always allowed: this exact command make"),
      ("swift test --filter X", "You always allow swift test --filter X"),
      ("cd a\nswift test --filter X", "You always allow this exact script, 2 lines"),
    ] {
      var log = asking(subject)
      log.add("permissionResolved", ["askID": "p1", "decision": "alwaysAllow"])
      let card = try #require(log.transcript.permission { _ in true })
      #expect(NodAlwaysWords.line(card, nil).spoken == words)
    }
  }
}

extension NodAlwaysTests {
  @Test
  func onlyWhatNodForgotIsShownAsTakenBack() {
    var log = NodLog.working
    for (id, kind, subject) in [
      ("p1", "shell", "make bundle"), ("p2", "shell", "make lint"),
      ("p3", "network", "make bundle"),
    ] {
      log.ask(id, kind: kind, subject: subject, reason: "")
      log.add("permissionResolved", ["askID": id, "decision": "alwaysAllow"])
    }
    log.add("permissionForgotten", ["kind": "shell", "subject": "make bundle"])
    let forgotten = ["p1", "p2", "p3"].filter { id in
      log.transcript.permission { $0.ask.askID == id }?.isForgotten == true
    }
    #expect(forgotten == ["p1"])
  }

  @Test
  func aLoopOnAnotherMachineSendsItsRulesThereAndOffersNoUndo() async throws {
    let loop = try #require(NodHostedLoop(projectPath: "ssh://dev@box/srv/app", nodeID: UUID()))
    for (kind, subject, keep) in [
      ("shell", "swift build && make", ["= swift build && make"]),
      ("network", "git push origin topic", ["git push origin topic"]),
      ("mcpTool", "tracker/create_issue", []),
    ] {
      let rig = Rig(asking(subject, kind: kind), project: loop.projectPath, hosted: loop)
      await rig.press("2")
      #expect(rig.sentToHost.value.map(\.command) == [always])
      #expect(rig.sentToHost.value.map(\.keep) == [keep])
      await rig.answered("p1")
      #expect(!rig.canUndo("p1"))
      #expect(rig.settings.value == NodSettings())
      #expect(await rig.sent.commands.isEmpty)
      #expect(!rig.line("p1").contains("on your list before"))
    }
  }
}

extension NodAlwaysTests {
  @Test
  func anAlwaysTheProviderKeepsIsNotWrittenDown() async {
    let rig = Rig(provided("chat"))
    await rig.press("2")
    await rig.answered("p1")
    #expect(await rig.sent.commands == [always])
    #expect(rig.settings.value.shellAllowlist.isEmpty)
    #expect(rig.settings.value.projectAllowlists.isEmpty)
    #expect(rig.line("p1") == "Allowed until Nod restarts: this exact command make bundle")
  }

  @Test
  func whereTheProviderKeepsNoneThereIsNoAlways() async throws {
    let rig = Rig(provided("never"))
    let ask = try #require(rig.card("p1")?.ask)
    #expect(NodAlwaysWords.coverage(ask, project: "a") == nil)
    await rig.press("2")
    #expect(await rig.sent.commands.isEmpty)
    await rig.press("1")
    #expect(
      await rig.sent.commands == [
        .resolvePermission(.init(askID: "p1", decision: .allowOnce))
      ])
  }

  @Test
  func anAlwaysForAToolSaysWhatItCovers() async throws {
    let rig = Rig(provided("chat", kind: "mcpTool", subject: "tracker/create_issue"))
    let ask = try #require(rig.card("p1")?.ask)
    #expect(NodAlwaysWords.title(ask) == "Always this tool, in this chat")
    #expect(
      NodAlwaysWords.coverage(ask, project: "a")
        == "Always this tool, in this chat covers every use of this tool, "
        + "whatever Nod gives it, in this chat only.")
    await rig.press("2")
    #expect(await rig.sent.commands == [always])
    #expect(rig.settings.value.projectAllowlists.isEmpty)
  }
}
