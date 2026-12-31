import Foundation
import GraphcodeKit

/// A model of one provider: the same name from another one is another bill.
struct NodModelChoice: Hashable, Codable, Sendable {
  var engine: NodEngine
  var model: String
}

/// What the model menu is told about the chat, or about the loop that is being made.
struct NodPickerFacts: Equatable {
  var offers: [NodEngineOffer]
  var engine: NodEngine
  /// The catalogue's id where it has one.
  var model: String
  var modelName: String
  /// What the button calls it, where that is not the pick's name.
  var shownName: String?
  /// A level a person picked or saved, which the model may lack.
  var picked: NodEffort?
  /// What the running chat says of its own model, which wins over the list.
  var level: NodEffort?
  var levels: [NodEffort]?
  /// Picked or saved, on the provider in use.
  var pickedContext: NodContext?
  var contextSizes: [Int]?
  var longCostsMore: Bool?
  /// The smallest size that holds the chat as it is.
  var contextNeeds: Int?
  /// The provider whose running chat cannot change its size: its Nod is older.
  var keepsContext: NodEngine?
  var favorites: [NodModelChoice] = []
  var defaults = NodSettings()
  var loopType: LoopType = .sketch
  /// In the form there is no chat yet.
  var isForm = false
  var isSideChat = false
  /// Another machine runs it: nothing is set up or saved for new loops from there.
  var isOnHost = false
  var isWorking = false
  /// Something was said that another provider would be told.
  var hasTurns = false
  /// "This chat has used $0.42", of the provider in use.
  var used: String?
  /// Providers whose plan has nothing left, and when it comes back.
  var usedUp: [NodEngine: Date?] = [:]

  var inUse: NodModelChoice { NodModelChoice(engine: engine, model: model) }
}

/// The open model menu. The tab says what the list and the cost line show, the marked row what
/// the level and the foot are about, and `facts.inUse` where the tick is.
struct NodModelPicker: Equatable {
  enum Tab: Hashable {
    case favorites
    case provider(NodEngine)
    case connect
  }

  struct Row: Equatable, Identifiable {
    var choice: NodModelChoice
    var name: String
    var isInUse: Bool
    var isFavorite: Bool
    var isEnabled: Bool
    /// ⌘1 to ⌘9.
    var number: Int?
    /// Beside the name in Favorites, where the providers are mixed.
    var provider: String?
    /// Not long in the person's list.
    var isNew = false
    /// Switched off for the person's account.
    var isUnavailable = false

    var id: NodModelChoice { choice }

    var words: String {
      let parts: [String?] = [
        name, provider ?? choice.engine.title, isInUse ? "in use" : nil,
        isNew ? "new" : nil, isFavorite ? "favorite" : nil,
        isUnavailable && provider == nil ? NodPickerWords.unavailable : nil,
      ]
      return parts.compactMap(\.self).joined(separator: ", ")
    }
  }

  struct Section: Equatable, Identifiable {
    var engine: NodEngine?
    var title: String?
    var detail = ""
    var rows: [Row]

    var id: String { engine?.rawValue ?? title ?? "" }
  }

  enum Sign: Equatable { case plus, attention, cross }

  enum Levels: Equatable {
    case strip([NodEffort], selected: NodEffort?, hint: String, isEnabled: Bool)
    case words(String)
    /// Nobody has said which there are.
    case unknown
  }

  enum Contexts: Equatable {
    case none
    case one(Int?)
    case strip(NodEngine, [Int], selected: NodContext?, isEnabled: Bool)
  }

  enum Change: Equatable {
    case model(NodModelChoice)
    case level(NodModelChoice, NodEffort)
    case context(NodModelChoice, NodContext)

    var choice: NodModelChoice {
      switch self {
      case .model(let choice), .level(let choice, _), .context(let choice, _): return choice
      }
    }
  }

  struct Foot: Equatable {
    enum Icon: Equatable {
      case chat, clock
    }

    struct NewLoops: Equatable {
      var title: String
      var detail: String
      /// For a line that has no room for `detail`.
      var tightDetail: String?
      var shortDetail: String
      var isDone: Bool
    }

    var icon: Icon?
    var line: String?
    var detail: String?
    var newLoops: NewLoops?
  }

  private(set) var facts: NodPickerFacts
  private(set) var tab: Tab
  private(set) var query = ""
  private(set) var marked: NodModelChoice?
  /// Waits for the person: the chat is too long for it.
  private(set) var tooLong: Change?

  init(facts: NodPickerFacts) {
    self.facts = facts
    tab = .provider(facts.engine)
    mark()
  }

  // MARK: Doing

  /// The list came in or a pick arrived: the mark stays where it can.
  mutating func update(_ facts: NodPickerFacts) {
    self.facts = facts
    if let change = tooLong, !isTooLong(for: change) { tooLong = nil }
    if case .provider(let engine) = tab, !facts.offers.contains(where: { $0.engine == engine }) {
      tab = .provider(facts.engine)
    }
    if let marked, rows.contains(where: { $0.choice == marked && $0.isEnabled }) { return }
    mark()
  }

  mutating func open(_ tab: Tab) {
    tooLong = nil
    query = ""
    self.tab = tab
    mark()
  }

  mutating func search(_ words: String) {
    tooLong = nil
    query = words
    mark()
  }

  mutating func stepTab(_ step: Int) {
    let tabs = tabs
    guard let here = tabs.firstIndex(of: tab), tabs.indices.contains(here + step) else { return }
    open(tabs[here + step])
  }

  mutating func stepMark(_ step: Int) {
    tooLong = nil
    let choices = rows.filter(\.isEnabled).map(\.choice)
    guard !choices.isEmpty else { return }
    let here = marked.flatMap(choices.firstIndex(of:)) ?? (step > 0 ? -1 : choices.count)
    marked = choices[min(max(here + step, 0), choices.count - 1)]
  }

  mutating func mark(_ choice: NodModelChoice) {
    tooLong = nil
    marked = choice
  }

  /// Returns whether `change` has to wait for an answer.
  mutating func asksBefore(_ change: Change) -> Bool {
    guard isTooLong(for: change) else { return false }
    marked = change.choice
    tooLong = change
    return true
  }

  mutating func keep() {
    tooLong = nil
    if rows.contains(where: { $0.choice == facts.inUse }) { marked = facts.inUse }
  }

  private mutating func mark() {
    let choices = rows.filter(\.isEnabled).map(\.choice)
    marked =
      !isSearching && choices.contains(facts.inUse)
      ? facts.inUse
      : choices.first ?? (tab == .favorites && !isSearching ? facts.inUse : nil)
  }

  // MARK: What there is

  var isSearching: Bool { !words.isEmpty }
  private var words: String { query.trimmingCharacters(in: .whitespaces) }

  var tabs: [Tab] {
    [.favorites] + facts.offers.map { .provider($0.engine) } + (facts.isOnHost ? [] : [.connect])
  }

  func offer(of engine: NodEngine) -> NodEngineOffer? {
    facts.offers.first { $0.engine == engine }
  }

  func isReady(_ engine: NodEngine) -> Bool {
    offer(of: engine)?.status == .signedIn && isAllowed(engine)
  }

  /// Some providers need a person at every turn, so they cannot run every kind of loop.
  func isAllowed(_ engine: NodEngine) -> Bool {
    facts.engine == engine
      || facts.defaults.obstacle(
        to: NodPick(engine: engine, model: nil), for: facts.loopType)
        != .needsAPerson
  }

  func isUsedUp(_ engine: NodEngine) -> Bool { facts.usedUp[engine] != nil }

  /// Another provider can only take over between turns, and never in a side chat.
  func isLocked(_ engine: NodEngine) -> Bool {
    engine != facts.engine && (facts.isWorking || facts.isSideChat)
  }

  private func canPick(_ engine: NodEngine) -> Bool {
    isReady(engine) && !isUsedUp(engine) && !isLocked(engine)
  }

  var rows: [Row] { sections.flatMap(\.rows) }

  var sections: [Section] {
    var sections: [Section]
    if isSearching {
      sections = hits
    } else {
      switch tab {
      case .connect: sections = []
      case .favorites:
        sections = [
          Section(rows: facts.favorites.compactMap { row($0, provider: provider(of: $0.engine)) })
        ]
      case .provider(let engine):
        guard isReady(engine), let offer = offer(of: engine) else { return [] }
        sections =
          engine == .copilotSDK
          ? copilot(offer) : [Section(rows: offer.models.map { row($0, of: offer) })]
      }
    }
    var number = 0
    for section in sections.indices {
      for index in sections[section].rows.indices where sections[section].rows[index].isEnabled {
        number += 1
        if number <= 9 { sections[section].rows[index].number = number }
      }
    }
    return sections.filter { !$0.rows.isEmpty }
  }

  private func row(_ choice: NodModelChoice, provider: String? = nil) -> Row? {
    guard let offer = offer(of: choice.engine) else { return nil }
    if let model = offer.models.first(where: { $0.id == choice.model }) {
      return row(model, of: offer, provider: provider)
    }
    guard let model = offer.unavailable.first(where: { $0.id == choice.model }) else { return nil }
    var row = unavailable(model, of: offer)
    row.isFavorite = facts.favorites.contains(choice)
    row.provider = "\(offer.title), switched off for your account"
    return row
  }

  private func unavailable(_ model: NodModel, of offer: NodEngineOffer) -> Row {
    let choice = NodModelChoice(engine: offer.engine, model: model.id)
    return Row(
      choice: choice, name: model.displayName, isInUse: choice == facts.inUse, isFavorite: false,
      isEnabled: false, isUnavailable: true)
  }

  private func unavailable(_ models: [NodModel], of offer: NodEngineOffer) -> Section {
    Section(
      title: "Not available", detail: NodPickerWords.unavailable,
      rows: models.map { unavailable($0, of: offer) })
  }

  private func row(_ model: NodModel, of offer: NodEngineOffer, provider: String? = nil) -> Row {
    let choice = NodModelChoice(engine: offer.engine, model: model.id)
    return Row(
      choice: choice, name: model.displayName, isInUse: choice == facts.inUse,
      isFavorite: facts.favorites.contains(choice), isEnabled: canPick(choice.engine),
      provider: provider, isNew: offer.newModels.contains(model.id))
  }

  private func copilot(_ offer: NodEngineOffer) -> [Section] {
    var models = offer.models.filter { isShown($0, in: offer) }
    // The chat goes on with its model when the account no longer has it.
    if offer.engine == facts.engine, !facts.model.isEmpty,
      !(models + offer.unavailable).contains(where: { $0.id == facts.model })
    {
      models.append(NodModelCatalog.copilotModel(id: facts.model))
    }
    let menu = NodCopilotMenu(models)
    func rows(_ models: [NodModel]) -> [Row] { models.map { row($0, of: offer) } }
    let off = NodCopilotMenu(offer.unavailable)
    let unavailable = unavailable(off.newest + off.older, of: offer)
    guard !menu.newest.isEmpty, !menu.older.isEmpty else {
      return [Section(rows: rows(menu.auto + menu.newest + menu.older)), unavailable]
    }
    return [
      Section(rows: rows(menu.auto)), Section(title: "Newest", rows: rows(menu.newest)),
      Section(title: "Older", rows: rows(menu.older)), unavailable,
    ]
  }

  /// Nod runs Auto by itself, so it needs no place in the person's list.
  private func isShown(_ model: NodModel, in offer: NodEngineOffer) -> Bool {
    guard let account = offer.account, model.id != "auto" else { return true }
    return account.contains(model.id)
      || NodModelChoice(engine: offer.engine, model: model.id) == facts.inUse
  }

  /// In Favorites a row that cannot be picked says why.
  private func provider(of engine: NodEngine) -> String {
    guard let offer = offer(of: engine), sign(of: engine) != nil else { return engine.title }
    return "\(engine.title), \(NodPickerWords.state(of: offer, in: self))"
  }

  /// The provider in use first, then the others that are ready.
  private var hits: [Section] {
    let engines = facts.offers.map(\.engine).filter { isReady($0) }
    return ([facts.engine].filter(engines.contains) + engines.filter { $0 != facts.engine })
      .map { engine in
        let offer = offer(of: engine)
        let models = (offer?.models ?? []).filter { model in
          offer.map { isShown(model, in: $0) } ?? false
        }
        return Section(
          engine: engine,
          rows: found(in: models)
            .compactMap { row(NodModelChoice(engine: engine, model: $0.id)) })
      }
      + engines.compactMap(offer(of:)).map { unavailable(found(in: $0.unavailable), of: $0) }
  }

  private func found(in models: [NodModel]) -> [NodModel] {
    models.enumerated()
      .compactMap { index, model in
        Self.rank(model, words).map { (rank: $0, index: index, model: model) }
      }
      .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
      .map(\.model)
  }

  /// Smaller is better; `nil` is no match.
  static func rank(_ model: NodModel, _ words: String) -> Int? {
    let name = model.displayName.lowercased()
    let query = words.lowercased()
    if name == query { return 0 }
    if name.hasPrefix(query) { return 1 }
    if name.contains(" " + query) { return 2 }
    if name.contains(query) { return 3 }
    let parts = query.split(separator: " ")
    let isAll = parts.allSatisfy { name.contains($0) || model.id.lowercased().contains($0) }
    return isAll ? 4 : nil
  }

  func sign(of engine: NodEngine) -> Sign? {
    if !isAllowed(engine) { return .cross }
    if isUsedUp(engine) { return .attention }
    switch offer(of: engine)?.status {
    case .signedIn, .loading, nil: return nil
    case .notSignedIn, .notInstalled: return .plus
    case .tooOld, .tooNew, .unusable, .failed: return .attention
    }
  }
}

extension NodModelPicker {
  // MARK: The marked model

  private func model(_ choice: NodModelChoice) -> NodModel? {
    offer(of: choice.engine)?.models.first { $0.id == choice.model }
  }

  /// The levels a model has, `nil` when nobody has said.
  func levels(of choice: NodModelChoice) -> [NodEffort]? {
    if choice == facts.inUse, let levels = facts.levels { return levels }
    // Whichever model the provider picks, a level would pin it.
    if ["auto", "default"].contains(choice.model) { return nil }
    return model(choice)?.levels
  }

  func level(of choice: NodModelChoice) -> NodEffort? {
    guard let levels = levels(of: choice), !levels.isEmpty else { return nil }
    if choice == facts.inUse, let level = facts.level { return level }
    guard let picked = facts.picked else {
      return model(choice)?.defaultLevel.flatMap { levels.contains($0) ? $0 : nil }
    }
    return picked.nearest(in: levels)
  }

  var levels: Levels {
    guard let marked else { return lockedLevels }
    guard let levels = levels(of: marked) else { return .unknown }
    guard !levels.isEmpty else {
      return .words(NodPickerWords.noLevel(name(of: marked), comingBack: comingBack(marked)))
    }
    let level = level(of: marked)
    return .strip(
      levels, selected: level, hint: NodPickerWords.hint(level, had: facts.picked, in: levels),
      isEnabled: true)
  }

  /// What the list would offer if it could be picked from.
  private var lockedLevels: Levels {
    guard case .provider(let engine) = tab, !isSearching, let shown = rows.first else {
      return .words(NodPickerWords.pickAModel)
    }
    if engine == facts.engine, let levels = levels(of: facts.inUse), !levels.isEmpty {
      let level = level(of: facts.inUse)
      return .strip(levels, selected: level, hint: level?.detail ?? "", isEnabled: false)
    }
    let known = rows.lazy.compactMap { levels(of: $0.choice) }.first { !$0.isEmpty }
    guard let known, shown.choice.engine == engine else {
      return .words(NodPickerWords.pickAModel)
    }
    return .strip(known, selected: nil, hint: "", isEnabled: false)
  }

  // MARK: How much it holds

  func contextSizes(of choice: NodModelChoice) -> [Int]? {
    if choice == facts.inUse, let sizes = facts.contextSizes { return sizes }
    return model(choice)?.contextSizes
  }

  /// `nil` when there is nothing to choose.
  func context(of choice: NodModelChoice) -> NodContext? {
    guard facts.keepsContext != choice.engine, contextSizes(of: choice)?.count == 2 else {
      return nil
    }
    // Long can cost more elsewhere, so a pick stays with its provider, and with its model there.
    var picked = choice.engine == facts.engine ? facts.pickedContext : nil
    if choice != facts.inUse, picked == .long, longCostsMore(choice) { picked = nil }
    return picked ?? usualContext(of: choice)
  }

  func longCostsMore(_ choice: NodModelChoice) -> Bool {
    (choice == facts.inUse ? facts.longCostsMore : nil) ?? model(choice)?.longCostsMore ?? false
  }

  private func usualContext(of choice: NodModelChoice) -> NodContext? {
    longCostsMore(choice) ? .short : choice.engine.usualContext
  }

  /// `nil` when it is the usual size.
  func unusualContext(of choice: NodModelChoice) -> NodContext? {
    context(of: choice).flatMap { $0 == usualContext(of: choice) ? nil : $0 }
  }

  private func hasContexts(_ engine: NodEngine) -> Bool {
    guard facts.keepsContext != engine, engine.usualContext != nil else { return false }
    if engine == facts.engine, facts.contextSizes?.count == 2 { return true }
    guard let offer = offer(of: engine) else { return false }
    return offer.models.contains { $0.contextSizes?.count == 2 && isShown($0, in: offer) }
  }

  var contexts: Contexts {
    if let marked {
      guard hasContexts(marked.engine) else { return .none }
      let sizes = contextSizes(of: marked)
      guard let sizes, sizes.count == 2 else { return .one(sizes?.first) }
      return .strip(marked.engine, sizes, selected: context(of: marked), isEnabled: true)
    }
    guard case .provider(let engine) = tab, !isSearching, !rows.isEmpty, hasContexts(engine) else {
      return .none
    }
    if engine == facts.engine, let selected = context(of: facts.inUse),
      let sizes = contextSizes(of: facts.inUse)
    {
      return .strip(engine, sizes, selected: selected, isEnabled: false)
    }
    let known = rows.lazy.compactMap { contextSizes(of: $0.choice) }.first { $0.count == 2 }
    return known.map { .strip(engine, $0, selected: nil, isEnabled: false) } ?? .none
  }

  private func size(of choice: NodModelChoice, _ context: NodContext?) -> Int? {
    guard let sizes = contextSizes(of: choice) else { return nil }
    return context == .long ? sizes.last : sizes.first
  }

  /// Another provider is told what was said anew, and that always fits.
  private func isTooLong(for change: Change) -> Bool {
    guard let needs = facts.contextNeeds, change.choice.engine == facts.engine else { return false }
    var context = context(of: change.choice)
    if case .context(_, let picked) = change { context = picked }
    guard let after = size(of: change.choice, context), after < needs else { return false }
    return size(of: facts.inUse, self.context(of: facts.inUse)).map { after < $0 } ?? true
  }

  private func comingBack(_ choice: NodModelChoice) -> NodEffort? {
    facts.picked ?? offer(of: choice.engine)?.models.lazy.compactMap(\.defaultLevel).first
  }

  func name(of choice: NodModelChoice) -> String {
    choice == facts.inUse ? facts.modelName : model(choice)?.displayName ?? choice.model
  }

  /// "Sonnet, Medium", and the size when it is not the usual one.
  func title(of choice: NodModelChoice, isNarrow: Bool = false) -> String {
    let context = unusualContext(of: choice)
    let name = NodModelButton.shown(name(of: choice), on: choice.engine, isCompact: isNarrow)
    return [name, level(of: choice)?.title, context?.title].compactMap(\.self)
      .joined(separator: ", ")
  }

  var foot: Foot {
    let stillUses = Foot(
      line: NodPickerWords.stillUses(
        [facts.shownName ?? facts.modelName, level(of: facts.inUse)?.title]
          .compactMap(\.self).joined(separator: ", "), from: facts.engine, isForm: facts.isForm))
    guard let marked else {
      guard case .provider(let engine) = tab, !isSearching else { return stillUses }
      if isReady(engine), !isUsedUp(engine), isLocked(engine) { return locked(engine) }
      return engine == facts.engine && !rows.isEmpty ? Foot() : stillUses
    }
    if facts.isSideChat { return Foot() }
    var foot = Foot(newLoops: newLoops(marked))
    if marked.engine != facts.engine, facts.hasTurns {
      foot.icon = .chat
      foot.line = NodPickerWords.changing(to: marked.engine)
    }
    return foot
  }

  private func locked(_ engine: NodEngine) -> Foot {
    if facts.isSideChat {
      return Foot(icon: .chat, line: "A side chat keeps the provider of its main chat.")
    }
    let provider = facts.engine.title
    return Foot(
      icon: .clock,
      line: "Nod is working with \(provider). You can change the provider when it stops.",
      detail: "You can still change to another \(provider) model now.")
  }

  private func newLoops(_ choice: NodModelChoice) -> Foot.NewLoops? {
    guard !facts.isOnHost, offer(of: choice.engine)?.status == .signedIn, model(choice) != nil
    else { return nil }
    let isDone = facts.defaults.isDefault(
      choice.model, level: level(of: choice), picked: facts.picked,
      context: context(of: choice), usualContext: usualContext(of: choice), on: choice.engine,
      for: facts.loopType)
    let kind = NodPickerWords.loops(facts.loopType)
    return Foot.NewLoops(
      title: isDone ? "Used for new \(kind)" : "Use for new \(kind)",
      detail: isDone
        ? "They start with \(title(of: choice))."
        : "Makes new \(kind) start with \(title(of: choice)).",
      tightDetail: isDone ? nil : "New \(kind) start with \(title(of: choice)).",
      shortDetail: "With \(title(of: choice, isNarrow: true)).",
      isDone: isDone)
  }
}
