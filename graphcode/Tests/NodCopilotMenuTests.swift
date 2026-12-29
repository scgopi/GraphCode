import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// The order of Copilot's models in the model menu, and what it must leave alone.
@Suite
struct NodCopilotMenuTests {
  private static func models(_ ids: [String]) -> [NodModel] {
    ids.map { NodModelCatalog.copilotModel(id: $0) }
  }

  private func menu(_ ids: String...) -> NodCopilotMenu { NodCopilotMenu(Self.models(ids)) }

  private func offer(
    _ ids: [String], account: Set<String>? = nil, new: Set<String> = []
  ) -> NodEngineOffer {
    NodEngineOffer(
      engine: .copilotSDK, status: .signedIn, models: Self.models(ids), account: account,
      newModels: new)
  }

  private func picker(
    _ offer: NodEngineOffer, inUse: String = "auto", favorites: [String] = []
  ) -> NodModelPicker {
    var facts = NodPickerFacts(
      offers: [offer], engine: .copilotSDK, model: inUse, modelName: inUse, picked: nil)
    facts.favorites = favorites.map { NodModelChoice(engine: .copilotSDK, model: $0) }
    return NodModelPicker(facts: facts)
  }

  private func ids(_ picker: NodModelPicker) -> [String] { picker.rows.map(\.choice.model) }

  // MARK: The order

  @Test
  func theBuiltInListBeginsWithTheNewestOfEachLine() {
    let menu = NodCopilotMenu(NodModelCatalog.models(for: .copilotSDK))
    #expect(menu.auto.map(\.id) == ["auto"])
    #expect(
      menu.newest.map(\.id) == [
        "claude-opus-5.5", "claude-fable-5.1", "gpt-6-sol", "claude-sonnet-5", "gpt-6-astra",
        "grok-4.5", "kimi-k3", "kimi-k2.7-code", "gpt-6-luna", "gemini-3.8-flash",
        "mai-code-1.1-flash",
      ])
    #expect(
      menu.older.map(\.id) == [
        "claude-opus-5", "claude-opus-4.8", "claude-opus-4.8-fast", "claude-opus-4.7",
        "claude-fable-5", "gpt-5.6-sol", "claude-sonnet-4.6", "gpt-5.6-terra", "gpt-5.5",
        "gpt-5.4", "gpt-5.3-codex", "gpt-5.6-luna", "gemini-3.7-flash",
        "gemini-3.6-flash", "gemini-3.5-flash", "claude-haiku-4.5", "gpt-5.4-mini", "gpt-5-mini",
      ])
  }

  @Test
  func onlyTheThreeHighestLinesOfAMakerAreNewest() {
    let makers = menu("gpt-5.9", "gpt-5.3-codex", "gpt-10-sol", "gpt-9-luna", "grok-4", "nova")
    #expect(makers.newest.map(\.id) == ["gpt-5.9", "gpt-10-sol", "grok-4", "gpt-9-luna"])
    #expect(makers.older.map(\.id) == ["gpt-5.3-codex", "nova"])
    // Of equal versions the more powerful one.
    let equal = menu("claude-haiku-5", "claude-sonnet-5", "claude-opus-5.0", "claude-fable-5")
    #expect(equal.older.map(\.id) == ["claude-haiku-5"])
  }

  @Test
  func theOthersStayOnTopOnTheDayOfAnOpus6() {
    let today = NodModelCatalog.models(for: .copilotSDK)
    let menu = NodCopilotMenu(today + Self.models(["claude-opus-6"]))
    #expect(
      menu.newest.map(\.id).filter { $0.hasPrefix("claude") }
        == ["claude-opus-6", "claude-fable-5.1", "claude-sonnet-5"])
    #expect(menu.older.first?.id == "claude-opus-5.5")
  }

  @Test
  func versionsAreNumbers() {
    let versions = menu("gpt-5.9-sol", "gpt-5.10-sol", "gpt-5-sol", "gpt-6-sol")
    #expect(versions.newest.map(\.id) == ["gpt-6-sol"])
    #expect(versions.older.map(\.id) == ["gpt-5.10-sol", "gpt-5.9-sol", "gpt-5-sol"])
    // Written another way it is still the same line.
    let opus = menu("claude-opus-4-9", "claude-opus-4.10", "claude-4.1-opus")
    #expect(opus.newest.map(\.id) == ["claude-opus-4.10"])
    #expect(opus.older.map(\.id) == ["claude-opus-4-9", "claude-4.1-opus"])
    // A date is not a version.
    let dated = menu("gpt-4-2024-11-20", "gpt-4.1", "gpt-4-2025-01-05")
    #expect(dated.newest.map(\.id) == ["gpt-4.1"])
    #expect(dated.older.map(\.id) == ["gpt-4-2025-01-05", "gpt-4-2024-11-20"])
  }

  @Test
  func thePlainModelStandsBeforeItsFastForm() {
    let fast = menu("claude-opus-5-fast", "claude-opus-5", "claude-opus-5.5-preview")
    #expect(fast.newest.map(\.id) == ["claude-opus-5.5-preview"])
    #expect(fast.older.map(\.id) == ["claude-opus-5", "claude-opus-5-fast"])
  }

  @Test
  func anUnknownNameBreaksNothing() {
    let odd = [
      "", "-", "---", "5", "5.5", ".", "gpt-", "gpt-.", "gpt-..5", "o-next", "GPT-7-Sol", "模型-3",
      "gpt-99999999999999999999999-sol", "x٣", "gpt-6-sol",
    ]
    let menu = NodCopilotMenu(Self.models(odd))
    let all = (menu.auto + menu.newest + menu.older).map(\.id)
    #expect(all.count == odd.count && Set(all) == Set(odd))
    #expect(menu.older.map(\.id).contains("gpt-6-sol"))
  }

  @Test
  func theOrderIsTheSameEachTime() {
    let models = NodModelCatalog.models(for: .copilotSDK)
    let first = NodCopilotMenu(models)
    #expect((0..<50).allSatisfy { _ in NodCopilotMenu(models) == first })
  }

  @Test
  func copilotsOwnCategoryWinsOverTheName() {
    let json = """
      {"models":[{"id":"nova-1","name":"Nova","category":"lightweight"},
      {"id":"flash-1","name":"Flash","category":"powerful"},
      {"id":"claude-opus-5.5","name":"Opus","category":"of a new kind"},
      {"id":"gpt-6-sol","name":"Sol"}]}
      """
    let found = NodModelCatalog.listedModels(from: Data(json.utf8))
    #expect(
      NodCopilotMenu(found).newest.map(\.id) == [
        "flash-1", "claude-opus-5.5", "gpt-6-sol", "nova-1",
      ]
    )
    #expect(found.map(\.tier) == [.standard, .fast, .capable, .standard], "defaults go by this")
  }

  // MARK: The menu

  @Test
  func theMenuHasItsThreeParts() {
    let picker = picker(offer(["gpt-5.6-sol", "gpt-6-sol", "claude-opus-5.5", "auto"]))
    #expect(picker.sections.map(\.title) == [nil, "Newest", "Older"])
    #expect(ids(picker) == ["auto", "claude-opus-5.5", "gpt-6-sol", "gpt-5.6-sol"])
    #expect(picker.rows.map(\.number) == [1, 2, 3, 4])
    #expect(Set(picker.sections.map(\.id)).count == 3)
  }

  @Test
  func aListWithNothingOlderHasNoHeadings() {
    let picker = picker(offer(["gpt-6-sol", "auto"]))
    #expect(picker.sections.map(\.title) == [nil])
    #expect(ids(picker) == ["auto", "gpt-6-sol"])
  }

  @Test
  func onlyTheAccountsModelsAreShown() {
    let all = ["gpt-6-sol", "claude-opus-5.5", "claude-opus-5", "auto"]
    var picker = picker(offer(all, account: ["gpt-6-sol", "claude-opus-5"]))
    #expect(ids(picker) == ["auto", "claude-opus-5", "gpt-6-sol"])
    picker.search("opus")
    #expect(ids(picker) == ["claude-opus-5"])
  }

  @Test
  func theChatsOwnModelStaysWhenItIsGone() throws {
    let all = ["gpt-6-sol", "claude-opus-5.5", "auto"]
    var known = picker(offer(all, account: ["gpt-6-sol"]), inUse: "claude-opus-5.5")
    #expect(ids(known) == ["auto", "claude-opus-5.5", "gpt-6-sol"])
    known.search("opus")
    #expect(ids(known) == ["claude-opus-5.5"])
    let unknown = picker(offer(all, account: ["gpt-6-sol"]), inUse: "gpt-3-sol")
    #expect(ids(unknown) == ["auto", "gpt-6-sol", "gpt-3-sol"])
    #expect(unknown.marked?.model == "gpt-3-sol")
    #expect(unknown.rows.filter(\.isInUse).map(\.choice.model) == ["gpt-3-sol"])
    #expect(unknown.foot.newLoops == nil, "nothing new starts on a model that is gone")
  }

  @Test
  func aListOfOnlyAutoIsNoList() {
    #expect(NodModelCatalog.account(Self.models(["auto"])) == nil)
    #expect(NodModelCatalog.account([]) == nil)
    #expect(NodModelCatalog.account(Self.models(["auto", "gpt-6-sol"])) == ["auto", "gpt-6-sol"])
  }

  @Test
  func namesWithoutNumbersNeedNoHeading() {
    let picker = picker(offer(["nova", "auto"]))
    #expect(picker.sections.map(\.title) == [nil])
    #expect(ids(picker) == ["auto", "nova"])
  }

  // MARK: New

  @Test
  func manyAtOnceAreAnotherAccountAndNotNew() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var seen = NodNewModels(first: ["a"])
    seen.add(["a", "b", "c", "d", "e", "f", "g"], at: now)
    #expect(seen.new(at: now).isEmpty)
    seen.add(["b", "h"], at: now)
    #expect(seen.new(at: now) == ["h"], "the six are known from then on")
    seen.add(["1", "2", "3", "4", "5"], at: now)
    #expect(seen.new(at: now) == ["h", "1", "2", "3", "4", "5"])
  }

  @Test
  func aModelIsNewForThirtyDays() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 24 * 60 * 60
    var seen = NodNewModels(first: ["a", "b"])
    #expect(seen.new(at: start).isEmpty)
    seen.add(["a", "c"], at: start)
    #expect(seen.new(at: start) == ["c"])
    seen.add(["a", "b", "c", "d"], at: start + 10 * day)
    #expect(seen.new(at: start + 29 * day) == ["c", "d"], "b only came back")
    #expect(seen.new(at: start + 30 * day) == ["d"])
    #expect(seen.new(at: start + 41 * day).isEmpty)
    #expect(seen.new(at: start - day).isEmpty, "a clock that was set back")
  }

  @Test
  func whatWasSeenIsRememberedInAFile() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-new-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("seen.json")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    NodNewModels.remember(Self.models(["auto"]), in: file, at: now)
    #expect(NodNewModels.load(from: file) == nil, "only Auto is no list")
    NodNewModels.remember(Self.models(["auto", "gpt-6-sol"]), in: file, at: now)
    #expect(try #require(NodNewModels.load(from: file)).new(at: now).isEmpty)
    NodNewModels.remember(Self.models(["auto", "gpt-6-sol", "gpt-7-sol"]), in: file, at: now)
    #expect(try #require(NodNewModels.load(from: file)).new(at: now + 60) == ["gpt-7-sol"])
    NodNewModels.remember(Self.models(["gpt-7-sol"]), in: file, at: now + 120)
    #expect(try #require(NodNewModels.load(from: file)).new(at: now + 180) == ["gpt-7-sol"])
    try Data("{".utf8).write(to: file)
    NodNewModels.remember(Self.models(["gpt-8-sol"]), in: file, at: now)
    #expect(try #require(NodNewModels.load(from: file)).new(at: now).isEmpty)
  }

  @Test
  func theRowSaysNew() throws {
    let row = try #require(
      picker(offer(["gpt-6-sol", "auto"], new: ["gpt-6-sol"])).rows.first { $0.isNew })
    #expect(row.choice.model == "gpt-6-sol")
    #expect(row.words == "GPT-6 Sol, GitHub Copilot, new")
  }

  // MARK: What stays

  @Test
  func favoritesKeepTheirOrderAndTheirModels() {
    var picker = picker(
      offer(["gpt-5.6-sol", "gpt-6-sol", "claude-opus-5.5", "auto"], account: ["gpt-6-sol"]),
      favorites: ["gpt-5.6-sol", "claude-opus-5.5", "gpt-6-sol"])
    picker.open(.favorites)
    #expect(ids(picker) == ["gpt-5.6-sol", "claude-opus-5.5", "gpt-6-sol"])
    #expect(picker.sections.map(\.title) == [nil])
  }

  @Test
  func equallyGoodHitsKeepTheirOrder() {
    var picker = picker(offer(["gpt-5.6-sol", "gpt-6-sol", "auto"]))
    picker.search("sol")
    #expect(ids(picker) == ["gpt-5.6-sol", "gpt-6-sol"])
  }

  @Test
  func otherProvidersKeepTheirOrder() {
    for engine in NodEngine.allCases where engine != .copilotSDK {
      let models = Self.models(["gpt-5.6-sol", "default", "gpt-6-sol", "claude-opus-5.5"])
      let facts = NodPickerFacts(
        offers: [NodEngineOffer(engine: engine, status: .signedIn, models: models)],
        engine: engine, model: "gone", modelName: "Gone", picked: nil)
      let picker = NodModelPicker(facts: facts)
      #expect(ids(picker) == models.map(\.id))
      #expect(picker.sections.map(\.title) == [nil])
    }
  }

  /// The order that picks the default of each kind of work, and what is offered at all.
  @Test
  func theCatalogAndItsDefaultsStay() {
    let ids = NodModelCatalog.models(for: .copilotSDK).map(\.id)
    #expect(
      ids.prefix(5) == [
        "gpt-6-sol", "gpt-5.6-luna", "claude-opus-5.5", "claude-sonnet-5", "gemini-3.8-flash",
      ])
    #expect(ids.contains("claude-opus-4.7") && ids.contains("auto"))
    let defaults = ModelTier.allCases.map {
      NodModelCatalog.model(for: $0, engine: .copilotSDK).id
    }
    #expect(defaults == ["gpt-5.6-luna", "gpt-6-sol", "claude-opus-5.5"])
  }
}
