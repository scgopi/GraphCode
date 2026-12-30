import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A chat that was running when GraphCode was updated goes on with the Nod it was started with.
@MainActor
@Suite
struct NodProgramTests {
  private func session(_ log: inout NodLog, program: String? = nil, resumed: Bool = false) {
    var fields: [String: Any] = [
      "engine": "claude", "model": "m", "conversationID": "c", "resumed": resumed,
    ]
    fields["program"] = program
    log.add("sessionStarted", fields)
  }

  private func makeStore(
    loopType: LoopType = .sketch, side: NodSideContext? = nil, clock: TestClock<Duration> = .init(),
    isFinished: Bool = false,
    isEarlier: @escaping @Sendable (String?) -> Bool = { $0 != "new" }
  ) -> TestStoreOf<NodChatFeature> {
    var state = NodChatFeature.State(
      nodeID: UUID(), stateDirectory: URL(fileURLWithPath: "/tmp/nod-program"), loopTitle: "M",
      loopType: loopType)
    state.side = side
    state.isFinished = isFinished
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_000))
      $0.continuousClock = clock
      $0.nodClient.runsEarlierNod = { _, program in isEarlier(program) }
    }
    store.exhaustivity = .off
    return store
  }

  @Test func aChatOnAnEarlierNodSaysSoAndOffersARestartOnceItsTurnIsOver() async {
    let store = makeStore()
    var log = NodLog()
    session(&log)
    log.user("Go", id: "u1")
    log.turn(1)
    await store.send(.eventsReceived(log.records))
    await store.receive(\.program)
    #expect(NodNotice(store.state) == .earlierNod(host: nil, canRestart: false))
    #expect(!NodChatPhase(store.state).needsPerson)
    await store.send(.program(.restartTapped))
    #expect(!store.state.restartOffer.isUnderWay)

    log.endTurn(1)
    await store.send(.eventsReceived([log.records.last!]))
    #expect(NodNotice(store.state) == .earlierNod(host: nil, canRestart: true))
    await store.send(.program(.restartTapped))
    await store.receive(\.delegate.newerNodWanted)
    #expect(NodNotice(store.state) == nil)
    #expect(NodChatPhase(store.state) == .starting)

    session(&log, program: "new", resumed: true)
    await store.send(.eventsReceived([log.records.last!]))
    await store.finish(timeout: .seconds(1))
    #expect(NodNotice(store.state) == nil)
    #expect(NodChatPhase(store.state) == .ready)
    await store.skipInFlightEffects()
  }

  @Test func aChatOnTheInstalledNodSaysNothing() async {
    let store = makeStore()
    var log = NodLog()
    session(&log, program: "new")
    await store.send(.eventsReceived(log.records))
    await store.finish()
    #expect(store.state.restartOffer == NodRestartOffer())
    #expect(NodNotice(store.state) == nil)
  }

  @Test func aNoticePutAwayStaysAway() async {
    let store = makeStore()
    var log = NodLog()
    session(&log)
    await store.send(.eventsReceived(log.records))
    await store.receive(\.program)
    await store.send(.program(.putAway))
    #expect(NodNotice(store.state) == nil)
    log.user("Go", id: "u1")
    log.turn(1)
    log.endTurn(1)
    await store.send(.eventsReceived(Array(log.records.suffix(3))))
    await store.finish()
    #expect(NodNotice(store.state) == nil)
  }

  /// A look at a run that is over says nothing about the one after it.
  @Test func aLateAnswerAboutTheRunBeforeIsDropped() async {
    let store = makeStore(isEarlier: { _ in false })
    var log = NodLog()
    session(&log)
    session(&log, program: "new", resumed: true)
    await store.send(.eventsReceived(log.records))
    await store.send(.program(.checked(run: 1, isOnEarlierNod: true)))
    #expect(NodNotice(store.state) == nil)
    await store.send(.program(.checked(run: 2, isOnEarlierNod: true)))
    #expect(NodNotice(store.state) != nil)
  }

  /// Restarting a finished loop is refused, so it is not offered. A side chat ends with the app.
  @Test func nothingIsOfferedWhereARestartIsNoHelp() async {
    let side = makeStore(side: NodSideContext())
    var log = NodLog()
    session(&log)
    await side.send(.eventsReceived(log.records))
    await side.finish()
    #expect(!side.state.restartOffer.isOnEarlierNod)

    let goal = makeStore(loopType: .goalBased)
    log.user("Go", id: "u1")
    log.turn(1)
    log.goalCheck(turn: 1, met: true, clauses: [("done", true, nil)])
    log.endTurn(1)
    await goal.send(.eventsReceived(log.records))
    await goal.receive(\.program)
    #expect(goal.state.restartOffer.isOnEarlierNod)
    #expect(NodNotice(goal.state) == nil)
  }

  @Test func aRestartThatDoesNotComeIsToldAndOfferedAgain() async {
    let clock = TestClock()
    let store = makeStore(clock: clock)
    var log = NodLog()
    session(&log)
    await store.send(.eventsReceived(log.records))
    await store.receive(\.program)
    await store.send(.program(.restartTapped))
    await store.receive(\.delegate.newerNodWanted)
    await clock.advance(by: NodChatFeature.restartPatience)
    await store.receive(\.program)
    #expect(store.state.sendError?.hasPrefix("Nod has not started again") == true)
    #expect(NodNotice(store.state) == .earlierNod(host: nil, canRestart: true))
  }

  @Test func aMessageToAnEarlierNodStartsTheChatAgainAndGoesOutOnce() async {
    let clock = TestClock()
    let process = LockIsolated<Int32?>(100)
    let sent = LockIsolated<[Int32?]>([])
    let store = makeStore(clock: clock)
    store.dependencies.nodClient.processToRenew = { _ in process.value }
    store.dependencies.nodClient.process = { _ in process.value }
    store.dependencies.nodClient.send = { _, _ in
      guard process.value != nil else { throw NodControlError.unreachable("connect") }
      sent.withValue { $0.append(process.value) }
    }
    var log = NodLog()
    session(&log)
    await store.send(.eventsReceived(log.records))
    await store.receive(\.program)

    await store.send(.draftChanged("Go on"))
    await store.send(.commandReturnPressed)
    await store.receive(\.delegate.newerNodWanted)
    #expect(NodNotice(store.state) == nil)
    #expect(store.state.isWriting)
    await clock.advance(by: .seconds(1))
    #expect(sent.value.isEmpty)

    process.setValue(nil)
    await clock.advance(by: .seconds(1))
    await store.receive(\.commandFinished)
    #expect(sent.value.isEmpty)
    process.setValue(200)
    await clock.advance(by: .seconds(1))
    await store.receive(\.commandFinished)
    #expect(sent.value == [200])
    #expect(!store.state.restartOffer.isUnderWay)
    #expect(!store.state.isWriting)
    await store.skipInFlightEffects()
  }

  @Test func aMessageGoesOutAtOnceWhenTheChatMayNotBeStartedAgain() async {
    for isFinished in [false, true] {
      let sent = LockIsolated(0)
      let asked = LockIsolated(0)
      let store = makeStore(isFinished: isFinished)
      store.dependencies.nodClient.processToRenew = { _ in
        asked.withValue { $0 += 1 }
        return nil
      }
      store.dependencies.nodClient.process = { _ in 100 }
      store.dependencies.nodClient.send = { _, _ in sent.withValue { $0 += 1 } }
      var log = NodLog()
      session(&log)
      await store.send(.eventsReceived(log.records))
      await store.receive(\.program)
      await store.send(.draftChanged("Go on"))
      await store.send(.returnPressed)
      await store.receive(\.commandFinished)
      #expect(sent.value == 1)
      #expect(asked.value == (isFinished ? 0 : 1))
      #expect(!store.state.restartOffer.isUnderWay)
      await store.skipInFlightEffects()
    }
  }

  @Test func theChatTellsWhenSomethingIsInItsBox() async {
    let told = LockIsolated<[Bool]>([])
    let store = makeStore()
    store.dependencies.nodClient.setWriting = { _, isWriting in
      told.withValue { $0.append(isWriting) }
    }
    await store.send(.draftChanged("H"))
    await store.send(.draftChanged("He"))
    await store.send(.draftChanged(""))
    await store.finish()
    #expect(told.value == [true, false])
  }

  @Test func onlyAHostWithThisVersionIsKnownToHaveTheSameNod() throws {
    let loop = try #require(NodHostedLoop(projectPath: "ssh://dev@box/srv/app", nodeID: UUID()))
    func isCurrent(_ version: String, problem: String? = nil, host: String = "ssh://dev@box")
      -> Bool
    {
      var notes = HostNodNotes()
      notes.hosts[host] = .init(version: version, problem: problem)
      return NodProgram.isHostCurrent(loop, notes: notes, version: "2.0")
    }
    #expect(isCurrent("2.0"))
    #expect(!isCurrent("1.0"))
    #expect(!isCurrent("2.0", problem: "no room"))
    #expect(!isCurrent("2.0", host: "ssh://dev@other"))
  }

  @Test func theInstalledProgramIsAskedOnceForEachFile() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-program-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let binary = folder.appendingPathComponent("graphcode-nod")
    let asked = folder.appendingPathComponent("asked")
    func install(_ answer: String) throws {
      try? FileManager.default.removeItem(at: binary)
      try Data("#!/bin/sh\necho x >>'\(asked.path)'\n\(answer)\n".utf8).write(to: binary)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    }
    let program = NodInstalledProgram()
    try install("echo 0123456789abcdef")
    #expect(await program.name(of: binary) == "0123456789abcdef")
    #expect(await program.name(of: binary) == "0123456789abcdef")
    #expect(try String(contentsOf: asked, encoding: .utf8) == "x\n")
    try install("echo fedcba9876543210")
    #expect(await program.name(of: binary) == "fedcba9876543210")
    // A Nod from before the question ends with an error, and another program is none.
    try install("echo unknown option >&2; exit 1")
    #expect(await program.name(of: binary) == nil)
    try install("echo hello")
    #expect(await program.name(of: binary) == nil)
    #expect(await program.name(of: folder.appendingPathComponent("none")) == nil)
    #expect(!NodProgram.isAnother(nil, than: nil))
    #expect(NodProgram.isAnother(nil, than: "a"))
    #expect(!NodProgram.isAnother("a", than: "a"))
  }

  /// A killed runtime leaves its socket behind.
  @Test func aSocketNobodyListensOnIsNoRunningChat() throws {
    let path = "/tmp/nodprog-\(UUID().uuidString.prefix(8)).sock"
    defer { unlink(path) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    try #require(bound == 0 && listen(listener, 1) == 0)
    #expect(NodControlSocket.isAnswering(at: path))
    close(listener)
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(!NodControlSocket.isAnswering(at: path))
  }
}
