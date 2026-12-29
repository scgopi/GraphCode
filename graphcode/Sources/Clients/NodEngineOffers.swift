import Foundation
import GraphcodeKit

/// One group of the model menu: an engine, whether it can be used now, and its models.
struct NodEngineOffer: Equatable, Sendable, Identifiable {
  enum Status: Equatable, Sendable {
    case signedIn
    case notSignedIn
    case notInstalled
    /// Installed, but not one Nod can use. The words say why.
    case unusable(String)
    case unknown
  }

  var engine: NodEngine
  var status: Status
  var models: [NodModel]
  /// Models this engine knows and Nod cannot use, with the reason.
  var leftOut: [NodProgramState.LeftOut] = []

  var id: NodEngine { engine }

  var title: String { engine.title }

  var statusWords: String {
    switch status {
    case .signedIn: return engine == .claudeAgentSDK ? "API key saved" : "Signed in"
    case .notSignedIn: return engine == .claudeAgentSDK ? "No API key" : "Not signed in"
    case .notInstalled: return "Not installed"
    case .unusable: return "Cannot be used"
    case .unknown: return ""
    }
  }

  /// A longer word on what is the matter.
  var help: String? {
    if case .unusable(let words) = status { return words }
    return nil
  }
}

/// `graphcode-nod --engines`: what the programs the person installed can do.
struct NodProgramState: Codable, Equatable, Sendable {
  struct Model: Codable, Equatable, Sendable {
    var id: String
    var name: String
  }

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
  var problem: String?
  var models: [Model]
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
    var seen = Set<String>()
    return state.models.filter { seen.insert($0.id).inserted }
      .map { NodModelCatalog.copilotModel(id: $0.id, name: $0.name) }
  }

  /// The menu's groups, in the order it shows them.
  static func offers(
    _ engines: [NodEngine], programs: [NodEngine: NodProgramState],
    isSignedIn: (NodEngine) -> Bool
  ) -> [NodEngineOffer] {
    engines.map { engine in
      guard engine.isInstalledProgram else {
        return NodEngineOffer(
          engine: engine, status: isSignedIn(engine) ? .signedIn : .notSignedIn,
          models: NodModelCatalog.models(for: engine))
      }
      guard let program = programs[engine] else {
        return NodEngineOffer(engine: engine, status: .unknown, models: [])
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
    return .unusable(program.problem ?? "")
  }

  static func all() -> AsyncStream<[NodEngineOffer]> {
    AsyncStream { continuation in
      let task = Task.detached(priority: .userInitiated) {
        let engines = NodEngine.offered
        continuation.yield(offers(engines, programs: cachedStates(), isSignedIn: hasCredential))
        if engines.contains(where: \.isInstalledProgram) {
          await refresh()
          continuation.yield(offers(engines, programs: cachedStates(), isSignedIn: hasCredential))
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
    NodCredentialStore.live.isSignedIn(engine)
      || (engine == .copilotSDK && NodCredentialStore.copilotCLISignInFound())
  }

  private static func remember(_ states: [NodEngine: NodProgramState]) {
    NodModelCatalog.discoveredProgramModels = states.mapValues(models(of:))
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
