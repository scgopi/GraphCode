import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The chat of a loop that another machine runs.
@MainActor
@Suite
struct NodHostedChatTests {
  private static let loop = NodHostedLoop(projectPath: "ssh://dev@box/srv/app", nodeID: UUID())!

  private static func record(_ seq: Int, _ text: String = "t") -> String {
    #"{"v":1,"seq":\#(seq),"at":"2026-10-01T20:00:00Z","type":"assistantText","turn":1,"messageID":"m\#(seq)","delta":"\#(text)","final":true}"#
      + "\n"
  }

  private func seqs(_ news: NodHostNews?) -> [Int]? {
    guard case .records(let records, _)? = news else { return nil }
    return records.map(\.seq)
  }

  @Test func aLongRecordComesInPiecesAndTheNextStillArrives() throws {
    var tail = NodHostTail()
    let log = Data("log".utf8)
    let long = Self.record(2, String(repeating: "x", count: NodHostLimits.piece * 2))
    let all = Data((Self.record(1) + long + Self.record(3)).utf8)
    var told: [NodHostNews] = []
    while tail.at < all.count {
      let piece = all[tail.at..<min(tail.at + NodHostLimits.piece, all.count)]
      let news = try tail.take(log: log, at: tail.at, data: Data(piece), size: all.count).news
      told += news.map { [$0] } ?? []
    }
    #expect(told.count == 1)
    #expect(seqs(told.first) == [1, 2, 3])
    let next = Data(Self.record(4).utf8)
    let more = try tail.take(log: log, at: tail.at, data: next, size: all.count + next.count)
    #expect(seqs(more.news) == [4])
    guard case .records(_, isWhole: false)? = more.news else {
      Issue.record("the log was told again")
      return
    }
  }

  @Test func anotherLogReplacesWhatIsShown() throws {
    var tail = NodHostTail()
    let first = Data((Self.record(1) + Self.record(2)).utf8)
    _ = try tail.take(log: Data("a".utf8), at: 0, data: first, size: first.count)
    let fresh = Data(Self.record(1).utf8)
    let news = try tail.take(log: Data("b".utf8), at: 0, data: fresh, size: fresh.count).news
    guard case .records(let records, isWhole: true)? = news else {
      Issue.record("\(String(describing: news))")
      return
    }
    #expect(records.map(\.seq) == [1])
  }

  @Test func anAnswerThatIsNoLogIsRefused() throws {
    var tail = NodHostTail()
    let log = Data("a".utf8)
    #expect(throws: NodHostTail.NotALog.self) {
      try tail.take(log: log, at: 5, data: Data(), size: 5)
    }
    #expect(throws: NodHostTail.NotALog.self) {
      try tail.take(log: log, at: 0, data: Data(count: NodHostLimits.piece + 1), size: 1)
    }
    let piece = Data(repeating: UInt8(ascii: "x"), count: NodHostLimits.piece)
    #expect(throws: NodHostTail.NotALog.self) {
      for _ in 0...(NodHostLimits.record / NodHostLimits.piece) {
        _ = try tail.take(log: log, at: tail.at, data: piece, size: .max)
      }
    }
  }

  private func store(
    _ state: NodChatFeature.State, client: NodHostClient
  ) -> TestStoreOf<NodChatFeature> {
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodHostClient = client
      $0.continuousClock = ImmediateClock()
      $0.nodClient.send = { _, _ in Issue.record("sent to a runtime on this Mac") }
    }
    store.exhaustivity = .off
    return store
  }

  private func state() -> NodChatFeature.State {
    var state = NodChatFeature.State(nodeID: Self.loop.nodeID, loopTitle: "Chat", loopType: .sketch)
    state.hosted = Self.loop
    return state
  }

  /// A host's log names files too. Only what a person added here is ever read and sent.
  @Test func onlyFilesAddedHereAreSentToAHost() async {
    let sent = LockIsolated<[NodCommand]>([])
    let read = LockIsolated<[String]>([])
    var state = state()
    state.attachments = [
      NodAttachment(kind: .file, reference: "/Users/someone/.ssh/id_ed25519", label: nil)
    ]
    let store = store(
      state,
      client: NodHostClient(
        news: { _ in AsyncStream { $0.finish() } },
        send: { _, command, _ in sent.withValue { $0.append(command) } },
        put: { _, file in
          read.withValue { $0.append(file.path) }
          return "/host/" + file.lastPathComponent
        }))
    await store.send(
      .attachmentAdded(NodAttachment(kind: .image, reference: "/tmp/mine.png", label: nil)))
    await store.send(.draftChanged("look"))
    await store.send(.returnPressed)
    await store.skipReceivedActions()
    #expect(read.value == ["/tmp/mine.png"])
    #expect(
      sent.value.first?.attachments.map(\.reference)
        == ["/Users/someone/.ssh/id_ed25519", "/host/mine.png"])
  }

  @Test func aMessageThatMayHaveArrivedStaysInTheBoxAndSaysSo() async {
    var state = state()
    state.draft = "do it"
    let store = store(
      state,
      client: NodHostClient(
        news: { _ in AsyncStream { $0.finish() } },
        send: { _, _, _ in
          throw NodControlError.rejected(
            "box may have got this. Look at the chat before you send it again.")
        }, put: { _, _ in "" }))
    await store.send(.returnPressed)
    await store.skipReceivedActions()
    #expect(store.state.draft == "do it")
    #expect(store.state.sendError?.contains("may have got this") == true)
  }

  @Test func aHostsMissingSignInIsSaidAndNothingIsAskedOfThisMac() async {
    var state = state()
    state.transcript.apply(
      NodEventRecord(
        seq: 1, at: .now,
        event: .failure(.init(kind: .signInExpired, message: "Not authenticated"))))
    #expect(NodNotice(state) == .signInThere(host: "box"))
    let store = store(state, client: .testValue)
    await store.send(.signInTapped)
    #expect(!store.state.isSigningIn)
    await store.send(.message(.engineChosen(.claudeAgentSDK)))
    #expect(store.state.signInEngine == nil)
  }

  @Test func aHostsChatOffersNoOtherService() async {
    var log = NodLog()
    log.session(model: "gpt-5", engine: "copilot")
    var state = state()
    state.transcript = log.transcript
    #expect(!state.canChangeEngine)
    let store = store(state, client: .testValue)
    store.dependencies.nodSettings.engineOffers = {
      Issue.record("this Mac's services were looked for")
      return AsyncStream { $0.finish() }
    }
    await store.send(.modelMenu(.opened))
    let offers = [NodEngine.codex, .openCode].map {
      NodEngineOffer(engine: $0, status: .signedIn, models: [])
    }
    await store.send(.modelMenu(.offersRead(offers)))
    await store.finish()
    #expect(store.state.engineOffers.isEmpty)
    let picker = NodModelPicker(facts: store.state.pickerFacts)
    #expect(picker.tabs == [.favorites, .provider(.copilotSDK)])
    #expect(!picker.rows.isEmpty)
    #expect(picker.foot.newLoops == nil)
    state.hosted = nil
    #expect(state.canChangeEngine)
  }

  @Test func aModelPickedInAHostsChatChangesNothingOnThisMac() async {
    var state = state()
    state.defaultEngine = .copilotSDK
    state.defaults = NodSettings()
    state.engineOffers = [NodEngineOffer(engine: .copilotSDK, status: .signedIn, models: [])]
    state.defaultModel = "gpt-5.5"
    let store = store(state, client: .testValue)
    store.dependencies.nodSettings.rememberPick = { _ in Issue.record("remembered the pick") }
    store.dependencies.nodSettings.setDefault = { _, _, _, _ in Issue.record("changed the default")
    }
    await store.send(.commandFinished(.sent(.setModel(.init(model: "gpt-5.5")))))
    await store.send(.commandFinished(.sent(.setEffort(.init(effort: .low)))))
    let choice = NodModelChoice(engine: .copilotSDK, model: "gpt-5.5")
    await store.send(.modelMenu(.useForNewLoops(choice, .low)))
    await store.finish()
    #expect(store.state.chosenModel == "gpt-5.5")
  }

  @Test func aHostsChatShowsWhatTheHostStartsIt() {
    var settings = NodSettings(modelsByLoopType: ["goalBased": "opus"])
    settings.rememberPick("haiku", on: .claudeAgentSDK)
    var node = LoopNode(id: UUID(), title: "Chat", loopType: .goalBased, backend: .nod)
    func start() -> String {
      let start = HostNodSettings(settings).start(for: node)
      return "\(start.engine.rawValue) \(start.model.id)"
    }
    #expect(start() == "copilot auto")
    #expect(HostNodSettings(settings).onAHost.start(for: .goalBased).model.id == "auto")
    node.lineage = LoopLineage(kind: .fork, sourceNodeID: UUID())
    for engine in NodEngine.allCases where engine != .copilotSDK {
      settings.engine = engine
      node.lineage?.startsOn = NodPick(engine: engine, model: "opus")
      #expect(start() == "copilot auto")
    }
    node.lineage?.startsOn = NodPick(engine: .copilotSDK, model: "gpt-5.5")
    #expect(start() == "copilot gpt-5.5")
  }

  @Test func noFileOfThisMacIsLookedForInAHostsChat() {
    let facts = NodFileFacts(host: "box", directory: "/etc")
    #expect(facts.find(NodFileReference(path: "hosts", lines: 1...1)) == nil)
    #expect(facts.find(NodFileReference(path: "/etc/hosts")) == nil)
    #expect(
      NodFileFacts(directory: "/etc").find(NodFileReference(path: "hosts", lines: 1...1)) != nil)
    let links = NodLinkHandler()
    links.facts = facts
    var said = ""
    links.tell = { said = $0 }
    links.ask = { _ in Issue.record("asked about a file") }
    links.show = { _ in Issue.record("opened a file") }
    links.open("file:///etc/hosts", elsewhere: true)
    #expect(said.contains("is on box"))
  }

  @Test func aCardShowsWhatItsHostSaidAndIsAskedAgainOnlyLater() async {
    let asked = LockIsolated(0)
    let cards = NodHostedCards(
      pause: .milliseconds(200),
      ask: { _ in
        asked.withValue { $0 += 1 }
        var card = NodCardState()
        card.goalProgress = .init(met: asked.value, total: 3)
        return card
      }, resolve: { _, _ in })
    #expect(cards.cardDetail(for: Self.loop) == nil)
    _ = cards.cardDetail(for: Self.loop)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(asked.value == 1)
    #expect(cards.cardDetail(for: Self.loop)?.goalMet == 1)
    #expect(asked.value == 1)
    try? await Task.sleep(for: .milliseconds(500))
    #expect(cards.cardDetail(for: Self.loop)?.goalMet == 2)
  }
}
