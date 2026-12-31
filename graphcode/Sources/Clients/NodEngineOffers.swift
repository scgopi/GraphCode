import Foundation
import GraphcodeKit

/// One group of the model menu: an engine, whether it can be used now, and its models.
struct NodEngineOffer: Equatable, Sendable, Identifiable {
  enum Status: Equatable, Sendable {
    case signedIn
    case notSignedIn
    case notInstalled
    case tooOld(version: String, oldest: String)
    case tooNew(version: String, tested: String)
    /// Installed, but not one Nod can use. The words say why.
    case unusable(String)
    /// Nobody has said yet, and nothing is known from before.
    case loading
    case failed
  }

  var engine: NodEngine
  var status: Status
  var models: [NodModel]
  /// What the provider reports of the person's plan, as it is now and never from before.
  var plan: [NodPlanLeft] = []
  /// Models this engine knows and Nod cannot use, with the reason.
  var leftOut: [NodProgramState.LeftOut] = []
  /// The models in the person's own list, or `nil` when there is none to go by.
  var account: Set<String>?
  /// Those that came into that list not long ago.
  var newModels: Set<String> = []
  /// Models the provider named and this account cannot use.
  var unavailable: [NodModel] = []
  /// What the person has to know about the list.
  var note: String?

  /// What a host offers. This Mac's programs and sign-ins say nothing about it.
  static var onHost: NodEngineOffer {
    NodEngineOffer(
      engine: .copilotSDK, status: .signedIn, models: NodModelCatalog.allCopilotModels)
  }

  var id: NodEngine { engine }

  var title: String { engine.title }

  var statusWords: String {
    switch status {
    case .signedIn: return engine == .claudeAgentSDK ? "API key saved" : "Signed in"
    case .notSignedIn: return engine == .claudeAgentSDK ? "No API key" : "Not signed in"
    case .notInstalled: return "Not installed"
    case .tooOld, .tooNew, .unusable: return "Cannot be used"
    case .loading, .failed: return ""
    }
  }

  /// A longer word on what is the matter.
  var help: String? {
    if case .unusable(let words) = status { return words }
    return nil
  }
}

/// What is left of a plan over one stretch of time.
struct NodPlanLeft: Codable, Equatable, Sendable {
  /// `fiveHours`, `week` or `month`; others are not shown.
  var window: String
  /// 0…1.
  var left: Double
  var resetsAt: Date?
  var isUsedUp: Bool?
}

/// `graphcode-nod --engines`: what the programs the person installed can do.
struct NodProgramState: Codable, Equatable, Sendable {
  struct LeftOut: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var leftOut: String
  }

  var engine: String
  var isInstalled: Bool
  var isSignedIn: Bool
  var version: String?
  var fit: String?
  var oldest: String?
  var tested: String?
  var problem: String?
  var models: [NodModelCatalog.Listed]
  var leftOut: [LeftOut]?
}

enum NodEngineOffers {
  private struct Listing: Codable { var engines: [NodProgramState] }

  static var cacheFile: URL { NodRuntimeLocator.programsFile }

  static func states(from data: Data) -> [NodEngine: NodProgramState] {
    guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return [:] }
    return Dictionary(
      listing.engines.compactMap { state in NodEngine(rawValue: state.engine).map { ($0, state) } },
      uniquingKeysWith: { $1 })
  }

  static func cachedStates(at file: URL = cacheFile) -> [NodEngine: NodProgramState] {
    (try? Data(contentsOf: file)).map(states(from:)) ?? [:]
  }

  static func models(of state: NodProgramState) -> [NodModel] {
    NodModelCatalog.models(of: state.models)
  }

  /// The menu's groups, in the order it shows them.
  static func offers(
    _ engines: [NodEngine], programs: [NodEngine: NodProgramState],
    isAsked: Bool = false, copilotPlan: [NodPlanLeft] = [], newCopilotModels: Set<String> = [],
    hasCopilotFailed: Bool = false, isSignedIn: (NodEngine) -> Bool
  ) -> [NodEngineOffer] {
    engines.map { engine in
      guard engine.isInstalledProgram else {
        return NodEngineOffer(
          engine: engine, status: isSignedIn(engine) ? .signedIn : .notSignedIn,
          models: NodModelCatalog.models(for: engine),
          plan: engine == .copilotSDK ? copilotPlan : [],
          account: engine == .copilotSDK
            ? NodModelCatalog.account(
              NodModelCatalog.discoveredCopilotModels,
              switchedOff: NodModelCatalog.unavailableCopilotModels) : nil,
          newModels: engine == .copilotSDK ? newCopilotModels : [],
          unavailable: engine == .copilotSDK ? NodModelCatalog.unavailableCopilotModels : [],
          note: engine == .copilotSDK && !hasCopilotFailed && isSignedIn(engine)
            && NodModelCatalog.copilotListsOnlyAuto ? NodModelCatalog.onlyAutoNote : nil)
      }
      guard let program = programs[engine] else {
        return NodEngineOffer(engine: engine, status: isAsked ? .failed : .loading, models: [])
      }
      let models = models(of: program)
      return NodEngineOffer(
        engine: engine, status: status(of: program),
        models: models.isEmpty ? [] : [NodModelCatalog.ownChoice(of: engine)] + models,
        leftOut: program.leftOut ?? [])
    }
  }

  static func status(of program: NodProgramState) -> NodEngineOffer.Status {
    if !program.isInstalled { return .notInstalled }
    if program.problem == nil { return .signedIn }
    if program.fit == "tested", !program.isSignedIn {
      return .notSignedIn
    }
    if let version = program.version {
      if program.fit == "tooOld", let oldest = program.oldest {
        return .tooOld(version: version, oldest: oldest)
      }
      if program.fit == "newer", let tested = program.tested {
        return .tooNew(version: version, tested: tested)
      }
    }
    return .unusable(program.problem ?? "")
  }

  private enum Answer: Sendable {
    case copilot([NodPlanLeft]?)
    case other
  }

  static func all() -> AsyncStream<[NodEngineOffer]> {
    AsyncStream { continuation in
      let task = Task.detached(priority: .userInitiated) {
        let engines = NodEngine.offered
        let hasPrograms = engines.contains(where: \.isInstalledProgram)
        let asksCopilot = engines.contains(.copilotSDK) && hasCredential(.copilotSDK)
        var isAsked = false
        var plan: [NodPlanLeft] = []
        var hasCopilotFailed = false
        func tell() {
          continuation.yield(
            offers(
              engines, programs: cachedStates(), isAsked: isAsked, copilotPlan: plan,
              newCopilotModels: NodNewModels.load()?.new(at: Date()) ?? [],
              hasCopilotFailed: hasCopilotFailed,
              isSignedIn: hasCredential))
        }
        tell()
        await withTaskGroup(of: Answer.self) { group in
          if hasPrograms {
            group.addTask {
              await refresh()
              return .other
            }
          }
          if asksCopilot { group.addTask { .copilot(await NodModelDiscovery.refreshCopilot()) } }
          group.addTask {
            await NodModelDiscovery.refreshClaude()
            return .other
          }
          // Each answer shows as it comes: one slow provider holds up none of the others.
          for await found in group {
            if case .copilot(let found) = found {
              plan = found ?? []
              hasCopilotFailed = found == nil
            }
            if group.isEmpty { isAsked = true }
            tell()
          }
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  /// The installed programs alone, as last known or asked `again`.
  static func programs(again: Bool) async -> [NodEngineOffer] {
    await Task.detached {
      if again { await refresh() }
      return offers(
        NodEngine.offered.filter(\.isInstalledProgram), programs: cachedStates(),
        isSignedIn: { _ in false })
    }.value
  }

  static func isSignedIn(_ engine: NodEngine) async -> Bool {
    await Task.detached {
      guard engine.isInstalledProgram else { return hasCredential(engine) }
      await refresh()
      return cachedStates()[engine].map { status(of: $0) == .signedIn } ?? false
    }.value
  }

  private static func hasCredential(_ engine: NodEngine) -> Bool {
    let isFound =
      NodCredentialStore.live.isSignedIn(engine)
      || (engine == .copilotSDK && NodCredentialStore.copilotCLISignInFound())
    NodSignIns.noteFromApp(isFound, engine)
    return isFound
  }

  private static func remember(_ states: [NodEngine: NodProgramState]) {
    NodModelCatalog.discoveredProgramModels = states.mapValues(models(of:))
  }

  /// At launch only for who uses one: asking starts the program, and it may call its maker.
  static func refreshAtLaunch(
    _ settings: NodSettings, refresh: () async -> Void = { await NodEngineOffers.refresh() }
  ) async {
    if settings.usesInstalledProgram { await refresh() }
  }

  /// Asks each installed program that is switched on. A failure leaves what was known.
  static func refresh() async {
    guard NodEngine.offered.contains(where: \.isInstalledProgram),
      let invocation = NodRuntimeLocator.loginShellInvocation(arguments: ["--engines"]),
      let data = await NodModelDiscovery.output(
        of: URL(fileURLWithPath: invocation[0]), Array(invocation.dropFirst()))
    else { return }
    // A login shell may print words of its own first.
    guard let line = data.split(separator: UInt8(ascii: "\n")).last.map({ Data($0) }) else {
      return
    }
    let found = states(from: line)
    guard !found.isEmpty else { return }
    try? FileManager.default.createDirectory(
      at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? line.write(to: cacheFile, options: .atomic)
    await MainActor.run { remember(found) }
  }
}

extension NodEngine {
  /// The provider's name as a person knows it.
  var title: String {
    switch self {
    case .claudeAgentSDK: return "Claude"
    case .copilotSDK: return "GitHub Copilot"
    case .codex, .openCode, .antigravity: return displayName
    }
  }

  /// What the person runs in a terminal to sign in to a program of theirs. Empty where they
  /// sign in here.
  var signInCommand: String {
    switch self {
    case .claudeAgentSDK, .codex: return ""
    case .copilotSDK: return "copilot login"
    case .openCode: return "opencode auth login"
    case .antigravity: return "agy acp --login"
    }
  }

  var installPage: URL? {
    switch self {
    case .claudeAgentSDK, .copilotSDK: return nil
    case .codex: return URL(string: "https://developers.openai.com/codex")
    case .openCode: return URL(string: "https://opencode.ai")
    case .antigravity: return URL(string: "https://antigravity.google")
    }
  }
}
