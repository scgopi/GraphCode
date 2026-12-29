import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// How hard a model thinks: picked, saved with a default, carried along, and told to older apps.
@MainActor
@Suite(.serialized)
struct NodLevelTests {
  private func again(_ settings: NodSettings) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: JSONEncoder().encode(settings))
  }

  private func options(_ json: String) throws -> NodEvent.Options {
    try NodProtocol.makeDecoder().decode(NodEvent.Options.self, from: Data(json.utf8))
  }

  @Test
  func aPickedLevelGivesWayToTheNearestLowerOne() {
    #expect(NodEffort.max.nearest(in: [.low, .medium, .high]) == .high)
    #expect(NodEffort.medium.nearest(in: [.low, .high]) == .low)
    #expect(NodEffort.low.nearest(in: [.medium]) == nil)
    var model = NodModelCatalog.copilotModel(id: "m")
    #expect(model.level(for: .max) == nil && model.level(for: nil) == nil)
    model.levels = [.low, .medium, .high]
    model.defaultLevel = .medium
    #expect(model.level(for: .max) == .high && model.level(for: nil) == .medium)
  }

  @Test
  func whatTheRuntimeSaysOfItsLevelsIsReadFromOldAndNew() throws {
    let new = try options(
      #"""
      {"mode":"work","effort":"high","efforts":["low","high"],"level":"max",
       "levels":["low","high","max","beyond"],"pickedLevel":"max","commands":["setEffort"]}
      """#)
    #expect(new.level == .max && new.levels == [.low, .high, .max] && new.pickedLevel == .max)
    let byDefault = try options(
      #"{"mode":"work","effort":"medium","efforts":[],"level":"medium","levels":[],"commands":[]}"#)
    #expect(byDefault.level == .medium && byDefault.pickedLevel == nil)
    let old = try options(#"{"mode":"plan","effort":"low","efforts":["low"],"commands":[]}"#)
    #expect(old.level == .low && old.levels == [.low] && old.pickedLevel == .low)
  }

  @Test
  func aLevelOnlyANewerBuildKnowsCostsNothingElse() throws {
    let said = try options(#"{"mode":"plan","level":"beyond","efforts":[],"commands":["setMode"]}"#)
    #expect(said.level == nil && said.mode == .plan && said.commands == ["setMode"])
    let pick = try JSONDecoder().decode(
      NodPick.self, from: Data(#"{"engine":"codex","model":"m","level":"beyond"}"#.utf8))
    #expect(pick == NodPick(engine: .codex, model: "m"))
  }

  @Test
  func aDefaultIsSavedWithItsLevelForItsOwnKindOfLoop() throws {
    let isOn = NodModelCatalog.isOn
    defer { NodModelCatalog.isOn = isOn }
    NodModelCatalog.isOn = { _ in true }
    var settings = NodSettings(modelsByLoopType: ["goalBased": "opus"])
    settings.setDefault("gpt-6-sol", level: .max, on: .copilotSDK, for: .sketch)
    settings = try again(settings)
    let sketch = settings.start(for: .sketch)
    #expect(sketch.engine == .copilotSDK && sketch.model.id == "gpt-6-sol" && sketch.level == .max)
    let goal = settings.start(for: .goalBased)
    #expect(goal.engine == .claudeAgentSDK && goal.model.id == "opus" && goal.level == nil)
    #expect(settings.start(for: .turnBased).engine == .claudeAgentSDK)

    settings.setDefault("opus", level: .low, on: .claudeAgentSDK, for: .goalBased)
    #expect(settings.start(for: .goalBased).level == .low)
    settings.modelsByLoopType["goalBased"] = "sonnet"
    #expect(settings.saved(for: .goalBased)?.level == .low)
    settings.modelsByLoopType["goalBased"] = nil
    #expect(settings.saved(for: .goalBased) == nil)
  }

  @Test
  func aProviderChosenInSettingsIsNewerThanWhatWasSavedOnOthers() {
    var settings = NodSettings()
    settings.setDefault("gpt-6-sol", level: .max, on: .copilotSDK, for: .sketch)
    settings.switchEngine(to: .copilotSDK)
    #expect(settings.saved(for: .sketch)?.level == .max)
    settings.switchEngine(to: .claudeAgentSDK)
    #expect(settings.start(for: .sketch).engine == .claudeAgentSDK)
  }

  @Test
  func aSavedProviderThatIsOffIsStoodInForAndNamed() {
    let isOn = NodModelCatalog.isOn
    defer { NodModelCatalog.isOn = isOn }
    var settings = NodSettings()
    settings.setDefault("gpt-6-sol", on: .codex, for: .sketch)
    NodModelCatalog.isOn = { !$0.isInstalledProgram }
    let start = settings.start(for: .sketch)
    #expect(start.engine == .claudeAgentSDK && start.reason == .choiceUnusable(.codex, .off))
    #expect(start.sentence(for: .sketch).hasSuffix("Codex, your default, is switched off."))
    #expect(settings.saved(for: .sketch)?.engine == .codex)
  }

  @Test
  func theLevelReachesTheLaunchOnlyWhenAPersonPickedIt() {
    func level(_ settings: NodSettings, tier: ModelTier? = nil) -> String? {
      var all = GraphcodeSettings()
      all.nod = settings
      let node = LoopNode(title: "Relay", loopType: .sketch, backend: .nod, modelTier: tier)
      let arguments = ZmxSessionLauncher.nodArguments(
        forNode: node, projectPath: nil, settings: all)
      return arguments.firstIndex(of: "--level").map { arguments[$0 + 1] }
    }
    var settings = NodSettings()
    #expect(level(settings) == nil)
    settings.rememberPick("opus", level: .xhigh, on: .claudeAgentSDK)
    #expect(level(settings) == "xhigh")
    #expect(level(settings, tier: .fast) == nil)
    settings.setDefault("opus", on: .claudeAgentSDK, for: .sketch)
    #expect(level(settings) == nil)
  }

  @Test
  func aHostGetsTheLevelSavedWithItsModel() throws {
    var mac = GraphcodeSettings()
    mac.nod.setDefault("gpt-6-sol", level: .max, on: .copilotSDK, for: .goalBased)
    mac.nod.setDefault("opus", level: .low, on: .claudeAgentSDK, for: .sketch)
    var own = GraphcodeSettings()
    own.nod.setDefault("opus", level: .low, on: .claudeAgentSDK, for: .turnBased)
    let sent = try JSONEncoder().encode(HostSettings(mac, namesSessions: true, hasNod: true))
    let nod = try JSONDecoder().decode(HostSettings.self, from: sent).applied(to: own).settings.nod
    let goal = nod.start(for: .goalBased)
    #expect(goal.engine == .copilotSDK && goal.model.id == "gpt-6-sol" && goal.level == .max)
    #expect(nod.start(for: .sketch).level == nil)
    #expect(nod.start(for: .turnBased).engine == .copilotSDK)
  }

  @Test
  func aDefaultWithoutALevelIsTheModelsOwn() {
    var settings = NodSettings()
    settings.setDefault("opus", on: .claudeAgentSDK, for: .sketch)
    func isDefault(_ level: NodEffort?, picked: NodEffort? = nil) -> Bool {
      settings.isDefault(
        "opus", level: level, picked: picked, on: .claudeAgentSDK, for: .sketch)
    }
    #expect(isDefault(.medium) && !isDefault(.high, picked: .high))
    settings.setDefault("opus", level: .high, on: .claudeAgentSDK, for: .sketch)
    #expect(isDefault(.high, picked: .high) && !isDefault(.medium))
  }

  @Test
  func aLevelPickedInAChatIsPartOfTheLastPick() async {
    let picks = LockIsolated<[NodPick]>([])
    var log = NodLog()
    log.session(model: "opus")
    log.add(
      "options",
      [
        "model": "opus", "mode": "work", "efforts": [], "level": "max", "levels": ["low", "max"],
        "pickedLevel": "max", "commands": ["setEffort"],
      ])
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    state.transcript = log.transcript
    #expect(state.efforts == [.low, .max])
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.rememberPick = { pick in picks.withValue { $0.append(pick) } }
    }
    store.exhaustivity = .off
    await store.send(.commandFinished(.sent(.setEffort(.init(effort: .low)))))
    await store.send(.commandFinished(.sent(.setModel(.init(model: "sonnet")))))
    await store.finish()
    #expect(
      picks.value == [
        NodPick(engine: .claudeAgentSDK, model: "opus", level: .low),
        NodPick(engine: .claudeAgentSDK, model: "sonnet", level: .max),
      ])
  }

  @Test
  func whatIsListedCarriesLevelsAndThePlan() throws {
    let listing = Data(
      #"""
      {"engine":"copilot","models":[{"id":"gpt-6-sol","name":"GPT-6 Sol","levels":["low","medium","new"],
       "defaultLevel":"medium"},{"id":"auto","name":"Auto","levels":[]},{"id":"old","name":"Old"}],
       "planLeft":[{"window":"month","left":0.71,"resetsAt":"2027-01-01T00:00:00Z"}]}
      """#.utf8)
    let models = NodModelDiscovery.models(from: listing)
    #expect(models.map(\.levels) == [[.low, .medium], [], nil])
    #expect(models.map(\.defaultLevel) == [.medium, nil, nil])
    #expect(
      NodModelDiscovery.plan(from: listing) == [
        NodPlanLeft(
          window: "month", left: 0.71, resetsAt: Date(timeIntervalSince1970: 1_798_761_600))
      ])
    #expect(NodModelDiscovery.plan(from: Data(#"{"models":[]}"#.utf8)).isEmpty)

    let before = NodModelCatalog.discoveredCopilotModels
    defer { NodModelCatalog.discoveredCopilotModels = before }
    NodModelCatalog.discoveredCopilotModels = models
    let sol = NodModelCatalog.model(id: "gpt-6-sol", engine: .copilotSDK)
    #expect(sol?.levels == [.low, .medium] && sol?.defaultLevel == .medium)
  }

  @Test
  func aProgramNobodyHeardFromIsLoadingAndThenFailed() {
    func status(isAsked: Bool) -> NodEngineOffer.Status? {
      NodEngineOffers.offers([.codex], programs: [:], isAsked: isAsked, isSignedIn: { _ in true })
        .first?.status
    }
    #expect(status(isAsked: false) == .loading && status(isAsked: true) == .failed)
  }

  @Test
  func aProgramThatNeverAnswersIsGivenUp() async {
    let begun = ContinuousClock.now
    let data = await NodModelDiscovery.output(
      of: URL(fileURLWithPath: "/bin/sleep"), ["20"], limit: .milliseconds(200))
    #expect(data == nil && ContinuousClock.now - begun < .seconds(10))
  }
}
