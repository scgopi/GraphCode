import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// Models that Copilot names and the person's account cannot use. The lists of the catalogue are
/// shared by all tests, so the names put there are made up.
@MainActor
@Suite
struct NodCopilotUnavailableTests {
  private func models(_ ids: [String]) -> [NodModel] {
    ids.map { NodModelCatalog.copilotModel(id: $0) }
  }

  private func picker(
    _ ids: [String] = ["gpt-6-sol", "claude-opus-5.5", "claude-opus-5", "auto"],
    unavailable: [String] = ["gpt-5.6-sol", "gemini-3.8-flash", "gpt-7-sol"],
    inUse: String = "auto", favorites: [String] = []
  ) -> NodModelPicker {
    let offer = NodEngineOffer(
      engine: .copilotSDK, status: .signedIn, models: models(ids),
      newModels: ["gpt-7-sol"], unavailable: models(unavailable))
    var facts = NodPickerFacts(
      offers: [offer], engine: .copilotSDK, model: inUse, modelName: inUse, picked: nil)
    facts.favorites = favorites.map { NodModelChoice(engine: .copilotSDK, model: $0) }
    return NodModelPicker(facts: facts)
  }

  private func ids(_ rows: [NodModelPicker.Row]) -> [String] { rows.map(\.choice.model) }

  @Test
  func theyStandAtTheVeryBottomWithTheReason() throws {
    let picker = picker()
    #expect(picker.sections.map(\.title) == [nil, "Newest", "Older", "Not available"])
    let last = try #require(picker.sections.last)
    #expect(last.detail == "Switched off for your account")
    #expect(ids(last.rows) == ["gpt-7-sol", "gemini-3.8-flash", "gpt-5.6-sol"])
    #expect(
      last.rows.first?.words
        == "GPT-7 Sol, GitHub Copilot, Switched off for your account")
    #expect(Set(picker.sections.map(\.id)).count == 4)
    let short = self.picker(["gpt-6-sol", "auto"])
    #expect(short.sections.map(\.title) == [nil, "Not available"])
    #expect(self.picker(unavailable: []).sections.last?.title == "Older")
  }

  @Test
  func theyHaveNoShortcutNoNewAndNoStar() throws {
    let rows = try #require(picker(favorites: ["gpt-7-sol"]).sections.last).rows
    #expect(rows.allSatisfy { !$0.isEnabled && $0.number == nil && !$0.isNew && !$0.isFavorite })
    #expect(picker(["auto"]).rows.map(\.number) == [1, nil, nil, nil])
  }

  @Test
  func theyCannotBePicked() {
    var picked: [NodModelChoice] = []
    let model = NodPickerModel(
      facts: picker().facts, actions: NodPickerActions(pick: { picked.append($0) }, say: { _ in }))
    let off = NodModelChoice(engine: .copilotSDK, model: "gpt-7-sol")
    model.pick(off)
    for _ in 0..<20 { _ = model.press(.down) }
    #expect(model.picker.marked?.model == "claude-opus-5")
    for number in 1...9 { _ = model.press(.command(number)) }
    model.search("gemini")
    #expect(model.picker.marked == nil)
    _ = model.press(.enter)
    #expect(
      picked.map(\.model) == ["claude-opus-5.5", "gpt-6-sol", "claude-opus-5"],
      "Auto is in use already")
  }

  @Test
  func aSearchFindsThemLast() {
    var picker = picker()
    picker.search("sol")
    #expect(ids(picker.rows) == ["gpt-6-sol", "gpt-5.6-sol", "gpt-7-sol"])
    #expect(picker.sections.map(\.title) == [nil, "Not available"])
    picker.search("gemini")
    #expect(ids(picker.rows) == ["gemini-3.8-flash"])
    #expect(picker.message == nil)
  }

  @Test
  func theModelInUseIsShownOnceAndWithItsTick() {
    let picker = picker(inUse: "gpt-7-sol")
    #expect(picker.rows.filter(\.isInUse).map(\.isUnavailable) == [true])
    #expect(ids(picker.rows).filter { $0 == "gpt-7-sol" }.count == 1)
    #expect(picker.marked?.model == "auto")
  }

  @Test
  func aFavoriteStaysAndSaysWhy() throws {
    var picker = picker(favorites: ["gpt-7-sol", "gpt-6-sol"])
    picker.open(.favorites)
    #expect(ids(picker.rows) == ["gpt-7-sol", "gpt-6-sol"])
    let row = try #require(picker.rows.first)
    #expect(!row.isEnabled && row.isFavorite && row.number == nil && !row.isNew)
    #expect(row.provider == "GitHub Copilot, switched off for your account")
    #expect(picker.marked?.model == "gpt-6-sol")
  }

  // MARK: The catalogue

  private let listing = Data(
    #"""
    {"models":[{"id":"o-next","name":"O Next"},{"id":"o-off","name":"O Off"}],
    "unavailable":[{"id":"o-off","name":"O Off"},{"id":"auto","name":"Auto"}]}
    """#.utf8)

  private func withLists(_ data: Data, _ body: () throws -> Void) throws {
    let before = (
      NodModelCatalog.discoveredCopilotModels, NodModelCatalog.unavailableCopilotModels
    )
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-list-\(UUID().uuidString).json")
    defer {
      NodModelCatalog.discoveredCopilotModels = before.0
      NodModelCatalog.unavailableCopilotModels = before.1
      try? FileManager.default.removeItem(at: file)
    }
    try data.write(to: file)
    NodRuntimeLocator.loadModelLists(
      copilot: file, programs: file.deletingLastPathComponent(),
      claude: file.deletingLastPathComponent())
    try body()
  }

  @Test
  func noLoopStartsOnOneByItself() throws {
    try withLists(listing) {
      let offered = NodModelCatalog.models(for: .copilotSDK).map(\.id)
      #expect(offered.contains("o-next") && offered.contains("auto") && !offered.contains("o-off"))
      var settings = NodSettings(engine: .copilotSDK, modelsByLoopType: ["sketch": "o-off"])
      #expect(settings.start(for: .sketch).model.id == "auto")
      #expect(settings.start(for: .sketch).reason == .notOffered("o-off"))
      settings = NodSettings(engine: .copilotSDK)
      settings.rememberPick("o-off", on: .copilotSDK)
      #expect(settings.start(for: .sketch).model.id == "auto")
      let named = settings.start(
        for: .sketch, picked: NodPick(engine: .copilotSDK, model: "o-off"))
      #expect(named.model.id == "o-off" && named.reason == .pickedForThisLoop)
    }
  }

  @Test
  func theMenuGetsThemAndAnotherMachineItsWholeList() throws {
    try withLists(listing) {
      let offer = try #require(
        NodEngineOffers.offers([.copilotSDK], programs: [:], isSignedIn: { _ in true }).first)
      #expect(offer.unavailable.map(\.id) == ["o-off"])
      #expect(!offer.models.contains { $0.id == "o-off" })
      #expect(NodEngineOffer.onHost.unavailable.isEmpty)
      #expect(NodEngineOffer.onHost.models.contains { $0.id == "o-off" })
    }
  }

  @Test
  func theCommandLineSaysThatItIsSwitchedOff() throws {
    try withLists(listing) {
      let desk = NodModelDesk(
        settings: NodSettings(), engines: [.claudeAgentSDK, .copilotSDK], signIns: [:])
      let refused = desk.answer(NodWish(provider: "copilot", model: "o-off", loopType: .goalBased))
      #expect(refused.pick == nil)
      #expect(refused.refusal?.hasPrefix("o-off is switched off for your Copilot account.") == true)
      let copilot = try #require(refused.providers.last)
      #expect(!copilot.models.contains { $0.id == "o-off" })
      #expect(copilot.switchedOff?.map(\.id) == ["o-off"])
      #expect(refused.providers.first?.switchedOff == nil)
      #expect(
        GraphcodeCommand.render(refused).hasSuffix("\n  o-off  (switched off for your account)"))
    }
  }

  /// Copilot names only Auto for some accounts whatever they can use, but not when it also names
  /// what is switched off.
  @Test
  func withEverythingSwitchedOffOnlyAutoIsLeft() throws {
    let all = #"{"models":[{"id":"auto","name":"Auto"}],"unavailable":[{"id":"o-off","name":"O"}]}"#
    try withLists(Data(all.utf8)) {
      let offer = try #require(
        NodEngineOffers.offers([.copilotSDK], programs: [:], isSignedIn: { _ in true }).first)
      #expect(offer.account == ["auto"])
      let picker = NodModelPicker(
        facts: NodPickerFacts(
          offers: [offer], engine: .copilotSDK, model: "auto", modelName: "Auto"))
      #expect(ids(picker.rows) == ["auto", "o-off"])
    }
  }

  @Test
  func anAnswerWithoutModelsLeavesTheListAsItWas() throws {
    try withLists(listing) {
      let none = #"{"models":[],"unavailable":[{"id":"o-next","name":"O Next"}]}"#
      #expect(NodModelCatalog.takeUpCopilotModels(from: Data(none.utf8)).isEmpty)
      #expect(NodModelCatalog.unavailableCopilotModels.map(\.id) == ["o-off"])
    }
  }

  @Test
  func aListWithoutThemTakesThemBack() throws {
    try withLists(listing) {
      try withLists(Data(#"{"models":[{"id":"o-off","name":"O Off"}]}"#.utf8)) {
        #expect(NodModelCatalog.models(for: .copilotSDK).contains { $0.id == "o-off" })
      }
    }
  }
}
