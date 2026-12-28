import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
@Suite
struct NodEngineOffersTests {
  private static let listing = #"""
    {"engines":[
      {"engine":"codex","isInstalled":true,"isSignedIn":true,"version":"0.180.0","fit":"tested",
       "models":[{"id":"gpt-5.6-sol","name":"GPT-5.6 Sol"},{"id":"gpt-5.6-luna","name":"GPT-5.6 Luna"},
                 {"id":"gpt-5.6-luna","name":"again"}]},
      {"engine":"antigravity","isInstalled":true,"isSignedIn":true,"version":"1.6.4","fit":"tested",
       "models":[{"id":"gemini-3.8-flash-low","name":"Gemini 3.8 Flash (Low)"},
                 {"id":"gemini-3.8-pro-high","name":"Gemini 3.8 Pro (High)"}]},
      {"engine":"later","isInstalled":true,"isSignedIn":true,"models":[]}]}
    """#

  private func program(
    installed: Bool = true, signedIn: Bool = true, fit: String? = "tested", problem: String? = nil
  ) -> NodProgramState {
    NodProgramState(
      engine: "codex", isInstalled: installed, isSignedIn: signedIn, version: "1", fit: fit,
      problem: problem, models: [])
  }

  @Test
  func whatTheRuntimePrintsBecomesOneGroupPerEngine() throws {
    let programs = NodEngineOffers.states(from: Data(Self.listing.utf8))
    #expect(Set(programs.keys) == [.codex, .antigravity])

    let offers = NodEngineOffers.offers(
      NodEngine.allCases, programs: programs, isSignedIn: { $0 == .copilotSDK })
    #expect(offers.map(\.engine) == NodEngine.allCases)
    #expect(offers.map(\.statusWords) == ["No API key", "Signed in", "Signed in", "", "Signed in"])
    #expect(offers[2].models.map(\.id) == ["default", "gpt-5.6-sol", "gpt-5.6-luna"])
    #expect(NodEngineOffers.states(from: Data("zsh: hello".utf8)).isEmpty)
  }

  @Test
  func eachThingInTheWayHasAStatusOfItsOwn() {
    #expect(NodEngineOffers.status(of: program()) == .signedIn)
    #expect(NodEngineOffers.status(of: program(installed: false, fit: nil)) == .notInstalled)
    #expect(
      NodEngineOffers.status(of: program(signedIn: false, problem: "sign in")) == .notSignedIn)
    #expect(
      NodEngineOffers.status(of: program(signedIn: false, fit: "tooOld", problem: "Update it"))
        == .unusable("Update it"))
    #expect(
      NodEngineOffers.status(of: program(signedIn: false, fit: "newer", problem: "Too new"))
        == .unusable("Too new"))
    #expect(
      NodEngineOffers.status(of: program(signedIn: false, fit: "unknown", problem: "Which one?"))
        == .unusable("Which one?"))
  }

  @Test
  func aModelOfAnotherEngineIsRememberedWithIt() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-choice-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let choose = NodSettingsClient.liveValue.chooseEngine
    func read(_ name: String) -> String? {
      try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }
    try await choose(.codex, "gpt-5.6-luna", directory)
    #expect(read("engine") == "codex" && read("engine-model") == "gpt-5.6-luna")
    try await choose(.copilotSDK, nil, directory)
    #expect(read("engine") == "copilot" && read("engine-model") == nil)
  }

  @Test
  func choosingAModelOfAnotherEngineChangesBothForThisChat() async {
    let chosen = LockIsolated<[String]>([])
    let isSignedIn = LockIsolated(false)
    let store = TestStore(initialState: state(NodLog.working)) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.isSignedIn = { _ in isSignedIn.value }
      $0.nodSettings.chooseEngine = { engine, model, _ in
        chosen.withValue { $0.append("\(engine.rawValue) \(model ?? "-")") }
      }
    }
    store.exhaustivity = .off
    await store.send(.message(.engineChosen(.codex, model: "gpt-5.6-luna")))
    await store.skipReceivedActions()
    #expect(store.state.isSigningIn && store.state.signInEngine == .codex)
    #expect(chosen.value.isEmpty)
    await store.send(.signedIn)
    await store.finish()
    #expect(chosen.value == ["codex gpt-5.6-luna"])
    #expect(store.state.signInModel == nil)

    isSignedIn.setValue(true)
    await store.send(.message(.engineChosen(.openCode)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(chosen.value.last == "opencode -")
  }

  @Test
  func anEngineWithoutDollarsShowsItsTokens() {
    var log = NodLog()
    log.session(model: "gpt-5.6-luna", engine: "codex")
    log.usage(context: 0.1)
    #expect(NodChatPresentation.costLabel(for: log.transcript) == "1,200 tokens")
    log.session(model: "gpt-5.6-luna", engine: "codex")
    log.usage(context: 0.1)
    #expect(NodChatPresentation.costLabel(for: log.transcript) == "2,400 tokens")
  }

  @Test
  func whatIsLeftOfThePlanIsToldForEachLimit() throws {
    var log = NodLog()
    log.session(model: "gemini-3.8-flash-low", engine: "antigravity")
    log.planLeft([
      ["window": "fiveHours", "left": 0.954, "resetsAt": "2026-12-28T17:20:00Z"],
      ["window": "week", "left": 0.97, "resetsAt": "2027-01-02T09:00:00Z"],
      ["window": "month", "left": 0.5],
    ])
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-28T15:00:00Z"))
    func words(_ now: Date) -> [String] {
      NodChatPresentation.planLeft(
        for: log.transcript, now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
    }
    #expect(
      words(now) == [
        "95% of your five-hour limit left, resets 17:20",
        "97% of your weekly limit left, resets Sat 09:00",
      ])
    #expect(words(now.addingTimeInterval(10_000)).first == "95% of your five-hour limit left")

    log.session(model: "gpt-6-sol", engine: "copilot")
    #expect(words(now).isEmpty)
  }

  @Test(arguments: LoopType.allCases)
  func anEngineThatNeedsThePersonIsOfferedOnlyInAMainChat(loopType: LoopType) async {
    let asked = LockIsolated(false)
    var state = state(NodLog.working)
    state.loopType = loopType
    state.engineOffers = offers(codex: .signedIn)
    #expect(
      state.otherEngines.map(\.engine).contains(.antigravity) == (loopType == .sketch))
    #expect(state.otherEngines.map(\.engine).contains(.codex))
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.isSignedIn = { _ in
        asked.setValue(true)
        return false
      }
    }
    store.exhaustivity = .off
    await store.send(.message(.engineChosen(.antigravity)))
    await store.finish()
    #expect(asked.value == (loopType == .sketch))
  }

  @Test
  func anEngineThatCannotRunSaysWhy() {
    var log = NodLog()
    log.session(model: "default", engine: "codex")
    log.failure("engineUnavailable", "Codex is not installed on this Mac.")
    let notice = NodNotice(state(log))
    #expect(notice == .unavailable("Codex is not installed on this Mac.", engine: .codex))
    #expect(notice?.title == "Codex cannot run this chat")

    log.failure("signInExpired", "x")
    let signIn = NodNotice(state(log))
    #expect(signIn == .signInRejected(.codex))
    #expect(signIn?.message.contains("Sign in with ChatGPT") == true)

    let words = "Your ChatGPT plan is used up for now. It is available again at 6:00 PM."
    log.failure("engineError", words)
    #expect(NodNotice(state(log)) == .planUsedUp(words))
    log.failure("engineError", "The connection was lost.")
    #expect(NodNotice(state(log)) == .lostConnection("The connection was lost.", engine: .codex))

    log.session(model: "default", engine: "antigravity")
    log.failure("signInExpired", "x")
    #expect(NodNotice(state(log))?.message.contains("agy acp --login") == true)
  }

  @Test
  func aModelThatIsLeftOutKeepsItsReason() throws {
    let programs = NodEngineOffers.states(
      from: Data(
        #"""
        {"engines":[{"engine":"codex","isInstalled":true,"isSignedIn":true,"fit":"tested",
          "models":[{"id":"gpt-6-sol","name":"GPT-6 Sol"}],
          "leftOut":[{"id":"gpt-5.5","name":"GPT-5.5","leftOut":"No."}]}]}
        """#.utf8))
    let offer = try #require(
      NodEngineOffers.offers([.codex], programs: programs, isSignedIn: { _ in false }).first)
    #expect(offer.models.map(\.id) == ["default", "gpt-6-sol"])
    #expect(offer.leftOut == [.init(id: "gpt-5.5", name: "GPT-5.5", leftOut: "No.")])
  }

  // MARK: Drawn

  private func state(_ log: NodLog) -> NodChatFeature.State {
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    state.transcript = log.transcript
    return state
  }

  private func offers(codex: NodEngineOffer.Status) -> [NodEngineOffer] {
    let programs = NodEngineOffers.states(from: Data(Self.listing.utf8))
    var all = NodEngineOffers.offers(
      NodEngine.allCases, programs: programs, isSignedIn: { $0 == .copilotSDK })
    all[2].status = codex
    all[3].status = .notInstalled
    return all
  }

  private func finished() -> NodLog {
    var log = NodLog()
    log.session()
    log.user("Go", id: "u1")
    log.turn(1)
    log.say("Done.", turn: 1, id: "m1")
    log.usage(cost: 0.42, context: 0.2)
    log.endTurn(1)
    return log
  }

  private func menu(_ offers: [NodEngineOffer], opened: NodEngine?) -> some View {
    var state = state(finished())
    state.engineOffers = offers
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.engineOffers = { AsyncStream { $0.finish() } }
    }
    return NodModelMenu(store: store, opened: opened, onDone: {})
  }

  private func draw(_ name: String, _ size: CGSize, _ view: some View) async throws {
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height, alignment: .top)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3, "\(name) rendered blank")
    let folder = NodSetupRenderTests.directory
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "engines-\(name).png"))
  }

  @Test
  func whosePlanIsInUse() async throws {
    var log = finished()
    log.session(model: "gpt-6-sol", engine: "codex")
    log.usage(context: 0.1)
    var state = state(log)
    state.engineOffers = offers(codex: .signedIn)
    state.engineOffers[2].leftOut = [
      .init(id: "gpt-5.5", name: "GPT-5.5", leftOut: "OpenAI does not allow it for ChatGPT plans.")
    ]
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.engineOffers = { AsyncStream { $0.finish() } }
    }
    let account = ChatGPTAccount(email: "ada@example.com", canUsePlan: true)
    let view = VStack(alignment: .leading, spacing: 20) {
      NodChoices(store: store, isCompact: false)
      HStack(alignment: .top, spacing: 20) {
        NodModelMenu(store: store, onDone: {})
        NodPlanMenu(store: store, readAccount: { account }, onDone: {})
      }
    }
    try await draw("plan", CGSize(width: 700, height: 560), view.padding(20))
  }

  @Test
  func theGroupedMenu() async throws {
    let menus = HStack(alignment: .top, spacing: 20) {
      menu(offers(codex: .signedIn), opened: nil)
      menu(offers(codex: .signedIn), opened: .codex)
      menu(offers(codex: .notSignedIn), opened: .codex)
      menu(
        offers(codex: .unusable("Codex 0.90.0 is too old. Update it to 0.180.0 or later.")),
        opened: .codex)
    }
    try await draw("menu", CGSize(width: 1400, height: 460), menus.padding(20))
  }

  @Test
  func signingInToAProgram() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      for (name, status) in [
        ("missing", NodEngineOffer.Status.notInstalled), ("signed-out", .notSignedIn),
        ("ready", .signedIn),
      ] {
        let chatGPT = NodChatGPTTests.StandIn()
        if status == .signedIn { chatGPT.account = try chatGPT.answer.get() }
        let model = NodChatGPTTests.setup(status, box: .init(), chatGPT: chatGPT)
        await model.checkPrograms()
        #expect(model.isSignedIn(.codex) == (status == .signedIn))
        try await draw(
          "sign-in-\(name)", CGSize(width: 800, height: 560),
          NodSignInView(model: model, engine: .codex, onSignedIn: {}, onLater: {}))
      }
      for (name, phase) in [
        ("waiting", NodSetupModel.ChatGPTPhase.waiting(URL(string: "https://auth.openai.com")!)),
        ("failed", .failed(NodSetupModel.describe(chatGPT: ChatGPTError.anotherAccount))),
      ] {
        let model = NodChatGPTTests.setup(.notSignedIn, box: .init())
        await model.checkPrograms()
        model.chatGPTPhase = phase
        try await draw(
          "sign-in-\(name)", CGSize(width: 800, height: 560),
          NodSignInView(model: model, engine: .codex, onSignedIn: {}, onLater: {}))
      }
      try await draw("plan-note", CGSize(width: 420, height: 220), NodPlanNote {})
    }
  }

  @Test
  func settingsAndSetup() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let box = NodSetupRenderTests.Box()
      box.settings.engine = .codex
      let model = NodChatGPTTests.setup(.notSignedIn, box: box)
      await model.checkPrograms()
      let pane = NodSettingsPane(
        settings: Binding(get: { box.settings }, set: { box.settings = $0 }), setup: model,
        mcpServers: [.graphcode])
      try await draw("settings", CGSize(width: 640, height: 1560), pane)
      try await draw("setup", CGSize(width: 520, height: 640), NodSetupView(model: model))
    }
  }

  @Test
  func theCards() async throws {
    var signedOut = finished()
    signedOut.session(model: "gpt-5.6-luna", engine: "codex")
    signedOut.failure("signInExpired", "x")
    var missing = finished()
    missing.session(model: "gpt-5.6-luna", engine: "codex")
    missing.failure("engineUnavailable", "Codex is not installed on this Mac.")
    var limit = finished()
    limit.session(model: "gpt-5.6-luna", engine: "codex")
    limit.failure(
      "spendCap", "This run reached your limit of 20,000 tokens. Nod stopped in turn 1.")
    var usedUp = finished()
    usedUp.session(model: "gpt-5.6-luna", engine: "codex")
    usedUp.failure(
      "engineError",
      "Your ChatGPT plan is used up for now. It is available again at 6:00 PM. "
        + "You can also choose another model for this chat.")
    let cards = try VStack(spacing: 20) {
      ForEach(Array([signedOut, missing, limit, usedUp].enumerated()), id: \.offset) { _, log in
        let state = state(log)
        if let notice = NodNotice(state) {
          NodNoticeCard(notice: notice, store: Store(initialState: state) { NodChatFeature() })
        }
      }
    }
    try await draw("cards", CGSize(width: 760, height: 640), cards.padding(20))
  }
}

extension NodEngineOffersTests {
  @Test
  func onlyMainChatsArePromisedAnEngineThatNeedsThePerson() {
    func detail(_ engine: NodEngine) -> String {
      let start = NodStart(
        engine: engine, model: NodModelCatalog.ownChoice(of: engine), reason: .chosen)
      return NodModelMenu.newChatsDetail(start, "main", now: .claudeAgentSDK)
    }
    #expect(detail(.codex).hasSuffix("Other new loops will use Codex too."))
    #expect(detail(.antigravity) == "New main loops will start with Antigravity's own choice.")
  }

  @Test
  func theMenuOfAnAntigravityChat() async throws {
    var log = finished()
    log.session(model: "gemini-3.8-flash-low", engine: "antigravity")
    log.planLeft([
      ["window": "fiveHours", "left": 0.95, "resetsAt": Self.later(hours: 2)],
      ["window": "week", "left": 0.97, "resetsAt": Self.later(hours: 100)],
    ])
    let known = NodModelCatalog.discoveredProgramModels
    defer { NodModelCatalog.discoveredProgramModels = known }
    let all = offers(codex: .signedIn)
    NodModelCatalog.discoveredProgramModels[.antigravity] = Array(all[4].models.dropFirst())
    var chat = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    chat.transcript = log.transcript
    chat.engineOffers = all
    var refused = finished()
    refused.session(model: "gemini-3.8-flash-low", engine: "antigravity")
    refused.failure(
      "engineUnavailable",
      "This project starts tool servers of its own (.agents/mcp_config.json). Antigravity would "
        + "run them before you were asked, so Nod did not start it. Remove that file, or choose "
        + "another model for this chat.")
    var signedOut = finished()
    signedOut.session(model: "gemini-3.8-flash-low", engine: "antigravity")
    signedOut.failure("signInExpired", "x")
    var other = chat
    other.transcript = finished().transcript
    let views = HStack(alignment: .top, spacing: 20) {
      ForEach(Array([(chat, nil), (other, NodEngine.antigravity)].enumerated()), id: \.offset) {
        _, entry in
        NodModelMenu(
          store: Store(initialState: entry.0) {
            NodChatFeature()
          } withDependencies: {
            $0.nodSettings.engineOffers = { AsyncStream { $0.finish() } }
          }, opened: entry.1, onDone: {})
      }
      VStack(spacing: 20) {
        ForEach(Array([refused, signedOut].enumerated()), id: \.offset) { _, log in
          let state = state(log)
          if let notice = NodNotice(state) {
            NodNoticeCard(notice: notice, store: Store(initialState: state) { NodChatFeature() })
          }
        }
      }
      .frame(width: 620)
    }
    try await draw("antigravity", CGSize(width: 1360, height: 480), views.padding(20))
  }

  private static func later(hours: Double) -> String {
    ISO8601DateFormatter().string(from: Date().addingTimeInterval(hours * 3600))
  }

  @Test
  func theSettingsOfAnEngineOnlyForChats() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let box = NodSetupRenderTests.Box()
      box.settings.engine = .copilotSDK
      box.settings.engine = .antigravity
      let model = NodChatGPTTests.setup(.signedIn, box: box)
      await model.checkPrograms()
      let pane = NodSettingsPane(
        settings: Binding(get: { box.settings }, set: { box.settings = $0 }), setup: model,
        mcpServers: [.graphcode])
      try await draw("antigravity-settings", CGSize(width: 640, height: 900), pane)
      try await draw(
        "antigravity-sign-in", CGSize(width: 800, height: 640),
        NodSignInView(model: model, engine: .antigravity, onSignedIn: {}, onLater: {}))
    }
  }
}
