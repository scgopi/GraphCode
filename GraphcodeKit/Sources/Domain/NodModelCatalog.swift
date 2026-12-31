import Foundation

/// The models Nod offers on each engine, and which one a loop gets when nobody picked.
///
/// Settings › Agents › Nod and the new-loop agent menu both read this, and so does the
/// launch path, so a loop never starts on a model the menu would not have offered. A
/// stored choice that is not in the list right now is kept, and the engine's default for that
/// loop type is used meanwhile rather than passing it through to fail at launch.
public struct NodModel: Equatable, Hashable, Sendable, Identifiable {
  public enum Family: String, Sendable {
    case claude
    case gpt
    case gemini
    case other
  }

  /// The id the engine takes: an alias on the Claude Agent SDK, which keeps resolving to
  /// the current model in its class, and a versioned id on the Copilot SDK.
  public var id: String
  public var displayName: String
  public var family: Family
  public var tier: ModelTier
  /// Empty when it has none, `nil` when nobody has said.
  public var levels: [NodEffort]?
  /// What it thinks on while nobody picked a level.
  public var defaultLevel: NodEffort?
  /// How much it holds, in tokens: Short and Long, or its one size. `nil` when nobody has said.
  public var contextSizes: [Int]?
  /// Long requests have a higher price for each token.
  public var longCostsMore = false
  /// Where Copilot itself puts it, when it says so. `tier` is a guess from the name.
  public var category: ModelTier?

  public init(
    id: String, displayName: String, family: Family, tier: ModelTier, levels: [NodEffort]? = nil,
    defaultLevel: NodEffort? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.family = family
    self.tier = tier
    self.levels = levels
    self.defaultLevel = defaultLevel
  }

  /// The level this model runs on for somebody who picked `picked`, or nothing.
  public func level(for picked: NodEffort?) -> NodEffort? {
    guard let picked else { return defaultLevel }
    return picked.nearest(in: levels ?? [])
  }

  /// `nil` when there is nothing to choose.
  public func context(for picked: NodContext?, on engine: NodEngine) -> NodContext? {
    contextSizes?.count == NodContext.allCases.count ? picked ?? usualContext(on: engine) : nil
  }

  public func usualContext(on engine: NodEngine) -> NodContext? {
    longCostsMore ? .short : engine.usualContext
  }

  /// What is left here of a size picked on another model: Long never comes along to a higher price.
  public func comesAlong(_ context: NodContext?) -> NodContext? {
    longCostsMore && context == .long ? nil : context
  }
}

extension NodModel {
  fileprivate func withLevels(from listed: [NodModel]) -> NodModel {
    guard let found = listed.first(where: { $0.id == id }) else { return self }
    var model = self
    model.levels = found.levels
    model.defaultLevel = found.defaultLevel
    model.contextSizes = found.contextSizes
    model.longCostsMore = found.longCostsMore
    model.category = found.category
    return model
  }
}

public enum NodModelCatalog {
  public static func models(for engine: NodEngine) -> [NodModel] {
    switch engine {
    case .claudeAgentSDK:
      return [
        NodModel(id: "opus", displayName: "Opus", family: .claude, tier: .capable),
        NodModel(id: "sonnet", displayName: "Sonnet", family: .claude, tier: .standard),
        NodModel(id: "haiku", displayName: "Haiku", family: .claude, tier: .fast),
      ].map { $0.withLevels(from: discoveredClaudeModels) }
    case .copilotSDK:
      let unavailable = Set(unavailableCopilotModels.map(\.id))
      return allCopilotModels.filter { !unavailable.contains($0.id) }
    case .codex, .openCode, .antigravity:
      return [ownChoice(of: engine)] + (discoveredProgramModels[engine] ?? [])
    }
  }

  /// Also those the account on this Mac cannot use, which another machine's may.
  public static var allCopilotModels: [NodModel] {
    let builtIn = copilotModels.map { $0.withLevels(from: discoveredCopilotModels) }
    return builtIn
      + discoveredCopilotModels.filter { model in !builtIn.contains { $0.id == model.id } }
  }

  /// Leaves the model to the installed program's own settings. The runtime calls this
  /// "default" too.
  public static func ownChoice(of engine: NodEngine) -> NodModel {
    NodModel(
      id: "default", displayName: "\(engine.displayName)'s own choice", family: .other,
      tier: .standard)
  }

  /// What each installed program offered when it was last asked (`graphcode-nod --engines`).
  public static var discoveredProgramModels: [NodEngine: [NodModel]] {
    get { discovered.lock.withLock { discovered.ofPrograms } }
    set { discovered.change { $0.ofPrograms = newValue } }
  }

  /// `graphcoded` reads the lists again at each launch, and launches run side by side.
  private final class Discovered: @unchecked Sendable {
    let lock = NSLock()
    var ofPrograms: [NodEngine: [NodModel]] = [:]
    var ofCopilot: [NodModel] = []
    var unavailable: [NodModel] = []
    var ofClaude: [NodModel] = []
    /// By engine and id, until a list changes.
    var answering: [String: NodModel] = [:]
    var version = 0
    var namesWorkedOut = 0

    func change(_ body: (Discovered) -> Void) {
      lock.withLock {
        body(self)
        answering = [:]
        version += 1
      }
    }
  }

  private static let discovered = Discovered()

  /// Whether the engine's own switch is on. Domain cannot see the support directory, so each
  /// process installs the real answer at startup (`NodRuntimeLocator.installAvailability`).
  nonisolated(unsafe) public static var isOn: @Sendable (NodEngine) -> Bool = {
    !$0.isInstalledProgram
  }

  /// Read off `copilot help config` at 1.0.89. The first model of each tier is that tier's
  /// default, so the order of the first five matters; the rest follow the CLI's order.
  static let copilotModels: [NodModel] =
    [
      "gpt-6-sol", "gpt-5.6-luna", "claude-opus-5.5", "claude-sonnet-5", "gemini-3.8-flash",
      "claude-fable-5.1", "claude-fable-5", "claude-opus-5", "claude-opus-4.8",
      "claude-opus-4.8-fast", "claude-opus-4.7", "claude-sonnet-4.6", "claude-haiku-4.5",
      "gpt-6-luna", "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.5", "gpt-5.4",
      "gpt-5.4-mini", "gpt-5.3-codex", "gpt-5-mini", "mai-code-1.1-flash", "gemini-3.7-flash",
      "gemini-3.6-flash", "gemini-3.5-flash", "grok-4.5", "kimi-k3", "kimi-k2.7-code", "auto",
    ].map { copilotModel(id: $0) }

  /// Models the Copilot SDK reported for the signed-in account (`graphcode-nod
  /// --list-models`) that the built-in list lacks. Empty until the app has asked.
  public static var discoveredCopilotModels: [NodModel] {
    get { discovered.lock.withLock { discovered.ofCopilot } }
    set { discovered.change { $0.ofCopilot = newValue } }
  }

  /// Models Copilot named and the account's policy has switched off.
  public static var unavailableCopilotModels: [NodModel] {
    get { discovered.lock.withLock { discovered.unavailable } }
    set { discovered.change { $0.unavailable = newValue } }
  }

  /// The ids in an account's list, or `nil` when it says nothing: for some accounts Copilot names
  /// only Auto, whatever they can use.
  public static func account(
    _ models: [NodModel], switchedOff: [NodModel] = []
  ) -> Set<String>? {
    models.contains { $0.id != "auto" } || !switchedOff.isEmpty ? Set(models.map(\.id)) : nil
  }

  public static let onlyAutoNote =
    "Copilot lists only Auto for your account. It may not have the other models."

  /// Copilot answered, and named nothing but Auto.
  public static var copilotListsOnlyAuto: Bool {
    !discoveredCopilotModels.isEmpty
      && account(discoveredCopilotModels, switchedOff: unavailableCopilotModels) == nil
  }

  /// Models Claude Code reported, which only add levels to the built-in ones.
  public static var discoveredClaudeModels: [NodModel] {
    get { discovered.lock.withLock { discovered.ofClaude } }
    set { discovered.change { $0.ofClaude = newValue } }
  }

  /// A model as the runtime lists it.
  public struct Listed: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var levels: [String]?
    public var defaultLevel: String?
    public var contextSizes: [Int]?
    public var longCostsMore: Bool?
    public var category: String?

    public var model: NodModel {
      var model = NodModelCatalog.copilotModel(id: id, name: name)
      model.levels = levels?.compactMap(NodEffort.init)
      model.defaultLevel = defaultLevel.flatMap(NodEffort.init)
      model.contextSizes = contextSizes
      model.longCostsMore = longCostsMore ?? false
      model.category = category.flatMap {
        ["powerful": .capable, "versatile": .standard, "lightweight": .fast][$0]
      }
      return model
    }
  }

  /// What `graphcode-nod --list-models` printed, each model once.
  public static func listedModels(from data: Data) -> [NodModel] {
    struct Listing: Decodable { var models: [Listed]? }
    return models(of: (try? JSONDecoder().decode(Listing.self, from: data))?.models ?? [])
  }

  /// Takes up what `graphcode-nod --list-models` printed for Copilot, unless it names no model.
  @discardableResult
  public static func takeUpCopilotModels(from data: Data) -> [NodModel] {
    let models = listedModels(from: data)
    if !models.isEmpty {
      discoveredCopilotModels = models
      unavailableCopilotModels = unavailableModels(from: data)
    }
    return models
  }

  /// Those `graphcode-nod --list-models` named apart. Nod runs Auto by itself.
  static func unavailableModels(from data: Data) -> [NodModel] {
    struct Listing: Decodable { var unavailable: [Listed]? }
    return models(of: (try? JSONDecoder().decode(Listing.self, from: data))?.unavailable ?? [])
      .filter { $0.id != "auto" }
  }

  /// What `graphcode-nod --engines` printed, or `nil` when that is not what `data` is.
  public static func programModels(from data: Data) -> [NodEngine: [NodModel]]? {
    struct Program: Decodable {
      var engine: String
      var models: [Listed]
    }
    struct Listing: Decodable { var engines: [Program] }
    guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return nil }
    return Dictionary(
      listing.engines.compactMap { program in
        NodEngine(rawValue: program.engine).map { ($0, models(of: program.models)) }
      },
      uniquingKeysWith: { $1 })
  }

  public static func models(of listed: [Listed]) -> [NodModel] {
    var seen = Set<String>()
    return listed.filter { seen.insert($0.id).inserted }.map(\.model)
  }

  /// A Copilot model from its id alone: the SDK's list and the CLI's both give ids, and the
  /// tier is what a loop type's default needs.
  public static func copilotModel(id: String, name: String? = nil) -> NodModel {
    let family: NodModel.Family =
      id.hasPrefix("claude")
      ? .claude
      : id.hasPrefix("gpt")
        ? .gpt
        : id.hasPrefix("gemini") ? .gemini : .other
    let tier: ModelTier =
      ["haiku", "mini", "flash", "luna", "fast"].contains { id.contains($0) }
      ? .fast
      : ["opus", "fable"].contains { id.contains($0) } ? .capable : .standard
    return NodModel(
      id: id, displayName: name ?? copilotDisplayName(id), family: family, tier: tier)
  }

  /// `claude-sonnet-5` → "Claude Sonnet 5", `gpt-6-sol` → "GPT-6 Sol".
  static func copilotDisplayName(_ id: String) -> String {
    if id == "auto" { return "Auto" }
    var words = id.split(separator: "-").map(String.init)
    if words.first == "gpt", words.count > 1 { words[0...1] = ["GPT-\(words[1])"] }
    return words.map { word in
      ["mai"].contains(word) ? word.uppercased() : word.prefix(1).uppercased() + word.dropFirst()
    }.joined(separator: " ")
  }

  /// "Opus · Sonnet · Haiku" or "GPT · Claude · Gemini", the line under each engine card.
  public static func familySummary(for engine: NodEngine) -> String {
    switch engine {
    case .claudeAgentSDK:
      return models(for: engine).map(\.displayName).joined(separator: " · ")
    case .copilotSDK:
      return "GPT · Claude · Gemini"
    case .codex:
      return "GPT"
    case .openCode:
      return "Models of many providers"
    case .antigravity:
      return "Gemini"
    }
  }

  public static func model(id: String, engine: NodEngine) -> NodModel? {
    models(for: engine).first { $0.id == id }
  }

  /// An answer may name a model with its date, or Claude's version with a dash.
  private static func plain(_ id: String) -> String {
    let id = id.lowercased().replacing(#/-20\d\d-?\d\d-?\d\d$/#, with: "")
    guard id.hasPrefix("claude") else { return id }
    return id.replacing(#/(\d)-(\d)/#) { "\($0.output.1).\($0.output.2)" }
  }

  /// A model by the id its provider answered with, which no list may have. Two ids of one model
  /// give the same one. Asked with each piece of a streamed answer, so it is kept.
  public static func answering(_ id: String, engine: NodEngine) -> NodModel {
    let key = "\(engine.rawValue) \(id)"
    let (known, version) = discovered.lock.withLock {
      (discovered.answering[key], discovered.version)
    }
    if let known { return known }
    let listed = models(for: engine) + (engine == .copilotSDK ? unavailableCopilotModels : [])
    let wanted = plain(id)
    let found = listed.first { plain($0.id) == wanted } ?? copilotModel(id: wanted)
    discovered.lock.withLock {
      discovered.namesWorkedOut += 1
      if discovered.version == version { discovered.answering[key] = found }
    }
    return found
  }

  static var namesWorkedOut: Int { discovered.lock.withLock { discovered.namesWorkedOut } }

  /// Somebody who names one gets Copilot's own answer, and no other model in its place.
  static func unavailableModel(id: String, engine: NodEngine) -> NodModel? {
    engine == .copilotSDK ? unavailableCopilotModels.first { $0.id == id } : nil
  }

  /// What `pick` means for a loop of this type, also when its model is not offered right now.
  public static func model(of pick: NodPick, for loopType: LoopType = .sketch) -> NodModel {
    let id = pick.model ?? unchosen(on: pick.engine).model(for: loopType)
    return model(id: id, engine: pick.engine) ?? copilotModel(id: id)
  }

  /// The first model of `tier` on `engine`. An installed program may not have one of each,
  /// and then chooses by itself.
  public static func model(for tier: ModelTier, engine: NodEngine) -> NodModel {
    models(for: engine).first { $0.tier == tier } ?? models(for: engine)[0]
  }

  /// What runs when nobody chose, by loop type. The runtime picks "auto" and "default" itself,
  /// so those are shown and not passed on.
  struct Unchosen {
    var main: String
    var goal: String
    var timed: String
    var turn: String
    var composite: String
    var compositeChild: String
    /// `nil` is the model of the chat.
    var goalEvaluator: String?

    static func all(_ model: String) -> Unchosen {
      Unchosen(
        main: model, goal: model, timed: model, turn: model, composite: model,
        compositeChild: model)
    }

    func model(for loopType: LoopType) -> String {
      switch loopType {
      case .sketch: return main
      case .goalBased: return goal
      case .timeBased: return timed
      case .turnBased: return turn
      case .composite: return composite
      }
    }
  }

  static func unchosen(on engine: NodEngine) -> Unchosen {
    switch engine {
    case .claudeAgentSDK:
      return Unchosen(
        main: "sonnet", goal: "sonnet", timed: "sonnet", turn: "sonnet", composite: "sonnet",
        compositeChild: "sonnet", goalEvaluator: "haiku")
    case .copilotSDK: return .all("auto")
    case .codex, .openCode, .antigravity: return .all("default")
    }
  }
}

/// What a new loop starts on, and why. Views and launches both ask `NodSettings.start`.
public struct NodStart: Equatable, Sendable {
  public enum Reason: Equatable, Sendable {
    /// In the new-loop form, or with `--model`.
    case pickedForThisLoop
    case chosen
    /// Chosen, but not offered at the moment.
    case notOffered(String)
    case lastPicked
    /// The engine and model of the chat it was forked from.
    case keptByAFork
    case nobodyChose
    case lastPickUnusable(NodEngine, Obstacle)
    /// Chosen for this type on a provider that is off, or that this loop cannot use.
    case choiceUnusable(NodEngine, Obstacle)
  }

  public enum Obstacle: Equatable, Sendable {
    case off
    case signedOut
    case needsAPerson
    case modelGone
  }

  public var engine: NodEngine
  public var model: NodModel
  public var reason: Reason
  /// Picked or saved by a person. The runtime takes a lower one if the model lacks it.
  public var level: NodEffort?
  /// The same for how much it holds. A model with one size ignores it.
  public var context: NodContext?

  public init(
    engine: NodEngine, model: NodModel, reason: Reason, level: NodEffort? = nil,
    context: NodContext? = nil
  ) {
    self.engine = engine
    self.model = model
    self.reason = reason
    self.level = level
    self.context = context
  }

  /// For `--model`; `nil` leaves it to the engine.
  var argument: String? {
    switch reason {
    case .pickedForThisLoop, .chosen, .keptByAFork: return model.id
    case .lastPicked, .notOffered, .nobodyChose, .lastPickUnusable, .choiceUnusable:
      return ["auto", "default"].contains(model.id) ? nil : model.id
    }
  }
}

extension NodPick {
  fileprivate var withoutModel: NodPick {
    var pick = self
    pick.model = nil
    return pick
  }
}

extension NodSettings {
  /// A model or `tier` picked for this loop wins, then the model chosen for its type, then what was
  /// picked last in a chat, then what runs when nobody chose. A chosen model that is not
  /// offered right now is still a choice, so the last pick does not take its place.
  public func start(
    for loopType: LoopType, tier: ModelTier? = nil, picked: NodPick? = nil,
    isCompositeChild: Bool = false
  ) -> NodStart {
    func unchosen(on engine: NodEngine) -> NodModel {
      let table = NodModelCatalog.unchosen(on: engine)
      let id = isCompositeChild ? table.compositeChild : table.model(for: loopType)
      return NodModelCatalog.model(id: id, engine: engine)
        ?? NodModelCatalog.models(for: engine)[0]
    }
    if let picked, let id = picked.model,
      let model = NodModelCatalog.model(id: id, engine: picked.engine)
        ?? NodModelCatalog.unavailableModel(id: id, engine: picked.engine),
      obstacle(to: picked.withoutModel, for: loopType, isCompositeChild: isCompositeChild) == nil
    {
      return NodStart(
        engine: picked.engine, model: model, reason: .pickedForThisLoop, level: picked.level,
        context: picked.context)
    }
    if !engine.runsWithNobodyThere, isCompositeChild || loopType == .timeBased {
      return withNobodyThere.start(for: loopType, tier: tier, isCompositeChild: isCompositeChild)
    }
    let chosen =
      isCompositeChild
      ? compositeChildModel.map { NodPick(engine: engine, model: $0) } : saved(for: loopType)
    var start = NodStart(engine: engine, model: unchosen(on: engine), reason: .nobodyChose)
    if let chosen, let id = chosen.model {
      // The default provider was never checked here; its chat says itself what is the matter.
      if chosen.engine != engine,
        let obstacle = obstacle(
          to: NodPick(engine: chosen.engine, model: nil), for: loopType,
          isCompositeChild: isCompositeChild)
      {
        start.reason = .choiceUnusable(chosen.engine, obstacle)
      } else {
        let model = NodModelCatalog.model(id: id, engine: chosen.engine)
        start = NodStart(
          engine: chosen.engine, model: model ?? unchosen(on: chosen.engine),
          reason: model == nil ? .notOffered(id) : .chosen, level: chosen.level,
          context: model == nil ? nil : chosen.context)
      }
    } else if let pick = lastPicked {
      if let obstacle = obstacle(to: pick, for: loopType, isCompositeChild: isCompositeChild) {
        start.reason = .lastPickUnusable(pick.engine, obstacle)
      } else {
        start = NodStart(
          engine: pick.engine,
          model: pick.model.flatMap { NodModelCatalog.model(id: $0, engine: pick.engine) }
            ?? unchosen(on: pick.engine),
          reason: .lastPicked, level: pick.level)
      }
    }
    if let tier {
      start.model = NodModelCatalog.model(for: tier, engine: start.engine)
      start.reason = .pickedForThisLoop
      start.level = nil
      start.context = nil
    }
    return start
  }

  public func start(for node: LoopNode) -> NodStart {
    if node.lineage?.kind == .fork, let kept = node.lineage?.startsOn {
      return NodStart(
        engine: kept.engine, model: NodModelCatalog.model(of: kept, for: node.loopType),
        reason: .keptByAFork)
    }
    return start(
      for: node.loopType, tier: node.modelTier, picked: node.nodPick,
      isCompositeChild: node.lineage?.kind == .compositeChild)
  }

  /// The model picked for `node`, when `start` is not on it.
  public func missedPick(of node: LoopNode, startingOn start: NodStart) -> String? {
    guard let model = node.nodPick?.model, start.reason != .keptByAFork,
      node.nodPick?.engine != start.engine || model != start.model.id
    else { return nil }
    return model
  }

  public func obstacle(
    to pick: NodPick, for loopType: LoopType, isCompositeChild: Bool = false
  ) -> NodStart.Obstacle? {
    let unattended = loopType == .timeBased || isCompositeChild
    if !NodModelCatalog.isOn(pick.engine) { return .off }
    if pick.isSignedOut == true { return .signedOut }
    if unattended, !pick.engine.runsWithNobodyThere { return .needsAPerson }
    if let model = pick.model, NodModelCatalog.model(id: model, engine: pick.engine) == nil {
      return .modelGone
    }
    return nil
  }

  /// `nil` is the model of the chat.
  public var resolvedGoalEvaluatorModel: NodModel? {
    (goalEvaluatorModel.flatMap { NodModelCatalog.model(id: $0, engine: engine) })
      ?? recommendedGoalEvaluatorModel
  }

  public var recommendedGoalEvaluatorModel: NodModel? {
    NodModelCatalog.unchosen(on: engine).goalEvaluator
      .flatMap { NodModelCatalog.model(id: $0, engine: engine) }
  }

  /// Whether loops of this type start on just this. A choice without a level means the model's
  /// own default, so it is the same as a chat on which nobody `picked` one.
  public func isDefault(
    _ model: String, level: NodEffort? = nil, picked: NodEffort? = nil,
    context: NodContext? = nil, usualContext: NodContext? = nil, on engine: NodEngine,
    for loopType: LoopType
  ) -> Bool {
    guard let saved = saved(for: loopType), saved.engine == engine, saved.model == model else {
      return false
    }
    if let context, context != saved.context ?? usualContext ?? engine.usualContext { return false }
    return saved.level.map { $0 == level } ?? (picked == nil)
  }

  /// Adds a shell pattern, trimmed, ignoring blanks and duplicates. Returns whether the
  /// list changed.
  @discardableResult
  public mutating func addAllowlistPattern(_ pattern: String, project: String? = nil) -> Bool {
    let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !shellAllowlist.contains(trimmed) else { return false }
    guard let project else {
      shellAllowlist.append(trimmed)
      return true
    }
    guard projectAllowlists[project]?.contains(trimmed) != true else { return false }
    projectAllowlists[project, default: []].append(trimmed)
    return true
  }

  public mutating func removeAllowlistPattern(_ pattern: String, project: String? = nil) {
    guard let project else {
      shellAllowlist.removeAll { $0 == pattern }
      return
    }
    projectAllowlists[project]?.removeAll { $0 == pattern }
    if projectAllowlists[project]?.isEmpty == true { projectAllowlists[project] = nil }
  }

  public mutating func setTokenCap(_ tokens: Int) {
    tokenCap = max(tokens, 0)
  }

  /// A negative or non-finite cap is stored as no cap rather than as a value the runtime
  /// would have to second-guess.
  public mutating func setSpendCap(_ dollars: Double) {
    spendCapUSD = dollars.isFinite && dollars > 0 ? (dollars * 100).rounded() / 100 : 0
  }
}
