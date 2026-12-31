import Foundation

/// The settings a person chose on one machine, for the loops another machine's daemon runs.
///
/// A list of its own rather than the settings file: a setting added there stays on its machine
/// until somebody adds it here, and nothing that could hold a secret may be added. Values are
/// plain, so one that the receiver cannot use costs that value and not the rest.
public struct HostSettings: Codable, Equatable, Sendable {
  public static let maxBytes = 16 * 1024

  public var claudePermissionMode: String?
  public var copilotPermissions: String?
  public var codexApprovals: String?
  public var openCodePermissions: String?
  public var piProjectTrust: String?
  public var antigravityPermissions: String?
  public var copilotPreferredVersion: String?
  public var defaultBackend: String?
  public var autoSelectsModel: Bool?
  public var briefsSessionsAboutTheGraph: Bool?
  public var endsResolvedSessionsAfterMinutes: Int?
  public var daemonHeartbeatEnabled: Bool?
  public var mailroomEnabled: Bool?
  public var summarisesLoops: Bool?
  public var summaryUsesModel: Bool?
  public var visualisesSummaries: Bool?
  public var namesSessions: Bool?
  /// Only while GraphCode Nod is on for the Mac, and only to a host that lists
  /// `ClientCapability.nodV1`. Without it Nod is off there.
  public var nod: HostNodSettings?

  /// Settings that arrived as another type than expected, and so are missing above.
  public private(set) var misread: [String] = []

  public enum CodingKeys: String, CodingKey, CaseIterable, Sendable {
    case claudePermissionMode, copilotPermissions, codexApprovals, openCodePermissions
    case piProjectTrust, antigravityPermissions, copilotPreferredVersion, defaultBackend
    case autoSelectsModel, briefsSessionsAboutTheGraph, endsResolvedSessionsAfterMinutes
    case daemonHeartbeatEnabled, mailroomEnabled, summarisesLoops, summaryUsesModel
    case visualisesSummaries, namesSessions, nod
  }

  public init() {}

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    var misread: [String] = []
    func read<Value: Decodable>(_ key: CodingKeys) -> Value? {
      do {
        return try container.decodeIfPresent(Value.self, forKey: key)
      } catch {
        misread.append(key.rawValue)
        return nil
      }
    }
    claudePermissionMode = read(.claudePermissionMode)
    copilotPermissions = read(.copilotPermissions)
    codexApprovals = read(.codexApprovals)
    openCodePermissions = read(.openCodePermissions)
    piProjectTrust = read(.piProjectTrust)
    antigravityPermissions = read(.antigravityPermissions)
    copilotPreferredVersion = read(.copilotPreferredVersion)
    defaultBackend = read(.defaultBackend)
    autoSelectsModel = read(.autoSelectsModel)
    briefsSessionsAboutTheGraph = read(.briefsSessionsAboutTheGraph)
    daemonHeartbeatEnabled = read(.daemonHeartbeatEnabled)
    mailroomEnabled = read(.mailroomEnabled)
    summarisesLoops = read(.summarisesLoops)
    summaryUsesModel = read(.summaryUsesModel)
    visualisesSummaries = read(.visualisesSummaries)
    namesSessions = read(.namesSessions)
    nod = read(.nod)
    endsResolvedSessionsAfterMinutes = read(.endsResolvedSessionsAfterMinutes)
    self.misread = misread
  }
}

/// What Nod may do for the loops a host runs. The engine is not here: a host offers GitHub Copilot
/// only, with its own sign-in. Nor are the commands that run without asking or the MCP servers
/// that are switched off: those are the host's own.
public struct HostNodSettings: Codable, Equatable, Sendable {
  public var modelsByLoopType: [String: String]?
  /// The level saved with a model of `modelsByLoopType`. Hosts up to 0.1.94-beta4 skip it.
  public var levelsByLoopType: [String: String]?
  /// The same for how much it holds. Hosts up to 0.1.94-beta10 skip it.
  public var contextsByLoopType: [String: String]?
  public var compositeChildModel: String?
  public var goalEvaluatorModel: String?
  public var shell: String?
  public var network: String?
  public var editsInWorktree: String?
  public var editsOutsideWorktree: String?
  public var messagesOtherLoops: String?
  public var spendCapUSD: Double?
  /// Which of the host's own instruction files count there. Hosts up to 0.1.94-beta10 skip it.
  public var instructions: [String: String]?

  public init(_ settings: NodSettings) {
    let models = settings.choices(for: .copilotSDK)
    modelsByLoopType = models.byLoopType
    levelsByLoopType = settings.savedLevels(on: .copilotSDK)
    contextsByLoopType = settings.savedContexts(on: .copilotSDK)
    compositeChildModel = models.compositeChild
    goalEvaluatorModel = models.goalEvaluator
    shell = settings.shell.rawValue
    network = settings.network.rawValue
    editsInWorktree = settings.editsInWorktree.rawValue
    editsOutsideWorktree = settings.editsOutsideWorktree.rawValue
    messagesOtherLoops = settings.messagesOtherLoops.rawValue
    spendCapUSD = settings.spendCapUSD
    instructions = settings.knownInstructions
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func read<Value: Decodable>(_ key: CodingKeys) -> Value? {
      try? container.decodeIfPresent(Value.self, forKey: key)
    }
    modelsByLoopType = read(.modelsByLoopType)
    levelsByLoopType = read(.levelsByLoopType)
    contextsByLoopType = read(.contextsByLoopType)
    compositeChildModel = read(.compositeChildModel)
    goalEvaluatorModel = read(.goalEvaluatorModel)
    shell = read(.shell)
    network = read(.network)
    editsInWorktree = read(.editsInWorktree)
    editsOutsideWorktree = read(.editsOutsideWorktree)
    messagesOtherLoops = read(.messagesOtherLoops)
    spendCapUSD = read(.spendCapUSD)
    instructions = read(.instructions)
  }

  /// What a host with these starts `node` on. A fork made here keeps its engine only if a host
  /// has it (`asked` in NodRuntime/src/main.ts does the same).
  public func start(for node: LoopNode) -> NodStart {
    let start = onAHost.start(for: node)
    guard start.engine != .copilotSDK else { return start }
    return onAHost.start(for: node.loopType, tier: node.modelTier)
  }

  /// What a host makes of these, but for the lists it keeps itself.
  public var onAHost: NodSettings { applied(to: NodSettings()) }

  /// `own` with these over it. A permission that is missing or unknown counts as the strictest
  /// that can still be answered, but a missing rule for messages as the default.
  /// `hostNodSettings` in NodRuntime/src/settings.ts does the same.
  func applied(to own: NodSettings) -> NodSettings {
    var result = own
    result.engine = .copilotSDK
    result.forgetPicks()
    result.modelsByLoopType = modelsByLoopType ?? [:]
    for (loopType, level) in levelsByLoopType ?? [:] {
      guard let loopType = LoopType(rawValue: loopType), let level = NodEffort(rawValue: level),
        let model = result.model(for: loopType)
      else { continue }
      result.setDefault(model, level: level, on: .copilotSDK, for: loopType)
    }
    for (loopType, context) in contextsByLoopType ?? [:] {
      guard let loopType = LoopType(rawValue: loopType), let saved = result.saved(for: loopType),
        let model = saved.model, let context = NodContext(rawValue: context)
      else { continue }
      result.setDefault(
        model, level: saved.level, context: context, on: .copilotSDK, for: loopType)
    }
    result.compositeChildModel = compositeChildModel
    result.goalEvaluatorModel = goalEvaluatorModel
    result.shell = shell.flatMap(NodSettings.Ask.init) ?? .ask
    result.network = network.flatMap(NodSettings.Ask.init) ?? .ask
    result.editsInWorktree =
      editsInWorktree.flatMap(NodSettings.EditPolicy.init) ?? .reviewHunks
    result.editsOutsideWorktree =
      editsOutsideWorktree.flatMap(NodSettings.Ask.init) ?? .never
    result.messagesOtherLoops =
      messagesOtherLoops.map { NodSettings.MessagePolicy(rawValue: $0) ?? .draftForMe }
      ?? NodSettings().messagesOtherLoops
    result.instructions = instructions ?? [:]
    result.spendCapUSD = spendCapUSD.map { max(0, $0) } ?? own.spendCapUSD
    return result
  }
}
