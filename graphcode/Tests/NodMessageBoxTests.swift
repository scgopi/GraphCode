import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodMessageBoxTests {
  private func state(_ log: NodLog = NodLog()) -> NodChatFeature.State {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(fileURLWithPath: "/tmp/nod-box"), loopTitle: "Box",
      loopType: .sketch, goal: nil)
    state.transcript = log.transcript
    return state
  }

  private func makeStore(_ state: NodChatFeature.State, files: [String] = [])
    -> TestStoreOf<NodChatFeature>
  {
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying([])
      $0.nodFiles.list = { _ in files }
      $0.date = .constant(Date(timeIntervalSince1970: 1_790_000_000))
      $0.continuousClock = ImmediateClock()
    }
    store.exhaustivity = .off
    return store
  }

  private var doneLog: NodLog {
    var log = NodLog()
    log.session()
    log.user("Go", id: "u1")
    log.turn(1)
    log.say("Done", turn: 1, id: "m1")
    log.endTurn(1)
    return log
  }

  // MARK: Menus

  @Test
  func theArrowKeysAndReturnPickFromTheMenu() async {
    let store = makeStore(state(doneLog))
    await store.send(.draftChanged("/"))
    for _ in 0..<4 { await store.send(.menuMoved(1)) }
    #expect(store.state.menu?.selected == .command(NodSlashCommand.all[4]))
    await store.send(.returnPressed)
    await store.receive(\.menuItemChosen)
    await store.receive(\.slashCommandChosen)
    #expect(store.state.draft == "/side ")
    #expect(store.state.menuIndex == 0)
  }

  @Test
  func aCommandTypedToItsEndRunsAtOnce() async {
    let store = makeStore(state(doneLog))
    await store.send(.draftChanged("/fork"))
    await store.send(.returnPressed)
    await store.receive(\.forkMenuToggled)
    #expect(store.state.forkMenuMessageID == "m1")
    #expect(store.state.draft.isEmpty)
  }

  @Test
  func theFirstAtAsksForLoopsAndFiles() async {
    let store = makeStore(state(doneLog), files: ["Sources/Panel.swift", "README.md"])
    await store.send(.draftChanged("See @"))
    await store.receive(\.mentionsWanted)
    await store.receive(\.delegate.mentionsNeeded)
    let loop = NodMention(
      title: "Panel work", kind: .loop(id: UUID(), isRunning: true, detail: "Running"))
    await store.send(.mentionsSupplied([loop], directory: "/repo"))
    await store.receive(\.filesRead)
    await store.send(.draftChanged("See @pan"))
    let items = store.state.menu?.items ?? []
    #expect(items.contains(.mention(loop)))
    #expect(
      items.contains { item in
        if case .mention(let mention) = item { return mention.title == "Panel.swift" }
        return false
      })
  }

  @Test
  func thePlusMenusFileChoiceTakesTheAtAway() async {
    let store = makeStore(state(doneLog))
    await store.send(.draftChanged("See @"))
    await store.send(.menuItemChosen(.chooseFile, alternate: false))
    #expect(store.state.draft == "See ")
    #expect(store.state.filePickRequests == 1)
  }

  @Test
  func onlyTheOtherLoopsOfTheGraphAreOffered() {
    let me = LoopNode(title: "Me")
    let other = LoopNode(title: "Other")
    let graph = LoopGraph(
      scope: LoopGraphScope(projectPath: "/repo", name: "repo"), nodes: [me, other])
    #expect(NodMention.loops(in: graph, besides: me.id).map(\.title) == ["Other"])
  }

  // MARK: Where a chat stands

  @Test
  func aStoppedTurnIsNotAFinishedOne() {
    var log = NodLog()
    log.session()
    log.turn(1)
    if case .running = NodChatPhase(state(log)) {} else { Issue.record("not running") }
    log.add(
      "turnEnded", ["turn": 1, "filesChanged": 2, "added": 3, "removed": 0, "stopped": true])
    #expect(NodChatPhase(state(log)) == .stopped)
    #expect(NodChatPhase(state(doneLog)) == .ready)

    let notes = rows(log).compactMap { row -> String? in
      if case .stopped(let text, _, _) = row.content { return text } else { return nil }
    }
    #expect(notes.count == 1)
    #expect(notes.first?.hasPrefix("You stopped Nod, ") == true)
    #expect(notes.first?.hasSuffix("Edits to 2 files were kept.") == true)
  }

  @Test(arguments: [
    (["bun run dev"], " “bun run dev” goes on running."),
    (["a", "b"], " 2 commands go on running."),
  ])
  func aStopSaysWhatGoesOnRunning(commands: [String], words: String) {
    var log = NodLog()
    log.session()
    log.turn(1)
    log.add(
      "turnEnded",
      [
        "turn": 1, "filesChanged": 2, "added": 3, "removed": 0, "stopped": true,
        "goesOn": commands,
      ])
    let notes = rows(log).compactMap { row -> String? in
      if case .stopped(let text, _, _) = row.content { return text } else { return nil }
    }
    #expect(notes.count == 1)
    #expect(notes.first?.hasSuffix(". Edits to 2 files were kept." + words) == true)
  }

  @Test
  func aTurnARestartCutIsNotOneThePersonStopped() {
    func note(_ log: NodLog) -> (text: String, canContinue: Bool, canUndo: Bool)? {
      rows(log).lazy.compactMap { row -> (String, Bool, Bool)? in
        guard case .stopped(let text, let canContinue, let canUndo) = row.content else {
          return nil
        }
        return (text, canContinue, canUndo)
      }.first
    }
    var log = NodLog()
    log.session()
    log.user("Go", id: "u1")
    log.turn(1)
    log.hunk(
      "h1", turn: 1, file: "a.swift", header: "@@", diff: "+a", added: 1, removed: 0, auto: true)
    var killed = log
    killed.session()
    #expect(note(killed)?.text == "Stopped by a restart.")

    log.user("Then this", id: "u2")
    log.add(
      "turnEnded",
      ["turn": 1, "filesChanged": 1, "added": 1, "removed": 0, "stopped": true, "cut": true])
    log.session()
    #expect(note(log)?.text.hasPrefix("Stopped by a restart, ") == true)
    #expect(note(log)?.text.hasSuffix("Edits to 1 file were kept.") == true)
    #expect(note(log)?.canContinue == true && note(log)?.canUndo == false)

    log.add("turnStarted", ["turn": 2, "origin": "steer"])
    #expect(note(log)?.canContinue == false)
    #expect(log.transcript.turns.last?.prompt == nil)
    #expect(log.transcript.queued.map(\.id) == ["u2"])
  }

  @Test
  func aLostConnectionIsToldFromOtherErrors() {
    var lost = doneLog
    lost.failure("engineError", "API Error: Connection error (ECONNRESET)")
    var other = doneLog
    other.failure("engineError", "Unexpected token in tool input")
    #expect(NodNotice(state(lost))?.title == "Nod lost its connection to Anthropic")
    #expect(NodNotice(state(other))?.title == "Nod stopped because of an error")
    #expect(NodChatPhase(state(lost)).needsPerson)
  }

  @Test
  func aCardPutAwayStaysAwayUntilTheNextFailure() async throws {
    var log = doneLog
    log.failure("engineError", "first")
    let store = makeStore(state(log))
    #expect(NodNotice(store.state) != nil)
    await store.send(.noticeDismissed)
    #expect(NodNotice(store.state) == nil)
    log.failure("engineError", "second")
    let record = try #require(log.records.last)
    await store.send(.eventsReceived([record]))
    #expect(NodNotice(store.state) == .failed("second"))
  }

  @Test
  func signingInStartsTheRuntimeAgainSoThatItReadsTheKey() async {
    var state = state()
    state.isSigningIn = true
    let store = makeStore(state)
    await store.send(.signedIn)
    #expect(!store.state.isSigningIn)
    await store.receive(\.delegate.restartNeeded)
  }

  // MARK: Dividers and search

  private func rows(_ log: NodLog, leftAt: Date? = nil) -> [NodRow] {
    NodRowBuilder().update(
      NodRowInput(
        transcript: log.transcript, hasAfterTurn: false,
        style: NodMarkdownStyle(), leftAt: leftAt)
    ).rows
  }

  @Test
  func aLineMarksANewDayAndWhatHappenedWhileThePersonWasAway() throws {
    let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-100)
    var log = NodLog(startingAt: start)
    log.session()
    log.turn(1)
    log.endTurn(1)
    for number in 0..<120 { log.usage(cost: Double(number), context: 0.1) }
    log.turn(2, origin: "timer")
    log.endTurn(2)
    let left = try #require(log.transcript.turns.first?.startedAt).addingTimeInterval(30)

    let dividers = rows(log, leftAt: left).compactMap { row -> String? in
      if case .divider(let text, _) = row.content { return text } else { return nil }
    }
    #expect(dividers == ["Today", "New since you left, \(NodMoment.time(left))"])
  }

  @Test
  func aSearchLooksInsideFoldedSteps() {
    var log = NodLog()
    log.session()
    log.turn(1)
    log.tool("t", turn: 1, tool: "Bash", title: "ls", summary: "exit 0", output: "Needle.swift")
    log.say("A needle, and another needle.", turn: 1, id: "m1")
    log.endTurn(1)
    var input = NodRowInput(
      transcript: log.transcript, hasAfterTurn: false,
      style: NodMarkdownStyle())
    input.opensEverything = true
    let matches = NodSearch.find("needle", in: NodRowBuilder().allRows(input))
    #expect(matches.map(\.occurrence) == [0, 0, 1])
    #expect(matches.first?.opens == ["1.act:tool:t", "1.tool:t"])
    #expect(matches.last?.opens == [])
  }
}
