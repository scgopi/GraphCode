import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@MainActor
struct NodModelPickerTests {
  private nonisolated static let all: [NodEffort] = [.low, .medium, .high, .xhigh, .max]

  private func model(
    _ id: String, _ name: String, _ levels: [NodEffort]? = all, normal: NodEffort? = .medium
  ) -> NodModel {
    NodModel(
      id: id, displayName: name, family: .other, tier: .standard, levels: levels,
      defaultLevel: levels?.isEmpty == false ? normal : nil)
  }

  private func offers(codex: NodEngineOffer.Status = .signedIn) -> [NodEngineOffer] {
    [
      NodEngineOffer(
        engine: .claudeAgentSDK, status: .signedIn,
        models: [model("opus", "Opus"), model("sonnet", "Sonnet"), model("haiku", "Haiku", [])]),
      NodEngineOffer(
        engine: .copilotSDK, status: .signedIn,
        models: [
          model("auto", "Auto", nil), model("claude-opus-5.5", "Claude Opus 5.5", [.low, .high]),
          model("gpt-5-mini", "GPT-5 Mini", [.low, .medium, .high]),
        ]),
      NodEngineOffer(
        engine: .codex, status: codex, models: [model("gpt-6-sol", "GPT-6 Sol")]),
    ]
  }

  private func facts(
    _ engine: NodEngine = .claudeAgentSDK, _ id: String = "sonnet", _ name: String = "Sonnet",
    picked: NodEffort? = nil, offers: [NodEngineOffer]? = nil
  ) -> NodPickerFacts {
    NodPickerFacts(
      offers: offers ?? self.offers(), engine: engine, model: id, modelName: name, picked: picked)
  }

  private func choice(_ engine: NodEngine, _ id: String) -> NodModelChoice {
    NodModelChoice(engine: engine, model: id)
  }

  /// What the menu asked for, in order.
  private final class Asked {
    var words: [String] = []
    var favorites: [NodModelChoice] = []

    @MainActor
    func menu(_ facts: NodPickerFacts) -> NodPickerModel {
      NodPickerModel(
        facts: facts,
        actions: NodPickerActions(
          pick: { self.words.append("pick \($0.model)") },
          pickLevel: { self.words.append("level \($0.model) \($1.rawValue)") },
          setFavorites: { self.favorites = $0 },
          useForNewLoops: { choice, level, _ in
            self.words.append("new \(choice.model) \(level?.rawValue ?? "-")")
          },
          signIn: { self.words.append("sign in \($0.rawValue)") },
          close: { self.words.append("close") }, say: { _ in }))
    }
  }

  @Test
  func theMenuOpensOnTheModelInUse() {
    let picker = NodModelPicker(facts: facts())
    #expect(picker.tab == .provider(.claudeAgentSDK))
    #expect(picker.marked == choice(.claudeAgentSDK, "sonnet"))
    #expect(picker.rows.filter(\.isInUse).map(\.name) == ["Sonnet"])
    #expect(picker.rows.map(\.number) == [1, 2, 3])
  }

  @Test
  func searchPutsTheProviderInUseAndTheBestNameFirst() {
    var picker = NodModelPicker(facts: facts(.copilotSDK, "gpt-5-mini", "GPT-5 Mini"))
    picker.search("opus")
    #expect(picker.rows.map(\.name) == ["Claude Opus 5.5", "Opus"])
    #expect(picker.marked == choice(.copilotSDK, "claude-opus-5.5"))
    picker.search("llama")
    #expect(picker.rows.isEmpty && picker.marked == nil)
    #expect(NodModelPicker.rank(model("a", "Opus"), "opus") == 0)
    #expect(NodModelPicker.rank(model("a", "Claude Opus 5"), "5 claude") == 4)
  }

  @Test
  func theLevelIsMediumUntilSomebodyPicksOne() {
    let sonnet = choice(.claudeAgentSDK, "sonnet")
    #expect(NodModelPicker(facts: facts()).level(of: sonnet) == .medium)
    #expect(NodModelPicker(facts: facts(picked: .max)).level(of: sonnet) == .max)
    let picker = NodModelPicker(facts: facts(picked: .max))
    #expect(picker.level(of: choice(.copilotSDK, "gpt-5-mini")) == .high)
    #expect(picker.level(of: choice(.claudeAgentSDK, "haiku")) == nil)
    #expect(picker.levels(of: choice(.copilotSDK, "auto")) == nil)
  }

  @Test
  func anotherProviderIsLockedWhileNodWorks() {
    var facts = facts()
    facts.isWorking = true
    var picker = NodModelPicker(facts: facts)
    #expect(picker.rows.allSatisfy { $0.isEnabled })
    picker.open(.provider(.codex))
    #expect(!picker.rows.isEmpty && picker.rows.allSatisfy { !$0.isEnabled })
    #expect(picker.marked == nil && picker.foot.icon == .clock)
    let asked = Asked()
    let menu = asked.menu(facts)
    menu.pick(choice(.codex, "gpt-6-sol"))
    #expect(asked.words.isEmpty)
  }

  @Test
  func aPlanThatIsUsedUpCannotBePicked() {
    var facts = facts()
    facts.usedUp = [.codex: nil]
    var picker = NodModelPicker(facts: facts)
    picker.open(.provider(.codex))
    #expect(picker.sign(of: .codex) == .attention)
    #expect(picker.rows.allSatisfy { !$0.isEnabled } && picker.message != nil)
  }

  @Test
  func theKeysPickAndClose() {
    let asked = Asked()
    let menu = asked.menu(facts())
    #expect(menu.press(.up) && menu.press(.enter))
    #expect(asked.words == ["pick opus", "close"])
    asked.words = []
    _ = menu.press(.command(3))
    #expect(asked.words == ["pick haiku", "close"])
    asked.words = []
    _ = menu.press(.command(9))
    #expect(asked.words.isEmpty)
    menu.search("opus")
    _ = menu.press(.escape)
    #expect(menu.picker.query.isEmpty && asked.words.isEmpty)
    _ = menu.press(.escape)
    #expect(asked.words == ["close"])
  }

  @Test
  func theArrowsChangeTheLevelOnceTabIsThere() {
    let asked = Asked()
    let menu = asked.menu(facts())
    _ = menu.press(.tab)
    #expect(menu.stop == .level)
    _ = menu.press(.right)
    #expect(asked.words == ["level sonnet high"])
    _ = menu.press(.tab)
    #expect(menu.stop == .newLoops)
    #expect(menu.press(.space))
    #expect(asked.words.last == "new sonnet medium")
    menu.search("o")
    #expect(menu.stop == .search && !menu.press(.space) && !menu.press(.left))
  }

  @Test
  func starringAndMovingFavorites() {
    let asked = Asked()
    var facts = facts()
    let (opus, codex) = (choice(.claudeAgentSDK, "opus"), choice(.codex, "gpt-6-sol"))
    let hidden = choice(.openCode, "x")
    facts.favorites = [opus, hidden, codex]
    let menu = asked.menu(facts)
    menu.open(.favorites)
    #expect(menu.picker.rows.map(\.choice) == [opus, codex])
    menu.moveFavorite(codex, by: -1)
    #expect(asked.favorites == [codex, opus, hidden])
    menu.star(opus)
    #expect(asked.favorites == [hidden, codex])
  }

  @Test
  func favoritesOfAnUnknownProviderStayInTheFile() throws {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-favorites-\(UUID().uuidString)/favorites.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let opus = choice(.claudeAgentSDK, "opus")
    #expect(NodFavorites.load(from: file).isEmpty)
    NodFavorites.save([opus], to: file)
    #expect(NodFavorites.load(from: file) == [opus])
    try Data(#"[{"engine":"next","model":"a"},{"engine":"codex","model":"b"}]"#.utf8)
      .write(to: file)
    #expect(NodFavorites.load(from: file) == [choice(.codex, "b")])
    NodFavorites.save([opus], to: file)
    let stored = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: file))
    #expect(stored.map { $0["engine"] } == ["claude", "next"])
  }

  // MARK: For one new loop

  @Test
  func aModelPickedInTheFormIsForThatLoopAlone() throws {
    var settings = NodSettings()
    settings.setDefault("haiku", on: .claudeAgentSDK, for: .goalBased)
    let pick = NodPick(engine: .claudeAgentSDK, model: "opus", level: .max)
    var draft = NodeDraft(
      title: "Relay", loopType: .goalBased, backend: .nod, modelTier: .fast, nodPick: pick)
    draft = try JSONDecoder().decode(NodeDraft.self, from: JSONEncoder().encode(draft))
    let node = try JSONDecoder().decode(
      LoopNode.self, from: JSONEncoder().encode(draft.makeNode()))
    #expect(node.nodPick == pick)
    let start = settings.start(for: node)
    #expect(start.model.id == "opus" && start.level == .max && start.reason == .pickedForThisLoop)
    #expect(settings.start(for: .goalBased).model.id == "haiku")
    draft.backend = .claudeCode
    #expect(draft.makeNode().nodPick == nil)
  }

  @Test
  func aPickThatCannotRunGivesWayToTheDefault() {
    let settings = NodSettings()
    let gone = NodPick(engine: .claudeAgentSDK, model: "gone")
    #expect(settings.start(for: .goalBased, picked: gone) == settings.start(for: .goalBased))
    let program = NodPick(engine: .codex, model: "default")
    #expect(settings.start(for: .timeBased, picked: program) == settings.start(for: .timeBased))
  }

  // MARK: In the chat

  private func chat(working: Bool = false) -> NodChatFeature.State {
    var log = NodLog()
    log.session(model: "sonnet", engine: "claude")
    if working { log.turn(1) }
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    state.transcript = log.transcript
    state.engineOffers = offers()
    return state
  }

  private func store(
    _ state: NodChatFeature.State, chosen: LockIsolated<[String]>
  ) -> TestStoreOf<NodChatFeature> {
    let store = TestStore(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodSettings.isSignedIn = { _ in true }
      $0.nodSettings.chooseEngine = { pick, _ in
        chosen.withValue {
          $0.append(
            "\(pick.engine.rawValue) \(pick.model ?? "-") \(pick.level?.rawValue ?? "-")")
        }
      }
      $0.nodClient.send = { _, command in
        chosen.withValue { $0.append(String(describing: command).prefix(8).lowercased()) }
      }
    }
    store.exhaustivity = .off
    return store
  }

  @Test
  func anotherProviderWaitsForTheLevelAndStartsOnce() async {
    let chosen = LockIsolated<[String]>([])
    let store = store(chat(), chosen: chosen)
    let sol = choice(.codex, "gpt-6-sol")
    await store.send(.modelMenu(.picked(sol)))
    #expect(store.state.shownChoice == sol && store.state.shownModelName == "GPT-6 Sol")
    await store.send(.modelMenu(.levelPicked(sol, .high)))
    #expect(chosen.value.isEmpty)
    await store.send(.modelMenu(.closed))
    await store.finish()
    await store.skipReceivedActions()
    #expect(chosen.value == ["codex gpt-6-sol high"])
    #expect(store.state.pendingPick == nil)
  }

  @Test
  func goingBackToTheOwnModelChangesNothing() async {
    let chosen = LockIsolated<[String]>([])
    let store = store(chat(), chosen: chosen)
    await store.send(.modelMenu(.picked(choice(.codex, "gpt-6-sol"))))
    await store.send(.modelMenu(.picked(store.state.ownChoice)))
    await store.send(.modelMenu(.closed))
    await store.finish()
    #expect(chosen.value.isEmpty && store.state.pendingPick == nil)
  }

  @Test
  func aPickIsDroppedWithAWordWhenNodBeganToWork() async {
    let chosen = LockIsolated<[String]>([])
    var state = chat(working: true)
    state.pendingPick = NodPick(engine: .codex, model: "gpt-6-sol")
    let store = store(state, chosen: chosen)
    await store.send(.modelMenu(.closed))
    await store.finish()
    #expect(chosen.value.isEmpty && store.state.pendingPick == nil)
    #expect(store.state.sendError?.contains("stays with Claude") == true)
    await store.send(.modelMenu(.picked(choice(.codex, "gpt-6-sol"))))
    #expect(store.state.pendingPick == nil)
  }

  @Test
  func theMenuStaysInsideTheWindow() {
    let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let size = NodModelPickerView.size(isNarrow: false)
    let box = CGRect(x: 700, y: 60, width: 280, height: 80)
    let above = NodPickerPanel.frame(size: size, beside: box, side: .above, in: window)
    #expect(above.minY == 148 && above.maxX == 984 && above.height == size.height)
    let high = CGRect(x: 40, y: 300, width: 900, height: 80)
    let short = NodPickerPanel.frame(size: size, beside: high, side: .above, in: window)
    #expect(short.maxY == 784 && short.minX == 40)
    let field = CGRect(x: 200, y: 600, width: 400, height: 36)
    let below = NodPickerPanel.frame(size: size, beside: field, side: .below, in: window)
    #expect(below.maxY == 592 && below.maxX == 600)
    let low = CGRect(x: 200, y: 120, width: 400, height: 36)
    let flipped = NodPickerPanel.frame(size: size, beside: low, side: .below, in: window)
    #expect(flipped.minY == 164 && flipped.maxX == 600)
  }

  @Test
  func commandNumbersReachTheMenuBeforeTheTabs() throws {
    let window = NodPickerPanel.Window(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: true)
    var numbers: [Int] = []
    window.onCommand = { numbers.append($0) }
    func key(_ words: String, _ flags: NSEvent.ModifierFlags) throws -> Bool {
      window.performKeyEquivalent(
        with: try #require(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: words, charactersIgnoringModifiers: words, isARepeat: false,
            keyCode: 0)))
    }
    let isTaken = try key("2", .command)
    #expect(isTaken)
    _ = try key("0", .command)
    _ = try key("3", [.command, .shift])
    #expect(numbers == [2])
  }

  @Test
  func theMenuSaysOnceWhoseModelIsStillInUse() {
    var picker = NodModelPicker(facts: facts())
    picker.open(.connect)
    #expect(picker.foot.line == "This chat still uses Sonnet, Medium, from Claude")
    #expect(picker.foot.icon == nil)
  }

  @Test
  func theNarrowButtonDropsTheMakersNameFirst() {
    let name = "Claude Opus 5.5"
    #expect(NodModelButton.shown(name, on: .copilotSDK, isCompact: true) == "Opus 5.5")
    #expect(NodModelButton.shown(name, on: .copilotSDK, isCompact: false) == name)
  }
}

extension NodModelPickerTests {
  // MARK: Providers that are switched off

  /// The menu of people who used Codex and Antigravity before both were switched off.
  private func factsWithTwoSwitchedOff() -> NodPickerFacts {
    let off = FeatureRamps.Configuration(
      features: ["nodCodexPlan": ["beta": 0], "nodAntigravity": ["beta": 0]])
    let engines = NodEngine.allCases.filter { engine in
      engine.ramp.map {
        FeatureRamps.isEnabled($0, configuration: off, channel: "beta", installID: "one")
      } ?? true
    }
    var facts = facts(offers: NodEngineOffers.offers(engines, programs: [:]) { _ in true })
    facts.favorites = [
      choice(.codex, "gpt-6-sol"), choice(.claudeAgentSDK, "sonnet"),
      choice(.antigravity, "gemini-3.8-flash"), choice(.claudeAgentSDK, "opus"),
    ]
    facts.usedUp[.copilotSDK] = .some(nil)
    return facts
  }

  @Test
  func nothingOfAProviderThatIsOffIsInTheMenu() {
    var picker = NodModelPicker(facts: factsWithTwoSwitchedOff())
    let on: Set<NodEngine> = [.claudeAgentSDK, .copilotSDK]
    #expect(
      picker.tabs == [
        .favorites, .provider(.claudeAgentSDK), .provider(.copilotSDK), .connect,
      ])

    func look(_ place: String) {
      #expect(Set(picker.rows.map(\.choice.engine)).isSubset(of: on), "\(place)")
      let message = picker.message
      var words = [message?.title, message?.text, picker.foot.line, picker.foot.detail]
      words += message?.buttons.map(\.title) ?? []
      words += picker.rows.map(\.provider) + picker.tabs.map { NodPickerWords.tab($0, in: picker) }
      for word in words.compactMap(\.self) {
        #expect(!word.contains("Codex") && !word.contains("Antigravity"), "\(place): \(word)")
      }
    }
    for tab in picker.tabs {
      picker.open(tab)
      look("\(tab)")
    }
    for query in ["gpt", "gemini", "no such model"] {
      picker.search(query)
      look(query)
    }
    picker.open(.favorites)
    #expect(picker.rows.map(\.name) == ["Sonnet", "Opus"])
    #expect(picker.rows.map(\.number) == [1, 2])
  }

  @Test
  func aFavoriteOfAProviderThatIsOffStaysSaved() {
    let asked = Asked()
    let menu = asked.menu(factsWithTwoSwitchedOff())
    menu.open(.favorites)
    menu.moveFavorite(choice(.claudeAgentSDK, "opus"), by: -1)
    #expect(Set(asked.favorites) == Set(factsWithTwoSwitchedOff().favorites))
    menu.star(choice(.claudeAgentSDK, "sonnet"))
    #expect(asked.favorites.contains(choice(.codex, "gpt-6-sol")))
    #expect(asked.favorites.contains(choice(.antigravity, "gemini-3.8-flash")))
  }
}
