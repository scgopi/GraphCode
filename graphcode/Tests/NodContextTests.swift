import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// How much of a chat the model holds: shown, picked, asked about, saved and carried along.
@MainActor
@Suite(.serialized)
struct NodContextTests {
  nonisolated static let sizes = [200_000, 1_000_000]

  static func model(
    _ id: String, _ name: String, _ sizes: [Int]? = sizes,
    levels: [NodEffort] = [.low, .medium, .high]
  ) -> NodModel {
    var model = NodModel(
      id: id, displayName: name, family: .other, tier: .standard, levels: levels,
      defaultLevel: levels.isEmpty ? nil : .medium)
    model.contextSizes = sizes
    return model
  }

  static let offers = [
    NodEngineOffer(
      engine: .claudeAgentSDK, status: .signedIn,
      models: [model("opus", "Opus"), model("sonnet", "Sonnet"), model("old", "Old", [128_000])]),
    NodEngineOffer(
      engine: .copilotSDK, status: .signedIn,
      models: [
        model("auto", "Auto", nil, levels: []), model("claude-opus-5.5", "Claude Opus 5.5"),
        model("mini", "GPT-5 Mini", [128_000]),
      ]),
    NodEngineOffer(
      engine: .codex, status: .signedIn, models: [model("sol", "GPT-6 Sol", nil)]),
  ]

  private func facts(
    _ engine: NodEngine = .copilotSDK, _ id: String = "claude-opus-5.5",
    _ name: String = "Claude Opus 5.5", picked: NodContext? = nil, needs: Int? = nil
  ) -> NodPickerFacts {
    var facts = NodPickerFacts(
      offers: Self.offers, engine: engine, model: id, modelName: name, picked: nil)
    facts.pickedContext = picked
    facts.contextNeeds = needs
    return facts
  }

  private func choice(_ engine: NodEngine, _ id: String) -> NodModelChoice {
    NodModelChoice(engine: engine, model: id)
  }

  private final class Asked {
    var words: [String] = []
    var said: [String] = []

    @MainActor
    func menu(_ facts: NodPickerFacts) -> NodPickerModel {
      NodPickerModel(
        facts: facts,
        actions: NodPickerActions(
          pick: { self.words.append("pick \($0.model)") },
          pickLevel: { self.words.append("level \($0.model) \($1.rawValue)") },
          pickContext: { self.words.append("context \($0.model) \($1.rawValue)") },
          useForNewLoops: { self.words.append("new \($0.model) \($2?.rawValue ?? "-")") },
          close: { self.words.append("close") }, say: { self.said.append($0) }))
    }
  }

  // MARK: What the line says

  @Test
  func eachProviderStartsWithItsUsualSize() {
    #expect(
      NodModelPicker(facts: facts()).contexts
        == .strip(.copilotSDK, Self.sizes, selected: .short, isEnabled: true))
    #expect(
      NodModelPicker(facts: facts(.claudeAgentSDK, "opus", "Opus")).contexts
        == .strip(.claudeAgentSDK, Self.sizes, selected: .long, isEnabled: true))
  }

  @Test
  func theLineStaysForAModelWithOneSizeAndIsGoneWithoutAChoice() {
    var picker = NodModelPicker(facts: facts())
    picker.mark(choice(.copilotSDK, "mini"))
    #expect(picker.contexts == .one(128_000))
    picker.mark(choice(.copilotSDK, "auto"))
    #expect(picker.contexts == .one(nil))
    picker.open(.provider(.codex))
    #expect(picker.contexts == .none)

    var plain = facts()
    plain.offers[1].models[1].contextSizes = [200_000]
    #expect(NodModelPicker(facts: plain).contexts == .none, "no model of the tab has two sizes")
  }

  @Test
  func aProviderThatIsLockedShowsItsSizesDimmed() {
    var facts = facts(.claudeAgentSDK, "opus", "Opus", picked: .short)
    facts.isWorking = true
    var picker = NodModelPicker(facts: facts)
    picker.open(.provider(.copilotSDK))
    #expect(
      picker.contexts == .strip(.copilotSDK, Self.sizes, selected: nil, isEnabled: false))
    let asked = Asked()
    let menu = asked.menu(facts)
    menu.open(.provider(.copilotSDK))
    menu.pickContext(.long, closes: true)
    #expect(asked.words.isEmpty)
  }

  @Test
  func whatTheRunningChatSaysWinsOverTheList() {
    var facts = facts()
    facts.contextSizes = [100_000, 936_000]
    #expect(
      NodModelPicker(facts: facts).contexts
        == .strip(.copilotSDK, [100_000, 936_000], selected: .short, isEnabled: true))
  }

  @Test
  func aPickStaysWithItsProvider() {
    let picker = NodModelPicker(facts: facts(.claudeAgentSDK, "opus", "Opus", picked: .short))
    #expect(picker.context(of: choice(.claudeAgentSDK, "sonnet")) == .short)
    let long = NodModelPicker(facts: facts(picked: .long))
    #expect(long.context(of: choice(.claudeAgentSDK, "opus")) == .long)
    #expect(
      NodModelPicker(facts: facts(.claudeAgentSDK, "opus", "Opus", picked: .long))
        .context(of: choice(.copilotSDK, "claude-opus-5.5")) == .short,
      "Long costs more there, and nobody picked it there")
  }

  @Test
  func sizesAreNeverRoundedUp() {
    #expect(NodPickerWords.size(200_000) == "200K" && NodPickerWords.size(936_000) == "936K")
    #expect(NodPickerWords.size(1_000_000) == "1M" && NodPickerWords.size(1_048_576) == "1M")
    #expect(NodPickerWords.size(1_990_000) == "1.9M" && NodPickerWords.size(127_999) == "127K")
  }

  @Test
  func theWordsAreThoseOfTheDesign() {
    func words(_ context: NodContext, _ engine: NodEngine) -> [String] {
      [false, true].map { NodPickerWords.context(context, on: engine, isNarrow: $0) }
    }
    #expect(words(.short, .copilotSDK) == ["Good for most chats", "Good for most chats"])
    #expect(
      words(.long, .copilotSDK) == [
        "For big projects, uses more of your plan", "Uses more of your plan",
      ])
    #expect(
      words(.short, .claudeAgentSDK) == [
        "Older messages are summed up sooner", "Sums up sooner",
      ])
    #expect(
      words(.long, .claudeAgentSDK) == ["For big projects and long chats", "For long chats"])
    #expect(NodPickerWords.oneSize == "This model has one size")
  }

  @Test
  func aModelWhoseLongRequestsCostMoreStartsWithShortAndSaysSo() {
    var haiku = facts(.claudeAgentSDK, "haiku", "Haiku")
    var listed = Self.model("haiku", "Haiku")
    listed.longCostsMore = true
    haiku.offers[0].models.append(listed)
    let own = choice(.claudeAgentSDK, "haiku")
    #expect(NodModelPicker(facts: haiku).context(of: own) == .short)
    #expect(NodModelPicker(facts: haiku).title(of: own) == "Haiku, Medium")
    haiku.pickedContext = .long
    #expect(NodModelPicker(facts: haiku).title(of: own) == "Haiku, Medium, Long")
    let asked = Asked()
    asked.menu(haiku).useForNewLoops()
    #expect(asked.words == ["new haiku long"])
    let notes = [false, true].map {
      NodPickerWords.context(.long, on: .claudeAgentSDK, longCostsMore: true, isNarrow: $0)
    }
    #expect(notes == ["For big projects, costs more", "Costs more"])
    haiku.defaults.setDefault(
      "haiku", level: .medium, context: .long, on: .claudeAgentSDK, for: .sketch)
    #expect(NodModelPicker(facts: haiku).foot.newLoops?.isDone == true)
    let saved = haiku.defaults.saved(for: .sketch)
    #expect(saved?.context == .long)
  }

  @Test
  func longDoesNotComeAlongToAModelWhereItCostsMore() {
    var dear = Self.model("claude-haiku-5.5", "Claude Haiku 5.5")
    dear.longCostsMore = true
    let (own, big) = (
      choice(.copilotSDK, dear.id), choice(.copilotSDK, "claude-opus-5.5")
    )
    var long = facts(picked: .long)
    long.offers[1].models.append(dear)
    #expect(NodModelPicker(facts: long).context(of: own) == .short)
    #expect(NodModelPicker(facts: long).context(of: big) == .long)

    let start = NodStart(
      engine: .copilotSDK, model: long.offers[1].models[1], reason: .pickedForThisLoop,
      context: .long)
    #expect(NodDraftModelField.pick(own, nil, model: dear, from: start).context == nil)
    let onDear = NodStart(
      engine: .copilotSDK, model: dear, reason: .pickedForThisLoop, context: .long)
    #expect(NodDraftModelField.pick(own, .high, model: dear, from: onDear).context == .long)

    var waiting = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    waiting.engineOffers = long.offers
    waiting.pendingPick = NodPick(
      engine: .copilotSDK, model: big.model, level: nil, context: .long)
    #expect(waiting.pendingContext(for: own) == nil)
    #expect(waiting.pendingContext(for: big) == .long)
    waiting.pendingPick = NodPick(engine: .copilotSDK, model: own.model, level: nil, context: .long)
    #expect(waiting.pendingContext(for: own) == .long)
  }

  // MARK: Picking

  @Test
  func aClickPicksAndCloses() {
    let asked = Asked()
    let menu = asked.menu(facts(needs: 10_000))
    menu.pickContext(.long, closes: true)
    #expect(asked.words == ["context claude-opus-5.5 long", "close"])
    #expect(asked.said == ["Claude Opus 5.5, Medium, Long, from GitHub Copilot"])
    asked.words = []
    menu.pickContext(.short, closes: true)
    #expect(asked.words == ["close"], "it is in use already")
  }

  @Test
  func theSizeOfAnotherModelPicksThatModelToo() {
    let asked = Asked()
    let menu = asked.menu(facts(.claudeAgentSDK, "sonnet", "Sonnet"))
    _ = menu.press(.up)
    menu.pickContext(.long, closes: true)
    #expect(asked.words == ["context opus long", "close"])
  }

  @Test
  func tabReachesTheSizesAfterTheLevelAndTheArrowsChoose() {
    let asked = Asked()
    let menu = asked.menu(facts())
    _ = menu.press(.tab)
    #expect(menu.stop == .level)
    _ = menu.press(.tab)
    #expect(menu.stop == .context)
    #expect(menu.press(.left) && asked.words.isEmpty)
    #expect(menu.press(.right) && asked.words == ["context claude-opus-5.5 long"])
    _ = menu.press(.tab)
    #expect(menu.stop == .newLoops)
    _ = menu.press(.backTab)
    #expect(menu.press(.enter) && asked.words.last == "close")
  }

  // MARK: A chat that is too long

  @Test
  func goingToShortAsksOnlyWhenTheChatIsTooLong() {
    let asked = Asked()
    asked.menu(facts(picked: .long, needs: 200_000)).pickContext(.short, closes: true)
    #expect(asked.words == ["context claude-opus-5.5 short", "close"])
    asked.words = []

    let menu = asked.menu(facts(picked: .long, needs: 200_001))
    menu.pickContext(.short, closes: true)
    #expect(asked.words.isEmpty)
    let question = menu.picker.question
    #expect(question?.title == "This chat is too long for Short")
    #expect(
      question?.text == "Nod would sum up the older messages first. You can still read them here.")
    #expect(question?.yes == "Sum up and switch" && question?.keep == "Keep Long")
    #expect(menu.picker.context(of: menu.picker.facts.inUse) == .long, "nothing changed yet")
    menu.answer(isYes: false)
    #expect(asked.words.isEmpty && menu.picker.question == nil)
    menu.pickContext(.short, closes: true)
    menu.answer(isYes: true)
    #expect(asked.words == ["context claude-opus-5.5 short", "close"])
  }

  @Test
  func goingToLongNeverAsks() {
    let asked = Asked()
    asked.menu(facts(needs: 5_000_000)).pickContext(.long, closes: true)
    #expect(asked.words == ["context claude-opus-5.5 long", "close"])
  }

  @Test
  func aModelThatHoldsLessAsksInTheSameWay() {
    let asked = Asked()
    let menu = asked.menu(facts(.claudeAgentSDK, "opus", "Opus", needs: 300_000))
    menu.pick(choice(.claudeAgentSDK, "sonnet"))
    #expect(asked.words == ["pick sonnet"], "it holds as much")
    asked.words = []
    menu.pick(choice(.claudeAgentSDK, "old"), closes: true)
    #expect(asked.words.isEmpty)
    #expect(menu.picker.question?.title == "This chat is too long for Old")
    #expect(menu.picker.question?.keep == "Keep Opus")
    menu.answer(isYes: false)
    #expect(menu.picker.marked == choice(.claudeAgentSDK, "opus"))
    menu.pick(choice(.copilotSDK, "mini"), closes: true)
    menu.open(.provider(.copilotSDK))
    menu.pick(choice(.copilotSDK, "mini"), closes: true)
    #expect(asked.words == ["pick mini", "close"], "another provider gets the words anew")
  }

  @Test
  func theQuestionIsAnsweredWithTheKeys() {
    let asked = Asked()
    let menu = asked.menu(facts(picked: .long, needs: 300_000))
    for _ in 0..<2 { _ = menu.press(.tab) }
    _ = menu.press(.left)
    #expect(menu.stop == .answer(isYes: true))
    #expect(asked.said.last?.hasPrefix("This chat is too long for Short.") == true)
    _ = menu.press(.right)
    #expect(menu.stop == .answer(isYes: false))
    #expect(menu.press(.enter) && asked.words.isEmpty && menu.picker.question == nil)
    menu.pickContext(.short, closes: true)
    #expect(menu.press(.escape) && menu.picker.question == nil && asked.words.isEmpty)
    #expect(menu.press(.escape) && asked.words == ["close"])
  }

  @Test
  func theQuestionGoesWhenTheChatFitsAgain() {
    let menu = Asked().menu(facts(picked: .long, needs: 300_000))
    menu.pickContext(.short, closes: true)
    #expect(menu.picker.question != nil)
    menu.update(facts(picked: .long, needs: 50_000))
    #expect(menu.picker.question == nil)
  }
}

extension NodContextTests {
  // MARK: New chats

  @Test
  func useForNewChatsNamesTheSizeOnlyWhenItIsUnusual() {
    let usual = NodModelPicker(facts: facts()).foot.newLoops
    #expect(usual?.detail == "Makes new chats start with Claude Opus 5.5, Medium.")
    let long = NodModelPicker(facts: facts(picked: .long)).foot.newLoops
    #expect(long?.detail == "Makes new chats start with Claude Opus 5.5, Medium, Long.")
    #expect(long?.tightDetail == "New chats start with Claude Opus 5.5, Medium, Long.")
    #expect(long?.shortDetail == "With Opus 5.5, Medium, Long.")
    let asked = Asked()
    asked.menu(facts(picked: .long)).useForNewLoops()
    #expect(asked.words == ["new claude-opus-5.5 long"])

    var saved = facts(picked: .long)
    saved.defaults.setDefault(
      "claude-opus-5.5", level: .medium, context: .long, on: .copilotSDK, for: .sketch)
    #expect(NodModelPicker(facts: saved).foot.newLoops?.isDone == true)
    saved.pickedContext = .short
    #expect(NodModelPicker(facts: saved).foot.newLoops?.isDone == false)
  }

  private func again(_ settings: NodSettings) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: JSONEncoder().encode(settings))
  }

  private func withModels(_ body: () throws -> Void) rethrows {
    let (claude, copilot) = (
      NodModelCatalog.discoveredClaudeModels, NodModelCatalog.discoveredCopilotModels
    )
    defer {
      NodModelCatalog.discoveredClaudeModels = claude
      NodModelCatalog.discoveredCopilotModels = copilot
    }
    NodModelCatalog.discoveredClaudeModels = Self.offers[0].models
    NodModelCatalog.discoveredCopilotModels = [Self.model("gpt-6-sol", "GPT-6 Sol")]
    try body()
  }

  @Test
  func aSizeIsSavedWithItsModelAndOnlyForIt() throws {
    try withModels {
      var settings = NodSettings()
      settings.setDefault("opus", context: .short, on: .claudeAgentSDK, for: .sketch)
      settings.setDefault(
        "gpt-6-sol", level: .high, context: .long, on: .copilotSDK, for: .goalBased)
      settings = try again(settings)
      #expect(settings.start(for: .sketch).context == .short)
      let goal = settings.start(for: .goalBased)
      #expect(goal.context == .long && goal.level == .high && goal.model.id == "gpt-6-sol")
      settings.modelsByLoopType["sketch"] = "sonnet"
      #expect(settings.start(for: .sketch).context == nil)
      settings.setDefault("opus", context: .long, on: .claudeAgentSDK, for: .sketch)
      #expect(settings.start(for: .sketch).context == .long)
    }
  }

  @Test
  func aPickInAChatDoesNotMakeLaterChatsLong() throws {
    try withModels {
      var settings = NodSettings()
      settings.rememberPick("gpt-6-sol", level: .high, on: .copilotSDK)
      #expect(settings.start(for: .sketch).context == nil)
    }
  }

  @Test
  func aHostGetsTheSizeSavedWithItsModel() throws {
    try withModels {
      var mac = GraphcodeSettings()
      mac.nod.setDefault("gpt-6-sol", context: .long, on: .copilotSDK, for: .goalBased)
      mac.nod.setDefault("opus", context: .short, on: .claudeAgentSDK, for: .sketch)
      let sent = try JSONEncoder().encode(HostSettings(mac, namesSessions: true, hasNod: true))
      let nod = try JSONDecoder().decode(HostSettings.self, from: sent)
        .applied(to: GraphcodeSettings()).settings.nod
      #expect(nod.start(for: .goalBased).context == .long)
      #expect(nod.start(for: .sketch).context == nil)
    }
  }

  @Test
  func theLaunchCarriesTheSizeWhereAnOlderNodDoesNotSeeIt() throws {
    try withModels {
      var settings = GraphcodeSettings()
      settings.nod.setDefault("gpt-6-sol", context: .long, on: .copilotSDK, for: .sketch)
      let node = LoopNode(title: "Relay", loopType: .sketch, backend: .nod)
      #expect(ZmxSessionLauncher.nodStart(forNode: node, settings: settings).context == .long)
      let arguments = ZmxSessionLauncher.nodArguments(
        forNode: node, projectPath: nil, settings: settings)
      #expect(!arguments.contains { $0.contains("context") || $0 == "long" })
      let environment = NodRuntimeLocator.environment(forNodeID: node.id, context: .long)
      #expect(environment["NOD_CONTEXT"] == "long")
      #expect(NodRuntimeLocator.environment(forNodeID: node.id)["NOD_CONTEXT"]?.isEmpty == true)
    }
  }

  @Test
  func aForkASideChatAndAChildKeepTheSize() throws {
    let long = try #require(NodBrief.Context(engine: .copilotSDK, size: .long))
    let source = LoopNode(title: "Relay", loopType: .sketch, backend: .nod)
    let graph = LoopGraph(project: ProjectRef(path: "/p", name: "p"), nodes: [source], edges: [])
    let fork = NodFork(
      of: source, in: graph, atMessage: "m",
      origin: .init(engine: .copilotSDK, model: "x", level: nil, context: .long, history: ""),
      briefPath: "/b")
    #expect(fork.brief.context == long)
    let side = SideChatLaunch(
      id: UUID(), parentID: UUID(), workingDirectory: "/", projectPath: "/", engine: .copilotSDK,
      context: .long, history: "")
    #expect(side.brief().context == long)
    let step = NodPlanStep(id: "1", text: "x", files: [])
    let made = NodCompositePlan(title: "p", steps: [step])
      .makeComposite(plannedIn: source, context: long) { _ in "/b" }
    #expect(made.briefs.map(\.brief.context) == [long])
    let json = String(decoding: try JSONEncoder().encode(fork.brief), as: UTF8.self)
    #expect(json.contains(#""size":"long""#))
    #expect(NodBrief.Context(engine: .codex, size: nil) == nil)
  }

  // MARK: In the chat

  private func chat(
    _ picked: String? = nil, engine: String = "copilot", commands: [String] = ["setContext"],
    costsMore: Bool = false
  ) -> NodChatFeature.State {
    var log = NodLog()
    log.session(model: engine == "claude" ? "opus" : "claude-opus-5.5", engine: engine)
    var options: [String: Any] = [
      "mode": "work", "efforts": [], "level": "medium", "levels": ["low", "medium"],
      "contextSizes": Self.sizes, "commands": commands,
    ]
    options["pickedContext"] = picked
    if costsMore { options["longCostsMore"] = true }
    log.add("options", options)
    log.add(
      "usage", ["inputTokens": 1, "outputTokens": 1, "contextUsed": 0.4, "contextNeeds": 300_000])
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    state.transcript = log.transcript
    state.engineOffers = Self.offers
    return state
  }

  @Test
  func theButtonNamesTheSizeOnlyWhenItIsUnusual() {
    #expect(chat().shownContext == nil && chat("short").shownContext == nil)
    #expect(chat("long").shownContext == .long)
    #expect(chat("short", engine: "claude").shownContext == .short)
    #expect(chat("long", engine: "claude").shownContext == nil)
    #expect(chat("long").pickerFacts.contextNeeds == 300_000)
  }

  @Test
  func theButtonFollowsTheUsualSizeOfTheModel() {
    #expect(chat(engine: "claude", costsMore: true).shownContext == nil)
    #expect(chat("long", engine: "claude", costsMore: true).shownContext == .long)
  }

  @Test
  func anOlderNodIsOfferedNoSizes() {
    let old = chat(commands: [])
    #expect(NodModelPicker(facts: old.pickerFacts).contexts == .none)
    var picker = NodModelPicker(facts: old.pickerFacts)
    picker.open(.provider(.claudeAgentSDK))
    #expect(picker.contexts != .none, "the new provider starts a new Nod")
  }

  @Test
  func theSizeGoesToTheRuntimeAndWithAnotherProviderToItsStart() async {
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: chat()) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.isSignedIn = { _ in true }
      $0.nodSettings.chooseEngine = { pick, _ in
        sent.withValue { $0.append("start \(pick.model ?? "-") \(pick.context?.rawValue ?? "-")") }
      }
      $0.nodClient.send = { _, command in
        let words =
          switch command {
          case .setModel(let picked): "model \(picked.model)"
          case .setContext(let picked): "context \(picked.context.rawValue)"
          default: "other"
          }
        sent.withValue { $0.append(words) }
      }
    }
    store.exhaustivity = .off
    let own = store.state.ownChoice
    await store.send(.modelMenu(.contextPicked(own, .long)))
    await store.send(.modelMenu(.contextPicked(choice(.copilotSDK, "other"), .long)))
    await store.finish()
    #expect(sent.value == ["context long", "model other", "context long"])
    sent.setValue([])

    let opus = choice(.claudeAgentSDK, "opus")
    await store.send(.modelMenu(.contextPicked(opus, .short)))
    #expect(store.state.shownContext == .short && store.state.pickerFacts.pickedContext == .short)
    await store.send(.modelMenu(.levelPicked(opus, .low)))
    await store.send(.modelMenu(.closed))
    await store.finish()
    await store.skipReceivedActions()
    #expect(sent.value == ["start opus short"])
  }

  // MARK: Old and new

  @Test
  func whatIsUnknownCostsNothingElse() throws {
    let options = try NodProtocol.makeDecoder().decode(
      NodEvent.Options.self,
      from: Data(
        #"{"mode":"plan","efforts":[],"commands":["x"],"contextSizes":"big","pickedContext":"huge"}"#
          .utf8))
    #expect(options.mode == .plan && options.contextSizes == nil && options.pickedContext == nil)
    let pick = try JSONDecoder().decode(
      NodPick.self, from: Data(#"{"engine":"copilot","model":"m","context":"huge"}"#.utf8))
    #expect(pick == NodPick(engine: .copilotSDK, model: "m"))
    let listing = Data(
      #"{"models":[{"id":"a","name":"A","contextSizes":[200000,936000],"longCostsMore":true},{"id":"b","name":"B"}]}"#
        .utf8)
    #expect(
      NodModelDiscovery.models(from: listing).map(\.contextSizes) == [[200_000, 936_000], nil])
    #expect(NodModelDiscovery.models(from: listing).map(\.longCostsMore) == [true, false])
  }
}
