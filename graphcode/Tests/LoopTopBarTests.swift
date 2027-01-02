import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// What the bar over a loop says and leaves out. That it stays in the window's title row is in
/// `NodWindowSizeTests`, as only a real window can tell.
@MainActor
@Suite
struct LoopTopBarTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func content(
    _ node: LoopNode, path: String = "/Users/me/wd/graphcode", chat: NodChatFeature.State? = nil
  ) -> LoopTopBarContent {
    LoopTopBarContent(
      node: node, projectName: "graphcode", projectPath: path, now: now, chat: chat)
  }

  private func node(
    _ state: LoopState, usage: UsageSample? = nil, metrics: [Double] = []
  ) -> LoopNode {
    LoopNode(
      title: "Trim tokens", loopType: .goalBased,
      goal: GoalSpec(
        summary: "tokens per request under 1.2", metricCommand: "./metric.sh",
        metricDirection: .minimize),
      usage: usage,
      metricHistory: metrics.map { MetricSample(value: $0, recordedAt: now) },
      state: state, createdAt: now.addingTimeInterval(-4 * 86400 - 4 * 3600))
  }

  private func fact(_ name: String, _ content: LoopTopBarContent) -> String? {
    content.facts.first { $0.name == name }?.value
  }

  // MARK: Words

  @Test
  func aFinishedLoopSaysSoInOneWord() {
    let bar = content(node(.succeeded, usage: UsageSample(inputTokens: 597_900_000)))

    #expect(bar.folder == "graphcode")
    #expect(bar.title == "Trim tokens")
    #expect(bar.state == "Done")
    #expect(bar.tone == .good)
    #expect(bar.doing == nil, "what it did last is in the details")
    #expect(bar.spend == "4d 4h, 597.9M tokens")
  }

  @Test
  func tokensNobodyReportedAreNotNamed() {
    #expect(content(node(.succeeded)).spend == "4d 4h")
    #expect(fact("Used", content(node(.succeeded))) == nil)
  }

  @Test(
    arguments: [
      (LoopState.awaitingInput, "Needs you", LoopTopBarContent.Tone.attention),
      (.blocked, "Blocked", .attention), (.failed, "Failed", .bad), (.stopped, "Stopped", .quiet),
    ] as [(LoopState, String, LoopTopBarContent.Tone)])
  func everyStateHasAWordAndATone(
    _ state: LoopState, _ word: String, _ tone: LoopTopBarContent.Tone
  ) {
    let bar = content(node(state))
    #expect(bar.state == word)
    #expect(bar.tone == tone)
  }

  @Test
  func aGoalLoopSaysWhichPassAndWhetherItGetsBetter() {
    let bar = content(node(.running, metrics: [1.42, 1.10]))
    #expect(bar.progress?.pass == "Pass 2")
    #expect(bar.progress?.change == "23% better")
  }

  @Test
  func theDetailsHaveWhatTheBarLeavesOut() {
    let bar = content(node(.succeeded, usage: UsageSample(inputTokens: 1200)))
    #expect(fact("State", bar) == "Done")
    #expect(fact("Started", bar)?.hasPrefix("4d 4h ago, ") == true)
    #expect(fact("Used", bar) == "1k tokens")
    #expect(fact("Folder", bar)?.hasSuffix("wd/graphcode") == true)
    #expect(Set(bar.facts.map(\.name)).count == bar.facts.count)
  }

  @Test
  func aFolderOnAnotherComputerIsMarked() {
    let bar = content(node(.succeeded), path: "ssh://dev@build-box/srv/graphcode")
    #expect(bar.isRemote)
    #expect(fact("Folder", bar) == "graphcode")
    #expect(!content(node(.succeeded)).isRemote)
  }

  // MARK: Nod

  private func chat(_ log: NodLog, goal: String? = nil) -> NodChatFeature.State {
    var chat = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(fileURLWithPath: "/tmp/none"), loopTitle: "Trim tokens",
      loopType: .goalBased)
    chat.transcript = log.transcript
    chat.goal = goal
    return chat
  }

  @Test
  func aNodChatSaysWhereItStandsAndHowFarItsGoalIs() {
    var log = NodLog()
    log.session()
    log.user("Go on", id: "u1")
    log.turn(1)
    log.say("Two tests still fail.", turn: 1, id: "a1")
    log.goalCheck(turn: 1, met: false, clauses: [("a", true, nil), ("b", false, nil)])
    log.endTurn(1)

    let bar = content(node(.running), chat: chat(log, goal: "All tests pass"))
    #expect(bar.state == "Ready")
    #expect(bar.goal == "Goal 1 of 2")
    #expect(bar.spend == nil, "its state says how long")
    #expect(content(node(.running), chat: chat(log)).goal == nil)
    #expect(content(node(.running), chat: chat(NodLog(), goal: "All")).goal == "Goal set")
  }

  @Test
  func aNodChatThatAsksNeedsYou() {
    var log = NodLog()
    log.session()
    log.user("Push it", id: "u1")
    log.turn(1)
    log.ask("ask1", subject: "git push", reason: "It leaves this Mac")

    let bar = content(node(.running), chat: chat(log))
    #expect(bar.state == "Needs you")
    #expect(bar.tone == .attention)
  }

  // MARK: Controls

  @Test
  func aNarrowPaneKeepsNewTabAndThePanel() {
    let terminal = LoopBarButton.Situation(hasLoopPanel: true)
    let nod = LoopBarButton.Situation(hasSidePanel: true, showsChat: true, hasLoopPanel: true)
    #expect(
      LoopBarButton.shown(in: terminal, pane: 1200)
        == [.restart, .graph, .splitRight, .splitDown, .newTab, .loopPanel])
    #expect(LoopBarButton.shown(in: terminal, pane: 380) == [.newTab, .loopPanel])
    #expect(LoopBarButton.shown(in: nod, pane: 1200) == [.sideChat, .newTab, .sidePanel])
    #expect(LoopBarButton.shown(in: nod, pane: 380) == [.newTab, .sidePanel])
  }

  @Test
  func theTabsTakeThePlaceOfAtMostTwoButtons() {
    let situation = LoopBarButton.Situation(hasLoopPanel: true)
    for pane in stride(from: CGFloat(380), through: 1400, by: 20) {
      let all = LoopBarButton.shown(in: situation, pane: pane)
      let beside = LoopBarButton.shown(
        in: situation, pane: pane, leading: LeftSidebarStyle.least, waiting: 12)
      let hidden = LoopBarButton.shown(in: situation, pane: pane, leading: 0, waiting: 12)
      #expect(beside == all, "the sidebar has its own room, at \(pane)")
      #expect(all.count - hidden.count <= 2)
      #expect(hidden.suffix(2) == [.newTab, .loopPanel])
    }
    #expect(
      LoopBarButton.shown(in: situation, pane: 1400, leading: 0, waiting: 12)
        == LoopBarButton.shown(in: situation, pane: 1400))
  }

  @Test
  func aLoopThatIsOverCannotBeRestarted() {
    let over = LoopBarButton.Situation(isResolved: true)
    #expect(!LoopBarButton.shown(in: over, pane: 1200).contains(.restart))
  }

  @Test
  func aShellInANodLoopSplitsLikeAnyShell() {
    let shell = LoopBarButton.Situation(hasSidePanel: true, showsChat: false)
    #expect(
      LoopBarButton.shown(in: shell, pane: 1200) == [.splitRight, .splitDown, .newTab, .sidePanel])
  }

  /// The words take what is left, and never so much that something has to go into the » menu.
  @Test(arguments: [0, 3, 12], [CGFloat(0), LeftSidebarStyle.least, 248])
  func theWordsLeaveRoomForEverythingBesideThem(_ waiting: Int, _ leading: CGFloat) {
    let situation = LoopBarButton.Situation(hasLoopPanel: true)
    var last: CGFloat = 0
    var lastButtons = 0
    for pane in stride(from: CGFloat(380), through: 2400, by: 10) {
      let buttons = LoopBarButton.shown(
        in: situation, pane: pane, leading: leading, waiting: waiting
      ).count
      let width = LoopTopBarRoom.width(
        pane: pane, leading: leading, buttons: buttons, waiting: waiting)
      let beside = CGFloat(buttons) * 36 + (waiting > 0 ? 100 : 0) + (leading > 0 ? 0 : 270)
      #expect(width == LoopTopBarRoom.least || width + beside <= pane, "at \(pane)")
      // A button that comes back beside the tabs takes its room from the words.
      if pane > 900, buttons == lastButtons { #expect(width >= last, "at \(pane)") }
      (last, lastButtons) = (width, buttons)
    }
  }
}
