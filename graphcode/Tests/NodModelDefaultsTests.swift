import AppKit
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Which provider and model a new loop starts on: kept per provider, and the same answer in
/// the views and in the launch command.
@MainActor
@Suite(.serialized)
struct NodModelDefaultsTests {
  private func launch(_ node: LoopNode, _ nod: NodSettings) -> String {
    var settings = GraphcodeSettings()
    settings.nod = nod
    let arguments = ZmxSessionLauncher.nodArguments(
      forNode: node, projectPath: nil, settings: settings)
    func value(_ flag: String) -> String {
      arguments.firstIndex(of: flag).map { arguments[$0 + 1] } ?? "-"
    }
    return "\(value("--engine")) \(value("--model"))"
  }

  private func loop(
    _ type: LoopType, tier: ModelTier? = nil, createdBy: UUID? = nil, isChild: Bool = false
  ) -> LoopNode {
    var node = LoopNode(
      title: "Relay", loopType: type, backend: .nod, modelTier: tier, createdBy: createdBy)
    if isChild {
      node.lineage = LoopLineage(kind: .compositeChild, sourceNodeID: UUID(), briefPath: "/b.json")
    }
    return node
  }

  private func stored(_ settings: NodSettings) throws -> [String: Any] {
    try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
  }

  private func read(_ json: String) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: Data(json.utf8))
  }

  private var both: NodSettings {
    var settings = NodSettings(
      modelsByLoopType: ["goalBased": "opus"], compositeChildModel: "haiku",
      goalEvaluatorModel: "sonnet")
    settings.switchEngine(to: .copilotSDK)
    settings.modelsByLoopType = ["goalBased": "gpt-6-sol", "sketch": "gpt-5.5"]
    settings.compositeChildModel = "gpt-5-mini"
    settings.goalEvaluatorModel = "gpt-5.6-luna"
    return settings
  }

  // MARK: Kept per provider

  @Test
  func switchingTheProviderAndBackLosesNothing() throws {
    var settings = both
    settings.switchEngine(to: .claudeAgentSDK)
    settings = try JSONDecoder().decode(
      NodSettings.self, from: JSONEncoder().encode(settings))
    #expect(settings.modelsByLoopType == ["goalBased": "opus"])
    #expect(settings.compositeChildModel == "haiku" && settings.goalEvaluatorModel == "sonnet")
    settings.switchEngine(to: .copilotSDK)
    #expect(settings == both)
  }

  @Test
  func theFieldsOlderReleasesReadAreThoseOfTheEngineTheyRun() throws {
    let copilot = try stored(both)
    #expect(copilot["engine"] as? String == "copilot")
    #expect(copilot["compositeChildModel"] as? String == "gpt-5-mini")
    #expect(
      copilot["modelsByLoopType"] as? [String: String] == [
        "goalBased": "gpt-6-sol", "sketch": "gpt-5.5", "claude/goalBased": "opus",
        "claude/compositeChild": "haiku", "claude/goalEvaluator": "sonnet",
      ])

    var codex = both
    codex.setDefault("gpt-5.6-sol", on: .codex, for: .goalBased)
    let written = try stored(codex)
    let models = try #require(written["modelsByLoopType"] as? [String: String])
    #expect(written["engine"] as? String == "copilot" && written["engineID"] == nil)
    #expect(models["goalBased"] == "gpt-6-sol" && models["codex/goalBased"] == "gpt-5.6-sol")
    #expect(models["start/goalBased"] == "codex - gpt-5.6-sol")
    let again = try JSONDecoder().decode(NodSettings.self, from: JSONEncoder().encode(codex))
    #expect(again == codex)
  }

  @Test
  func whatAnOlderReleaseChangedWinsAndTheRestStays() throws {
    let settings = try read(
      #"""
      {"engine":"copilot","modelsByLoopType":{"goalBased":"gpt-5.5","copilot/goalBased":"gpt-6-sol",
       "copilot/sketch":"kimi-k3","claude/goalBased":"opus","later/goalBased":"x"}}
      """#)
    #expect(settings.modelsByLoopType == ["goalBased": "gpt-5.5", "sketch": "kimi-k3"])
    #expect(settings.choices(for: .claudeAgentSDK).byLoopType == ["goalBased": "opus"])
    let models = try #require(try stored(settings)["modelsByLoopType"] as? [String: String])
    #expect(models["later/goalBased"] == "x" && models["copilot/goalBased"] == nil)
  }

  @Test
  func whatWasChosenBeforeThisReleaseCarriesOver() throws {
    let settings = try read(
      #"""
      {"engine":"copilot","modelsByLoopType":{"goalBased":"gpt-5.5"},"compositeChildModel":"kimi-k3",
       "goalEvaluatorModel":"gpt-5-mini"}
      """#)
    #expect(launch(loop(.goalBased), settings) == "copilot gpt-5.5")
    #expect(settings.compositeChildModel == "kimi-k3")
    #expect(settings.goalEvaluatorModel == "gpt-5-mini")
  }

  @Test
  func aModelThatIsNotOfferedIsKeptAndStoodInFor() throws {
    var settings = NodSettings(modelsByLoopType: ["goalBased": "claude-2"])
    settings.rememberPick("gpt-6-sol", on: .copilotSDK)
    #expect(launch(loop(.goalBased), settings) == "claude sonnet")
    #expect(settings.start(for: .goalBased).reason == .notOffered("claude-2"))
    #expect(
      settings.start(for: .goalBased).sentence(for: .goalBased)
        == "Starts with Claude, Sonnet. Your default, Claude 2, is not offered at the moment.")
    #expect(
      try stored(settings)["modelsByLoopType"] as? [String: String] == ["goalBased": "claude-2"])
  }

  // MARK: What is shown is what runs

  @Test
  func theLaunchCommandHasWhatWasChosen() {
    #expect(launch(loop(.goalBased), both) == "copilot gpt-6-sol")
    #expect(launch(loop(.goalBased, tier: .fast), both) == "copilot gpt-5.6-luna")
    #expect(launch(loop(.goalBased, isChild: true), both) == "copilot gpt-5-mini")
  }

  @Test
  func whenNobodyChoseItRunsWhatRanBefore() {
    for type in LoopType.allCases {
      #expect(launch(loop(type), NodSettings()) == "claude sonnet")
      #expect(launch(loop(type), NodSettings(engine: .copilotSDK)) == "copilot -")
      #expect(NodSettings(engine: .copilotSDK).start(for: type).model.displayName == "Auto")
    }
    #expect(NodSettings().resolvedGoalEvaluatorModel?.id == "haiku")
    #expect(NodSettings(engine: .copilotSDK).resolvedGoalEvaluatorModel == nil)
  }

  // MARK: Last picked

  @Test
  func theLastPickStartsLoopsNobodyChoseAModelFor() {
    var settings = NodSettings(modelsByLoopType: ["goalBased": "opus"])
    settings.rememberPick("gpt-6-sol", on: .copilotSDK)
    #expect(launch(loop(.sketch), settings) == "copilot gpt-6-sol")
    #expect(launch(loop(.goalBased), settings) == "claude opus")
    #expect(
      settings.modelsByLoopType == ["goalBased": "opus"] && settings.engine == .claudeAgentSDK)
    #expect(launch(loop(.sketch, tier: .fast), settings) == "copilot gpt-5.6-luna")
    #expect(
      settings.start(for: .sketch).sentence(for: .sketch)
        == "Starts with GitHub Copilot, GPT-6 Sol, as last used.")
    settings.switchEngine(to: .claudeAgentSDK)
    #expect(launch(loop(.sketch), settings) == "claude sonnet")
  }

  @Test
  func loopsMadeByLoopsRunOnTheLastPickToo() {
    var settings = NodSettings(modelsByLoopType: ["turnBased": "haiku"])
    settings.rememberPick("claude-opus-5.5", on: .copilotSDK)
    for type in [LoopType.timeBased, .goalBased, .sketch] {
      #expect(launch(loop(type, createdBy: UUID()), settings) == "copilot claude-opus-5.5")
    }
    #expect(launch(loop(.turnBased, createdBy: UUID()), settings) == "claude haiku")
    #expect(
      launch(loop(.timeBased, tier: .fast, createdBy: UUID()), settings) == "copilot gpt-5.6-luna")
  }

  @Test
  func aPickThatCannotRunIsPassedOverAndSaid() {
    let isOn = NodModelCatalog.isOn
    defer { NodModelCatalog.isOn = isOn }
    func why(_ settings: NodSettings, _ type: LoopType) -> String {
      #expect(launch(loop(type), settings) == "claude sonnet")
      return settings.start(for: type).sentence(for: type)
    }
    var settings = NodSettings()
    settings.rememberPick(nil, on: .codex)
    NodModelCatalog.isOn = { !$0.isInstalledProgram }
    #expect(why(settings, .sketch).hasSuffix("Codex, which you used last, is switched off."))
    NodModelCatalog.isOn = { _ in true }
    #expect(launch(loop(.sketch), settings) == "codex -")
    #expect(why(settings, .timeBased).hasSuffix("works only while you are present."))
    settings.notePick(on: .codex, isSignedIn: false)
    #expect(why(settings, .sketch).hasSuffix("Codex, which you used last, is not signed in."))
    settings.notePick(on: .codex, isSignedIn: true)
    #expect(launch(loop(.sketch), settings) == "codex -")
    settings.rememberPick("gone", on: .copilotSDK)
    #expect(why(settings, .sketch).hasSuffix("is not offered at the moment."))
  }

  @Test
  func theDaemonKnowsTheModelsTheAppFound() throws {
    let copilot = NodModelCatalog.discoveredCopilotModels
    let programs = NodModelCatalog.discoveredProgramModels
    let isOn = NodModelCatalog.isOn
    NodModelCatalog.isOn = { _ in true }
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-lists-\(UUID().uuidString)")
    defer {
      NodModelCatalog.discoveredCopilotModels = copilot
      NodModelCatalog.discoveredProgramModels = programs
      NodModelCatalog.isOn = isOn
      try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let models = folder.appendingPathComponent("copilot.json")
    let engines = folder.appendingPathComponent("engines.json")
    try Data(#"{"models":[{"id":"o-next","name":"O Next"}]}"#.utf8).write(to: models)
    try Data(#"{"engines":[{"engine":"codex","models":[{"id":"g","name":"G"}]}]}"#.utf8)
      .write(to: engines)
    var settings = NodSettings(engine: .copilotSDK, modelsByLoopType: ["sketch": "o-next"])
    #expect(launch(loop(.sketch), settings) == "copilot -")
    NodRuntimeLocator.loadModelLists(copilot: models, programs: engines)
    #expect(launch(loop(.sketch), settings) == "copilot o-next")
    settings.setDefault("g", on: .codex, for: .sketch)
    #expect(launch(loop(.sketch), settings) == "codex g")
    NodRuntimeLocator.loadModelLists(copilot: folder, programs: folder)
    #expect(launch(loop(.sketch), settings) == "codex g")
  }

  // MARK: The chat

  private func chat(
    _ engine: NodEngine, _ model: String, defaults: NodSettings?,
    status: NodEngineOffer.Status = .signedIn
  ) -> NodChatFeature.State {
    var log = NodLog()
    log.session(model: model, engine: engine.rawValue)
    log.usage(cost: 0.42, context: 0.2)
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    state.transcript = log.transcript
    state.defaults = defaults
    state.engineOffers = NodEngine.allCases.prefix(2).map {
      NodEngineOffer(
        engine: $0, status: $0 == engine ? status : .signedIn,
        models: NodModelCatalog.models(for: $0))
    }
    return state
  }

  @Test
  func useForNewChatsIsAChoiceOfItsOwn() async {
    let settings = LockIsolated(NodSettings())
    let store = TestStore(initialState: chat(.copilotSDK, "gpt-6-sol", defaults: nil)) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.current = { settings.value }
      $0.nodSettings.rememberPick = { pick in
        settings.withValue { $0.rememberPick(pick.model, level: pick.level, on: pick.engine) }
      }
      $0.nodSettings.setDefault = { engine, model, level, type in
        settings.withValue { $0.setDefault(model, level: level, on: engine, for: type) }
      }
    }
    store.exhaustivity = .off
    await store.send(.commandFinished(.sent(.setModel(.init(model: "gpt-5.5")))))
    await store.finish()
    #expect(settings.value.lastPicked == NodPick(engine: .copilotSDK, model: "gpt-5.5"))
    #expect(settings.value.modelsByLoopType.isEmpty && settings.value.engine == .claudeAgentSDK)

    let choice = NodModelChoice(engine: .copilotSDK, model: "gpt-5.5")
    await store.send(.modelMenu(.useForNewLoops(choice, .high)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(
      settings.value.saved(for: .goalBased)
        == NodPick(engine: .copilotSDK, model: "gpt-5.5", level: .high))
    #expect(settings.value.engine == .claudeAgentSDK && settings.value.saved(for: .sketch) == nil)
    #expect(store.state.defaults == settings.value)
  }

  @Test
  func whereUseForNewChatsIsNotOffered() {
    func offered(_ state: NodChatFeature.State) -> Bool {
      NodModelPicker(facts: state.pickerFacts).foot.newLoops != nil
    }
    let state = chat(.copilotSDK, "gpt-6-sol", defaults: NodSettings())
    #expect(offered(state))
    var side = state
    side.side = NodSideContext(knowsUpTo: nil)
    #expect(!offered(side))
    #expect(!offered(chat(.copilotSDK, "gpt-6-sol", defaults: NodSettings(), status: .notSignedIn)))
    var off = state
    off.engineOffers.removeAll { $0.engine == .copilotSDK }
    #expect(!offered(off))
  }

  @Test
  func aSideChatsModelIsNoPick() async {
    let picks = LockIsolated<[String]>([])
    var side = chat(.claudeAgentSDK, "sonnet", defaults: nil)
    side.side = NodSideContext(knowsUpTo: nil)
    let store = TestStore(initialState: side) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.rememberPick = { pick in picks.withValue { $0.append(pick.model ?? "-") } }
    }
    store.exhaustivity = .off
    await store.send(.commandFinished(.sent(.setModel(.init(model: "opus")))))
    await store.finish()
    #expect(picks.value.isEmpty)
  }

  @Test
  func anotherProviderPickedInAChatIsTheLastPick() async {
    let picks = LockIsolated<[String]>([])
    let store = TestStore(initialState: chat(.claudeAgentSDK, "sonnet", defaults: nil)) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.chooseEngine = { _, _, _, _ in }
      $0.nodSettings.rememberPick = { pick in
        picks.withValue { $0.append("\(pick.engine.rawValue) \(pick.model ?? "-")") }
      }
    }
    store.exhaustivity = .off
    await store.send(.message(.engineChosen(.copilotSDK, model: "gpt-6-sol")))
    await store.finish()
    await store.skipReceivedActions()
    #expect(picks.value == ["copilot gpt-6-sol"])
  }
}

extension NodModelDefaultsTests {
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
      .write(to: folder.appending(path: "defaults-\(name).png"))
  }

  @Test
  func theMenu() async throws {
    var isDefault = NodSettings()
    isDefault.setDefault("sonnet", on: .claudeAgentSDK, for: .goalBased)
    let states = [
      chat(.claudeAgentSDK, "sonnet", defaults: NodSettings()),
      chat(.copilotSDK, "claude-opus-4.8-fast", defaults: NodSettings()),
      chat(.claudeAgentSDK, "sonnet", defaults: isDefault),
    ]
    let menus = HStack(alignment: .top, spacing: 20) {
      ForEach(states, id: \.nodeID) { state in
        NodModelPickerView(model: NodPickerModel(facts: state.pickerFacts), isNarrow: true)
      }
    }
    try await draw("menu", CGSize(width: 1130, height: 500), menus.padding(20))
  }

  @Test
  func theNewLoopForm() async throws {
    NodAvailabilityTests.letTasksDecide
    var signedOut = NodSettings()
    signedOut.rememberPick("gpt-6-sol", on: .copilotSDK)
    let lastUsed = signedOut
    signedOut.notePick(on: .copilotSDK, isSignedIn: false)
    for (name, settings) in [("form-last-used", lastUsed), ("form-signed-out", signedOut)] {
      var state = ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: "/work/repo", name: "repo")))
      state.showingNewNodeForm = true
      state.draftBackend = .nod
      state.draftGoal = "Every paid route is capped"
      try await NodRuntimeLocator.$rampHere.withValue(true) {
        try await draw(
          name, CGSize(width: 540, height: 980),
          NodeDraftForm(
            store: Store(initialState: state) { EmptyReducer() }, readNodSettings: { settings }))
      }
    }
  }

  @Test
  func theSettingsPage() async throws {
    let box = NodSetupRenderTests.Box()
    box.settings.modelsByLoopType = ["goalBased": "claude-opus-4.8-fast", "timeBased": "haiku"]
    box.settings.rememberPick("claude-opus-4.8-fast", on: .copilotSDK)
    let setup = NodSetupRenderTests.setupModel(engine: .claudeAgentSDK)
    let pane = NodSettingsPane(
      settings: Binding(get: { box.settings }, set: { box.settings = $0 }), setup: setup,
      mcpServers: [.graphcode])
    try await draw("settings-wide", CGSize(width: 780, height: 760), pane)
    try await draw("settings-narrow", CGSize(width: 460, height: 760), pane)
  }

  @Test
  func anAntigravityPickStartsEveryKindOfLoop() {
    let isOn = NodModelCatalog.isOn
    defer { NodModelCatalog.isOn = isOn }
    NodModelCatalog.isOn = { _ in true }
    var nod = NodSettings(engine: .copilotSDK)
    nod.rememberPick(nil, on: .antigravity)
    for loopType in LoopType.allCases {
      let start = nod.start(for: loopType)
      #expect(start.engine == .antigravity && start.reason == .lastPicked)
      #expect(nod.start(for: loopType, isCompositeChild: true).engine == .antigravity)
    }
  }

  @Test(arguments: ["antigravity", "later"])
  func anEngineForQuestionsThatCannotAnswerCostsOnlyItself(named: String) throws {
    let stored =
      #"{"engine":"copilot","engineID":"antigravity","loopEngineID":"\#(named)","spendCapUSD":7}"#
    let nod = try JSONDecoder().decode(NodSettings.self, from: Data(stored.utf8))
    #expect(nod.engine == .antigravity && nod.spendCapUSD == 7)
    #expect(nod.forQuestions.engine == .copilotSDK)
    for loopType in LoopType.allCases {
      #expect(nod.start(for: loopType).engine == .antigravity)
    }
    // An older release reads the same key for its loops, so it is written back unchanged.
    let written =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(nod)) as? [String: Any]
    #expect(written?["loopEngineID"] as? String == "copilot")
  }
}

@Suite(.serialized)
struct NodNobodyThereTests {
  private func withEveryEngine(_ body: () throws -> Void) rethrows {
    let isOn = NodModelCatalog.isOn
    defer { NodModelCatalog.isOn = isOn }
    NodModelCatalog.isOn = { _ in true }
    try body()
  }

  private func reread(_ settings: NodSettings) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: JSONEncoder().encode(settings))
  }

  @Test(arguments: [NodEngine.copilotSDK, .claudeAgentSDK])
  func aLoopNobodyWatchesRunsOnTheProviderFromBeforeCodex(before: NodEngine) throws {
    try withEveryEngine {
      var nod = NodSettings(engine: before)
      nod.engine = .codex
      for settings in [nod, try reread(nod)] {
        #expect(settings.start(for: .timeBased).engine == before)
        #expect(settings.start(for: .goalBased, isCompositeChild: true).engine == before)
        for loopType in LoopType.allCases where loopType != .timeBased {
          #expect(settings.start(for: loopType).engine == .codex)
        }
      }
    }
  }

  @Test
  func antigravityAfterCodexRunsLoopsNobodyWatchesToo() throws {
    try withEveryEngine {
      var nod = NodSettings(engine: .copilotSDK)
      nod.engine = .codex
      nod.engine = .antigravity
      nod = try reread(nod)
      for loopType in LoopType.allCases {
        #expect(nod.start(for: loopType).engine == .antigravity)
      }
      #expect(nod.start(for: .goalBased, isCompositeChild: true).engine == .antigravity)
      nod.engine = .codex
      #expect(nod.start(for: .timeBased).engine == .copilotSDK)
      #expect(nod.start(for: .goalBased, isCompositeChild: true).engine == .copilotSDK)
    }
  }

  @Test
  func aModelOfCodexChosenForTimedLoopsDoesNotStopThem() throws {
    try withEveryEngine {
      var nod = NodSettings(engine: .copilotSDK)
      nod.engine = .codex
      let model = try #require(NodModelCatalog.models(for: .codex).first).id
      nod.setSaved(NodPick(engine: .codex, model: model), for: .timeBased)
      #expect(nod.start(for: .timeBased).engine == .copilotSDK)
    }
  }

  @Test
  func theRowOfTimedLoopsSaysWhatRunsAndCanClearIt() throws {
    try withEveryEngine {
      let models = NodModelCatalog.models(for: .copilotSDK).map(\.id)
      let model = try #require(
        models.first { $0 != NodSettings(engine: .copilotSDK).start(for: .timeBased).model.id })
      var nod = NodSettings(engine: .copilotSDK)
      nod.setSaved(NodPick(engine: .copilotSDK, model: model), for: .timeBased)
      nod.engine = .codex
      let codex = try #require(NodModelCatalog.models(for: .codex).first).id
      for isChosen in [false, true] {
        if isChosen { nod.setDefault(codex, level: .high, on: .codex, for: .timeBased) }
        #expect(nod.start(for: .timeBased).model.id == model)
        #expect(nod.offering(.timeBased).saved(for: .timeBased)?.model == model)
      }
      nod.setSaved(nil, for: .timeBased)
      #expect(nod.offering(.timeBased).saved(for: .timeBased) == nil)
      #expect(nod.start(for: .timeBased).model.id != model)
      nod.setSaved(NodPick(engine: .copilotSDK, model: model), for: .timeBased)
      #expect(nod.offering(.timeBased).saved(for: .timeBased)?.model == model)
      #expect(nod.start(for: .timeBased).model.id == model)
    }
  }

  @Test
  func settingsSayWhatRunsWithNobodyThere() {
    withEveryEngine {
      var nod = NodSettings(engine: .copilotSDK)
      let words =
        "Timed loops and composite children run without you, so they use "
        + NodEngine.copilotSDK.displayName
      #expect(!nod.whatNewLoopsUse.contains("without you"))
      nod.engine = .codex
      #expect(nod.whatNewLoopsUse.contains(words))
      nod.engine = .antigravity
      #expect(nod.whatNewLoopsUse.contains("so it uses \(NodEngine.codex.displayName)."))
      #expect(nod.whatNewLoopsUse.contains(words))
    }
  }

  @Test
  func timedLoopsAreOfferedOnlyModelsThatCanRunThem() {
    withEveryEngine {
      var nod = NodSettings(engine: .copilotSDK)
      nod.engine = .codex
      let offered = { (type: LoopType) in
        Set(NodSavedStartOption.all(for: type, in: nod.offering(type)).compactMap(\.start?.engine))
      }
      #expect(offered(.timeBased) == [.copilotSDK])
      #expect(offered(.goalBased) == [.codex])
    }
  }
}
