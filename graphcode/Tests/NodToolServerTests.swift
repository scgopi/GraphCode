import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Tool servers that are on their way or need a sign-in, as the runtime tells of them.
@MainActor
@Suite
struct NodToolServerTests {
  private func log() -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-60))
    log.session(model: "gpt-5.6-luna", engine: "copilot")
    log.user("What is on my calendar today?", id: "u1")
    log.turn(1)
    log.say(
      "I can’t see your calendar yet. The rest of the plan for today is below.", turn: 1, id: "m1")
    log.add("turnEnded", ["turn": 1, "filesChanged": 0, "added": 0, "removed": 0])
    return log
  }

  private func server(_ state: String, _ more: [String: Any] = [:]) -> [String: Any] {
    [
      "id": "a1", "name": "workiq", "host": "mcp.example.com", "from": "settings", "state": state,
    ].merging(more) { $1 }
  }

  private func lines(_ log: NodLog) -> [String] {
    log.transcript.turns.flatMap(\.items).compactMap {
      if case .serverLine(let line) = $0 { return line.server.line } else { return nil }
    }
  }

  private func serverLines(_ log: NodLog) -> [NodTranscript.ServerLine] {
    log.transcript.turns.flatMap(\.items).compactMap {
      if case .serverLine(let line) = $0 { return line } else { return nil }
    }
  }

  private func chat(_ log: NodLog) -> NodChatFeature.State {
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Today", loopType: .sketch)
    state.transcript = log.transcript
    return state
  }

  @Test
  func theNewestListIsShownAndNothingWaitsForThePerson() {
    var log = log()
    log.add("toolServers", ["servers": [server("needsSignIn")]])
    #expect(log.transcript.shownToolServer?.title == "Sign in to workiq")
    let state = chat(log)
    #expect(NodNotice(state) == nil)
    #expect(!NodChatPhase(state).needsPerson)
    let fold = NodSessionFold(records: log.records)
    #expect(fold.failure == nil)
    #expect(fold.turnPresence == .idle)
    log.add("toolServers", ["servers": []])
    #expect(log.transcript.shownToolServer == nil)
    #expect(lines(log).isEmpty)
  }

  @Test
  func aSignInLeavesOneLineAndNoCard() {
    var log = log()
    log.add("toolServers", ["servers": [server("pageOpen", ["pageHost": "login.example.com"])]])
    log.add("toolServers", ["servers": [server("signedIn")]])
    log.add("toolServers", ["servers": []])
    #expect(log.transcript.shownToolServer == nil)
    #expect(lines(log) == ["Signed in to workiq. Nod can use its tools now."])
  }

  @Test
  func whereNobodyCanSignInThereIsOneLineAlsoAfterARestart() {
    var first = log()
    let list = ["servers": [server("needsSignIn", ["isLineOnly": true])]]
    first.add("toolServers", list)
    first.add("toolServers", list)
    var second = NodLog(after: first)
    second.session(model: "gpt-5.6-luna", engine: "copilot")
    second.add("toolServers", list)
    let transcript = NodTranscript(replaying: first.records + second.records)
    #expect(transcript.shownToolServer == nil)
    #expect(transcript.turns.flatMap(\.items).filter { $0.id.hasPrefix("server:") }.count == 1)
    #expect(lines(first) == ["workiq needs a sign-in, so Nod works without its tools."])
  }

  @Test
  func whatBecomesOfAServerThatDidNotStartIsSaidInItsOneLine() {
    var log = log()
    log.add("toolServers", ["servers": [server("didNotStart")]])
    #expect(log.transcript.shownToolServer == nil)
    #expect(lines(log) == ["workiq did not start, so Nod works without its tools."])
    log.add("toolServers", ["servers": [server("starting")]])
    #expect(lines(log) == ["Starting workiq"])
    log.add("toolServers", ["servers": [server("started")]])
    log.add("toolServers", ["servers": []])
    #expect(lines(log) == ["workiq is ready. Nod can use its tools now."])
    log.add("toolServers", ["servers": [server("didNotStart")]])
    #expect(lines(log).count == 2)
  }

  @Test
  func oneThatHungTheLastTimeSaysWhyAndCanBeStarted() {
    var log = log()
    log.add("toolServers", ["servers": [server("didNotStart", ["didHangLastTime": true])]])
    #expect(
      lines(log) == [
        "workiq is not started, so Nod works without its tools. Did not start in 60 seconds last time."
      ])
    #expect(serverLines(log).map(\.isCurrent) == [true])
    log.add("toolServers", ["servers": [server("starting")]])
    log.add("toolServers", ["servers": [server("started")]])
    #expect(lines(log) == ["workiq is ready. Nod can use its tools now."])
  }

  @Test
  func oneThatNeedsASignInAfterAllSaysSoInItsLine() {
    var log = log()
    for state in ["didNotStart", "starting", "needsSignIn"] {
      log.add("toolServers", ["servers": [server(state)]])
    }
    #expect(log.transcript.shownToolServer != nil)
    #expect(lines(log) == ["workiq needs a sign-in, so Nod works without its tools."])
    log.add("toolServers", ["servers": [server("signedIn")]])
    log.add("toolServers", ["servers": []])
    #expect(lines(log) == ["Signed in to workiq. Nod can use its tools now."])
  }

  @Test
  func oneThatWasPutAwayStaysALineWithAWayBackAlsoAfterARestart() {
    var log = log()
    log.add("toolServers", ["servers": [server("needsSignIn")]])
    #expect(lines(log).isEmpty)
    let putAway = ["servers": [server("needsSignIn", ["isPutAway": true])]]
    log.add("toolServers", putAway)
    #expect(log.transcript.shownToolServer == nil)
    #expect(serverLines(log).map(\.isCurrent) == [true])
    log.session(model: "gpt-5.6-luna", engine: "copilot")
    #expect(serverLines(log).map(\.isCurrent) == [false])
    log.add("toolServers", putAway)
    #expect(serverLines(log).map(\.isCurrent) == [true])
    #expect(serverLines(log).map(\.server.isPutAway) == [true])
    log.add("toolServers", ["servers": [server("pageOpen")]])
    #expect(log.transcript.shownToolServer != nil)
    #expect(serverLines(log).map(\.server.isPutAway) == [nil])
    log.add("toolServers", ["servers": [server("signedIn")]])
    #expect(lines(log) == ["Signed in to workiq. Nod can use its tools now."])
  }

  @Test
  func oneThatGaveUpBeforeTheFirstMessageIsSaidWithIt() {
    var log = NodLog(startingAt: Date())
    log.session(model: "gpt-5.6-luna", engine: "copilot")
    log.add("toolServers", ["servers": [server("didNotStart")]])
    #expect(lines(log).isEmpty)
    log.user("Hello", id: "u1")
    log.turn(1)
    log.turn(2)
    #expect(lines(log).count == 1)
  }

  @Test
  func afterARestartTheOldLineOffersNothing() {
    var log = log()
    log.add("toolServers", ["servers": [server("didNotStart")]])
    #expect(serverLines(log).map(\.isCurrent) == [true])
    log.session(model: "gpt-5.6-luna", engine: "copilot")
    #expect(serverLines(log).map(\.isCurrent) == [false])
    log.add("toolServers", ["servers": [server("didNotStart")]])
    #expect(serverLines(log).map(\.isCurrent) == [false, true])
  }

  @Test
  func aNewRunStartsWithoutTheOldList() {
    var log = log()
    log.add("toolServers", ["servers": [server("needsSignIn")]])
    #expect(log.transcript.shownToolServer != nil)
    log.session(model: "gpt-5.6-luna", engine: "copilot")
    #expect(log.transcript.shownToolServer == nil)
  }

  @Test
  func aStateOfANewerRuntimeIsLeftOutAndTheRestCounts() {
    var log = log()
    log.add(
      "toolServers", ["servers": [server("somethingNew"), server("needsSignIn", ["id": "b2"])]])
    #expect(log.transcript.toolServers.map(\.id) == ["b2"])
  }

  @Test
  func whatIsNotSurelyThePersonsOwnIsFirstLookedAt() {
    let own = NodToolServer(id: "a", name: "workiq", from: "settings", state: .needsSignIn)
    #expect(!own.isStrange)
    for from in ["project", "unknown", "plugin", "somethingNew", nil] {
      #expect(NodToolServer(id: "a", from: from, state: .needsSignIn).isStrange)
    }
    let plugin = NodToolServer(id: "a", name: "workiq", from: "plugin", state: .needsSignIn)
    #expect(plugin.origin == "from a Copilot plugin. Sign in only if you know it.")
    #expect(NodToolServer(id: "a", state: .needsSignIn).title == "Sign in to a tool server")
  }

  @Test
  func everyStepGoesToTheRuntimeAndARefusalIsQuiet() async {
    let sent = LockIsolated<[NodCommand]>([])
    let isRefused = LockIsolated(false)
    let store = TestStore(initialState: chat(log())) {
      NodChatFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.nodClient.send = { _, command in
        if isRefused.value { throw NodControlError.rejected("this server needs no sign-in") }
        sent.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off
    for step in [NodCommand.SignInServer.Step.begin, .open, .putAway, .start] {
      await store.send(.card(.signInServer(id: "a1", step)))
      await store.finish()
    }
    #expect(
      sent.value == [
        .signInServer(.init(id: "a1", step: .begin)), .signInServer(.init(id: "a1", step: .open)),
        .signInServer(.init(id: "a1", step: .putAway)),
        .signInServer(.init(id: "a1", step: .start)),
      ])
    isRefused.setValue(true)
    await store.send(.card(.signInServer(id: "a1", .begin)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.sendError == nil)
    #expect(!store.state.unavailableCommands.contains("signInServer"))
  }

  @Test
  func theCommandReadsAsTheRuntimeExpectsIt() throws {
    let data = try NodProtocol.makeEncoder().encode(
      NodCommand.signInServer(.init(id: "a1", step: .putAway)))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
    #expect(object == ["type": "signInServer", "id": "a1", "step": "putAway"])
  }

  // MARK: Pictures

  private func draw<V: View>(_ name: String, _ size: CGSize, _ view: V) async throws {
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height, alignment: .top)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.frame = CGRect(origin: .zero, size: size)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("tool-server-\(name).png"))
  }

  @Test
  func theCards() async throws {
    let project: [String: Any] = [
      "name": "tickets", "host": "tickets.example.org", "from": "project",
    ]
    let all = [
      server("needsSignIn"), server("needsSignIn", project),
      server("pageComing"),
      server("pageReady", project.merging(["pageHost": "login.example.org"]) { $1 }),
      server("pageOpen", ["pageHost": "login.example.com"]), server("didNotFinish"),
      ["id": "x", "from": "unknown", "state": "needsSignIn"],
    ]
    let servers = all.compactMap { one -> NodToolServer? in
      var log = log()
      log.add("toolServers", ["servers": [one]])
      return log.transcript.shownToolServer
    }
    #expect(servers.count == all.count)
    let cards = LazyVGrid(
      columns: [GridItem(spacing: 24), GridItem()], alignment: .leading, spacing: 24
    ) {
      ForEach(Array(servers.enumerated()), id: \.offset) { _, server in
        NodToolServerView(server: server) { _ in }
      }
    }
    try await draw("cards", CGSize(width: 1180, height: 680), cards.padding(24))
  }

  @Test
  func inTheWholeChat() async throws {
    var needed = log()
    needed.add("toolServers", ["servers": [server("needsSignIn")]])
    var done = log()
    done.add("toolServers", ["servers": [server("signedIn")]])
    done.add("toolServers", ["servers": []])
    var alone = log()
    alone.add("toolServers", ["servers": [server("needsSignIn", ["isLineOnly": true])]])
    var notStarted = log()
    notStarted.add("toolServers", ["servers": [server("didNotStart")]])
    var putAway = log()
    putAway.add("toolServers", ["servers": [server("needsSignIn", ["isPutAway": true])]])
    for (name, log) in [
      ("needed", needed), ("done", done), ("alone", alone), ("notStarted", notStarted),
      ("putAway", putAway),
    ] {
      let store = Store(initialState: chat(log)) {
        NodChatFeature()
      } withDependencies: {
        $0.nodClient = .replaying(log.records)
        $0.nodFiles.list = { _ in [] }
      }
      try await draw(
        "chat-\(name)", CGSize(width: 820, height: 520),
        NodChatPaneView(store: store, projectName: "today"))
    }
  }
}
