/// The models one provider starts new loops on. What is missing was not chosen.
public struct NodModelChoices: Equatable, Sendable {
  /// Keyed by `LoopType.rawValue`.
  public var byLoopType: [String: String] = [:]
  public var compositeChild: String?
  public var goalEvaluator: String?

  public init() {}

  var isEmpty: Bool { byLoopType.isEmpty && compositeChild == nil && goalEvaluator == nil }
}

/// What a person picked last in a chat. Without a model, the provider's own default counts.
public struct NodPick: Codable, Hashable, Sendable {
  public var engine: NodEngine
  public var model: String?
  public var level: NodEffort?
  /// Missing means the usual size of the model.
  public var context: NodContext?
  /// Written by the app, which alone can look for a sign-in.
  public var isSignedOut: Bool?

  public init(
    engine: NodEngine, model: String?, level: NodEffort? = nil, context: NodContext? = nil
  ) {
    self.engine = engine
    self.model = model
    self.level = level
    self.context = context
  }

  /// A level only a newer build knows costs the level and not the pick, which also sits in graphs.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    engine = try container.decode(NodEngine.self, forKey: .engine)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    level = (try? container.decodeIfPresent(String.self, forKey: .level)).flatMap(NodEffort.init)
    context = (try? container.decodeIfPresent(String.self, forKey: .context))
      .flatMap(NodContext.init)
    isSignedOut = try container.decodeIfPresent(Bool.self, forKey: .isSignedOut)
  }
}

/// Settings › Agents › Nod. The runtime reads the same values from the settings file, so
/// the app and `graphcode-nod` never disagree about what Nod may do.
///
/// Credentials are not here. They live in the macOS Keychain under
/// `keychainService`, never in `~/.graphcode`.
public struct NodSettings: Codable, Equatable, Sendable {
  public static let keychainService = "app.graphcode.nod"

  public enum Ask: String, Codable, CaseIterable, Sendable {
    case always
    case ask
    case never
  }

  public enum EditPolicy: String, Codable, CaseIterable, Sendable {
    /// Hunks are staged and land on disk only when accepted.
    case reviewHunks
    /// Hunks arrive already accepted and stay reviewable until the turn ends.
    case auto
  }

  public enum MessagePolicy: String, Codable, CaseIterable, Sendable {
    case draftForMe
    case send
    case never
  }

  public var engine: NodEngine {
    didSet {
      unrecognizedEngine = nil
      if !engine.isInstalledProgram { olderEngine = engine }
      if !engine.answersOnlyInChats { loopEngine = engine }
    }
  }
  /// What a release without `engine` runs instead.
  private var olderEngine: NodEngine
  /// What answers questions nobody typed while `engine` answers only in chats. Older
  /// releases also run every loop but a Main chat on it, so the key keeps its name.
  private var loopEngine: NodEngine
  /// An engine only a newer build has, kept so that saving here doesn't lose the choice.
  /// Releases up to 0.1.93 reset every setting on an unknown `engine`, so a new engine is
  /// written under this key, with `engine` left at one they know.
  public private(set) var unrecognizedEngine: String?
  /// Keyed by `NodEngine.rawValue`, so what a newer build stored for an engine unknown here
  /// survives a save.
  private var choicesByEngine: [String: NodModelChoices] = [:]
  /// "Use for new chats", by `LoopType.rawValue`, as it is stored: `codex max gpt-6-sol`.
  private var savedStarts: [String: String] = [:]
  /// The size saved with it, `copilot long gpt-6-sol`. It counts only for that model.
  private var savedContexts: [String: String] = [:]
  /// Starts the loops nobody chose a model for (`start(for:)`).
  public private(set) var lastPicked: NodPick?
  public var shell: Ask
  public var network: Ask
  public var editsInWorktree: EditPolicy
  public var editsOutsideWorktree: Ask
  public var messagesOtherLoops: MessagePolicy
  /// Shell patterns that run without asking, e.g. `swift test *`.
  public var shellAllowlist: [String]
  /// The same, for one project only, by the project's path.
  public var projectAllowlists: [String: [String]]
  /// Per-run cap for unattended loops (timed and composite children), in dollars; 0, the
  /// default, is no cap. Copilot reports premium requests instead and is capped by its plan.
  public var spendCapUSD: Double
  /// Tokens per run for engines that report no dollars; 0, the default, is no limit.
  public var tokenCap: Int
  /// MCP servers from the project's `.mcp.json` switched off for Nod, by name. The
  /// built-in graphcode server is always on and never listed here.
  public var disabledMCPServers: [String]
  /// Which instruction files go along with a chat, by `NodInstructionSource.rawValue`: `off`
  /// where the person switched one off.
  public internal(set) var instructions: [String: String] = [:]

  private enum CodingKeys: String, CodingKey {
    case engine, modelsByLoopType, compositeChildModel, goalEvaluatorModel, shell, network
    case editsInWorktree, editsOutsideWorktree, messagesOtherLoops, shellAllowlist
    case projectAllowlists
    case spendCapUSD, tokenCap, disabledMCPServers
    case engineID, loopEngineID, lastPicked
    /// Written since sending is the default. Without it a `draftForMe` is the old default,
    /// which nobody chose.
    case messagesSendByDefault
  }

  private static let startKey = "start"
  private static let instructionsKey = "instructions"
  private static let contextKey = "context"
  private static let compositeChildKey = "compositeChild"
  private static let goalEvaluatorKey = "goalEvaluator"

  public init(
    engine: NodEngine = .claudeAgentSDK,
    modelsByLoopType: [String: String] = [:],
    compositeChildModel: String? = nil,
    goalEvaluatorModel: String? = nil,
    shell: Ask = .ask,
    network: Ask = .ask,
    editsInWorktree: EditPolicy = .auto,
    editsOutsideWorktree: Ask = .never,
    messagesOtherLoops: MessagePolicy = .send,
    shellAllowlist: [String] = [],
    projectAllowlists: [String: [String]] = [:],
    spendCapUSD: Double = 0,
    tokenCap: Int = 0,
    disabledMCPServers: [String] = []
  ) {
    self.engine = engine
    self.olderEngine = engine.isInstalledProgram ? .claudeAgentSDK : engine
    self.loopEngine = engine.answersOnlyInChats ? .claudeAgentSDK : engine
    self.shell = shell
    self.network = network
    self.editsInWorktree = editsInWorktree
    self.editsOutsideWorktree = editsOutsideWorktree
    self.messagesOtherLoops = messagesOtherLoops
    self.shellAllowlist = shellAllowlist
    self.projectAllowlists = projectAllowlists
    self.spendCapUSD = spendCapUSD
    self.tokenCap = tokenCap
    self.disabledMCPServers = disabledMCPServers
    self.modelsByLoopType = modelsByLoopType
    self.compositeChildModel = compositeChildModel
    self.goalEvaluatorModel = goalEvaluatorModel
  }

  public init(from decoder: Decoder) throws {
    let defaults = NodSettings()
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // A value this build can't read costs only itself: thrown, it would take every other
    // setting in the file with it.
    func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
      (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
    let named = [CodingKeys.engineID, .engine].compactMap {
      try? container.decodeIfPresent(String.self, forKey: $0)
    }
    engine = named.lazy.compactMap(NodEngine.init(rawValue:)).first ?? defaults.engine
    olderEngine =
      named.lazy.compactMap(NodEngine.init(rawValue:)).first { !$0.isInstalledProgram }
      ?? defaults.engine
    let loopEngineID = value(.loopEngineID, "")
    loopEngine =
      engine.answersOnlyInChats
      ? NodEngine(rawValue: loopEngineID).flatMap { $0.answersOnlyInChats ? nil : $0 }
        ?? olderEngine
      : engine
    unrecognizedEngine = named.first.flatMap { NodEngine(rawValue: $0) == nil ? $0 : nil }
    lastPicked = value(.lastPicked, nil)
    shell = value(.shell, defaults.shell)
    network = value(.network, defaults.network)
    // A policy from a newer build may be stricter than any here, so it reads as the strict one.
    editsInWorktree =
      container.contains(.editsInWorktree)
      ? value(.editsInWorktree, .reviewHunks) : defaults.editsInWorktree
    editsOutsideWorktree = value(.editsOutsideWorktree, defaults.editsOutsideWorktree)
    messagesOtherLoops =
      Self.messagePolicy(
        value(.messagesOtherLoops, nil), isChosen: value(.messagesSendByDefault, false))
      ?? defaults.messagesOtherLoops
    shellAllowlist = value(.shellAllowlist, defaults.shellAllowlist)
    projectAllowlists = value(.projectAllowlists, defaults.projectAllowlists)
    spendCapUSD = value(.spendCapUSD, defaults.spendCapUSD)
    tokenCap = value(.tokenCap, defaults.tokenCap)
    disabledMCPServers = value(.disabledMCPServers, defaults.disabledMCPServers)
    readChoices(
      value(.modelsByLoopType, [:]), compositeChild: value(.compositeChildModel, nil),
      goalEvaluator: value(.goalEvaluatorModel, nil))
  }

  /// `nil` when nobody chose one. `messagePolicy` in NodRuntime/src/settings.ts does the same.
  private static func messagePolicy(_ stored: String?, isChosen: Bool) -> MessagePolicy? {
    guard let stored, isChosen || stored != MessagePolicy.draftForMe.rawValue else { return nil }
    return MessagePolicy(rawValue: stored) ?? .draftForMe
  }

  /// `modelsByLoopType` also holds the other engines' choices, as `copilot/goalBased`. Releases
  /// up to 0.1.94-beta2 skip such keys and write them back, where they would drop a field of its
  /// own. Those releases change only the plain ones, so these win. `start/goalBased` is one of
  /// `savedStarts`, which releases up to beta4 keep in the same way, and `instructions/claude` one
  /// of `instructions`, which those up to beta10 keep so.
  private mutating func readChoices(
    _ stored: [String: String], compositeChild: String?, goalEvaluator: String?
  ) {
    for (key, model) in stored {
      guard let slash = key.firstIndex(of: "/") else { continue }
      if key[..<slash] == Self.startKey {
        savedStarts[String(key[key.index(after: slash)...])] = model
        continue
      }
      if key[..<slash] == Self.instructionsKey {
        instructions[String(key[key.index(after: slash)...])] = model
        continue
      }
      if key[..<slash] == Self.contextKey {
        savedContexts[String(key[key.index(after: slash)...])] = model
        continue
      }
      var choices = choicesByEngine[String(key[..<slash])] ?? NodModelChoices()
      switch String(key[key.index(after: slash)...]) {
      case Self.compositeChildKey: choices.compositeChild = model
      case Self.goalEvaluatorKey: choices.goalEvaluator = model
      case let loopType: choices.byLoopType[loopType] = model
      }
      choicesByEngine[String(key[..<slash])] = choices
    }
    var older = choices(for: olderEngine)
    older.byLoopType.merge(stored.filter { !$0.key.contains("/") }) { $1 }
    older.compositeChild = compositeChild ?? older.compositeChild
    older.goalEvaluator = goalEvaluator ?? older.goalEvaluator
    setChoices(older, for: olderEngine)
  }

  private var storedModels: [String: String] {
    var stored = choices(for: olderEngine).byLoopType
    for (engine, choices) in choicesByEngine where engine != olderEngine.rawValue {
      for (loopType, model) in choices.byLoopType { stored["\(engine)/\(loopType)"] = model }
      stored["\(engine)/\(Self.compositeChildKey)"] = choices.compositeChild
      stored["\(engine)/\(Self.goalEvaluatorKey)"] = choices.goalEvaluator
    }
    for (source, word) in instructions { stored["\(Self.instructionsKey)/\(source)"] = word }
    for (loopType, start) in savedStarts { stored["\(Self.startKey)/\(loopType)"] = start }
    for (loopType, size) in savedContexts { stored["\(Self.contextKey)/\(loopType)"] = size }
    return stored
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(olderEngine, forKey: .engine)
    try container.encodeIfPresent(
      engine.isInstalledProgram ? engine.rawValue : unrecognizedEngine, forKey: .engineID)
    if engine.answersOnlyInChats { try container.encode(loopEngine, forKey: .loopEngineID) }
    let older = choices(for: olderEngine)
    try container.encode(storedModels, forKey: .modelsByLoopType)
    try container.encodeIfPresent(older.compositeChild, forKey: .compositeChildModel)
    try container.encodeIfPresent(older.goalEvaluator, forKey: .goalEvaluatorModel)
    try container.encodeIfPresent(lastPicked, forKey: .lastPicked)
    try container.encode(shell, forKey: .shell)
    try container.encode(network, forKey: .network)
    try container.encode(editsInWorktree, forKey: .editsInWorktree)
    try container.encode(editsOutsideWorktree, forKey: .editsOutsideWorktree)
    try container.encode(messagesOtherLoops, forKey: .messagesOtherLoops)
    try container.encode(true, forKey: .messagesSendByDefault)
    try container.encode(shellAllowlist, forKey: .shellAllowlist)
    try container.encode(projectAllowlists, forKey: .projectAllowlists)
    try container.encode(spendCapUSD, forKey: .spendCapUSD)
    try container.encode(tokenCap, forKey: .tokenCap)
    try container.encode(disabledMCPServers, forKey: .disabledMCPServers)
  }

  /// Who answers a question nobody typed, such as a title or a commit message: the engine
  /// chosen before, if the chosen one answers only in chats.
  public var forQuestions: NodSettings {
    guard engine.answersOnlyInChats else { return self }
    var settings = self
    settings.engine = loopEngine
    return settings
  }

  /// A timed loop or a composite child asks nobody, so one whose engine may not run there
  /// runs on the last engine chosen that needs nobody.
  public var withNobodyThere: NodSettings {
    guard !engine.runsWithNobodyThere else { return self }
    var settings = self
    settings.engine = olderEngine
    settings.savedStarts = savedStarts.filter {
      savedStart($0.key)?.engine.runsWithNobodyThere == true
    }
    return settings
  }

  /// Whether any new loop would start a program the person installed.
  public var usesInstalledProgram: Bool {
    engine.isInstalledProgram || lastPicked?.engine.isInstalledProgram == true
      || savedStarts.keys.contains { savedStart($0)?.engine.isInstalledProgram == true }
  }

  public func choices(for engine: NodEngine) -> NodModelChoices {
    choicesByEngine[engine.rawValue] ?? NodModelChoices()
  }

  private mutating func setChoices(_ choices: NodModelChoices, for engine: NodEngine) {
    choicesByEngine[engine.rawValue] = choices.isEmpty ? nil : choices
  }

  /// This and the next two are the default engine's.
  public var modelsByLoopType: [String: String] {
    get { choices(for: engine).byLoopType }
    set {
      let before = modelsByLoopType
      change { $0.byLoopType = newValue }
      for loopType in Set(before.keys).union(newValue.keys)
      where before[loopType] != newValue[loopType] {
        let level = savedStart(loopType).flatMap { $0.engine == engine ? $0.level : nil }
        save(newValue[loopType].map { NodPick(engine: engine, model: $0, level: level) }, loopType)
      }
    }
  }
  public var compositeChildModel: String? {
    get { choices(for: engine).compositeChild }
    set { change { $0.compositeChild = newValue } }
  }
  public var goalEvaluatorModel: String? {
    get { choices(for: engine).goalEvaluator }
    set { change { $0.goalEvaluator = newValue } }
  }

  private mutating func change(_ edit: (inout NodModelChoices) -> Void) {
    var choices = choices(for: engine)
    edit(&choices)
    setChoices(choices, for: engine)
  }

  public func model(for loopType: LoopType) -> String? {
    modelsByLoopType[loopType.rawValue]
  }

  private func savedStart(_ loopType: String) -> NodPick? {
    let parts = (savedStarts[loopType] ?? "").split(separator: " ", maxSplits: 2).map(String.init)
    guard parts.count == 3, let engine = NodEngine(rawValue: parts[0]) else { return nil }
    return NodPick(engine: engine, model: parts[2], level: NodEffort(rawValue: parts[1]))
  }

  /// Written only where the older fields cannot say it: on another engine, or with a level.
  private mutating func save(_ start: NodPick?, _ loopType: String) {
    guard let start, let model = start.model, start.engine != engine || start.level != nil else {
      savedStarts[loopType] = nil
      return
    }
    savedStarts[loopType] =
      "\(start.engine.rawValue) \(start.level?.rawValue ?? "-") \(model)"
  }

  /// What a person chose for loops of this type, in Settings or with "Use for new chats".
  public func saved(for loopType: LoopType) -> NodPick? {
    var pick =
      savedStart(loopType.rawValue)
      ?? model(for: loopType).map { NodPick(engine: engine, model: $0) }
    let context = pick.flatMap { savedContext(of: $0, loopType.rawValue) }
    pick?.context = context
    return pick
  }

  private func savedContext(of pick: NodPick, _ loopType: String) -> NodContext? {
    let parts = (savedContexts[loopType] ?? "").split(separator: " ", maxSplits: 2).map(String.init)
    guard parts.count == 3, parts[0] == pick.engine.rawValue, parts[2] == pick.model else {
      return nil
    }
    return NodContext(rawValue: parts[1])
  }

  /// What the row of a loop type in Settings says from now on. `nil` is nothing chosen.
  public mutating func setSaved(_ start: NodPick?, for loopType: LoopType) {
    if let start, let model = start.model {
      return setDefault(
        model, level: start.level, context: start.context, on: start.engine, for: loopType)
    }
    modelsByLoopType[loopType.rawValue] = nil
    if loopType == .timeBased {
      var used = choices(for: olderEngine)
      used.byLoopType[loopType.rawValue] = nil
      setChoices(used, for: olderEngine)
    }
    save(nil, loopType.rawValue)
    savedContexts[loopType.rawValue] = nil
  }

  func savedLevels(on engine: NodEngine) -> [String: String] {
    savedStarts.keys.reduce(into: [:]) { levels, loopType in
      guard let start = savedStart(loopType), start.engine == engine else { return }
      levels[loopType] = start.level?.rawValue
    }
  }

  func savedContexts(on engine: NodEngine) -> [String: String] {
    LoopType.allCases.reduce(into: [:]) { sizes, loopType in
      guard let start = saved(for: loopType), start.engine == engine else { return }
      sizes[loopType.rawValue] = start.context?.rawValue
    }
  }

  /// "Use for new chats". Loops of other types keep theirs.
  public mutating func setDefault(
    _ model: String, level: NodEffort? = nil, context: NodContext? = nil,
    on newEngine: NodEngine, for loopType: LoopType
  ) {
    var choices = choices(for: newEngine)
    choices.byLoopType[loopType.rawValue] = model
    setChoices(choices, for: newEngine)
    let start = NodPick(engine: newEngine, model: model, level: level, context: context)
    save(start, loopType.rawValue)
    savedContexts[loopType.rawValue] = start.context.map {
      "\(newEngine.rawValue) \($0.rawValue) \(model)"
    }
  }

  /// Makes `engine` the default. A pick on another engine is older than this choice.
  public mutating func switchEngine(to newEngine: NodEngine) {
    if newEngine != engine || unrecognizedEngine != nil { engine = newEngine }
    savedStarts = savedStarts.filter { savedStart($0.key)?.engine == newEngine }
    savedContexts = savedContexts.filter { $0.value.hasPrefix("\(newEngine.rawValue) ") }
    if lastPicked?.engine != newEngine { lastPicked = nil }
  }

  public mutating func rememberPick(
    _ model: String?, level: NodEffort? = nil, on engine: NodEngine
  ) {
    lastPicked = NodPick(engine: engine, model: model, level: level)
  }

  mutating func forgetPicks() {
    lastPicked = nil
    savedStarts = [:]
    savedContexts = [:]
  }

  public mutating func notePick(on engine: NodEngine, isSignedIn: Bool) {
    if lastPicked?.engine == engine { lastPicked?.isSignedOut = isSignedIn ? nil : true }
  }
}
