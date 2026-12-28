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
    }
  }
  /// What a release without `engine` runs instead.
  private var olderEngine: NodEngine
  /// An engine only a newer build has, kept so that saving here doesn't lose the choice.
  /// Releases up to 0.1.93 reset every setting on an unknown `engine`, so a new engine is
  /// written under this key, with `engine` left at one they know.
  public private(set) var unrecognizedEngine: String?
  /// Keyed by `LoopType.rawValue`. A missing type falls back to the engine's default.
  public var modelsByLoopType: [String: String]
  public var compositeChildModel: String?
  public var goalEvaluatorModel: String?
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

  private enum CodingKeys: String, CodingKey {
    case engine, modelsByLoopType, compositeChildModel, goalEvaluatorModel, shell, network
    case editsInWorktree, editsOutsideWorktree, messagesOtherLoops, shellAllowlist
    case projectAllowlists
    case spendCapUSD, tokenCap, disabledMCPServers
    case engineID
  }

  public init(
    engine: NodEngine = .claudeAgentSDK,
    modelsByLoopType: [String: String] = [:],
    compositeChildModel: String? = nil,
    goalEvaluatorModel: String? = nil,
    shell: Ask = .ask,
    network: Ask = .ask,
    editsInWorktree: EditPolicy = .auto,
    editsOutsideWorktree: Ask = .never,
    messagesOtherLoops: MessagePolicy = .draftForMe,
    shellAllowlist: [String] = [],
    projectAllowlists: [String: [String]] = [:],
    spendCapUSD: Double = 0,
    tokenCap: Int = 0,
    disabledMCPServers: [String] = []
  ) {
    self.engine = engine
    self.olderEngine = engine.isInstalledProgram ? .claudeAgentSDK : engine
    self.modelsByLoopType = modelsByLoopType
    self.compositeChildModel = compositeChildModel
    self.goalEvaluatorModel = goalEvaluatorModel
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
    unrecognizedEngine = named.first.flatMap { NodEngine(rawValue: $0) == nil ? $0 : nil }
    modelsByLoopType = value(.modelsByLoopType, defaults.modelsByLoopType)
    compositeChildModel = value(.compositeChildModel, nil)
    goalEvaluatorModel = value(.goalEvaluatorModel, nil)
    shell = value(.shell, defaults.shell)
    network = value(.network, defaults.network)
    // A policy from a newer build may be stricter than any here, so it reads as the strict one.
    editsInWorktree =
      container.contains(.editsInWorktree)
      ? value(.editsInWorktree, .reviewHunks) : defaults.editsInWorktree
    editsOutsideWorktree = value(.editsOutsideWorktree, defaults.editsOutsideWorktree)
    messagesOtherLoops = value(.messagesOtherLoops, defaults.messagesOtherLoops)
    shellAllowlist = value(.shellAllowlist, defaults.shellAllowlist)
    projectAllowlists = value(.projectAllowlists, defaults.projectAllowlists)
    spendCapUSD = value(.spendCapUSD, defaults.spendCapUSD)
    tokenCap = value(.tokenCap, defaults.tokenCap)
    disabledMCPServers = value(.disabledMCPServers, defaults.disabledMCPServers)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(olderEngine, forKey: .engine)
    try container.encodeIfPresent(
      engine.isInstalledProgram ? engine.rawValue : unrecognizedEngine, forKey: .engineID)
    try container.encode(modelsByLoopType, forKey: .modelsByLoopType)
    try container.encodeIfPresent(compositeChildModel, forKey: .compositeChildModel)
    try container.encodeIfPresent(goalEvaluatorModel, forKey: .goalEvaluatorModel)
    try container.encode(shell, forKey: .shell)
    try container.encode(network, forKey: .network)
    try container.encode(editsInWorktree, forKey: .editsInWorktree)
    try container.encode(editsOutsideWorktree, forKey: .editsOutsideWorktree)
    try container.encode(messagesOtherLoops, forKey: .messagesOtherLoops)
    try container.encode(shellAllowlist, forKey: .shellAllowlist)
    try container.encode(projectAllowlists, forKey: .projectAllowlists)
    try container.encode(spendCapUSD, forKey: .spendCapUSD)
    try container.encode(tokenCap, forKey: .tokenCap)
    try container.encode(disabledMCPServers, forKey: .disabledMCPServers)
  }

  public func model(for loopType: LoopType) -> String? {
    modelsByLoopType[loopType.rawValue]
  }
}
