import CryptoKit
import Foundation
import GraphcodeKit

/// Staged rollouts ("ramps") with no backend: one static JSON on the site,
/// `https://graphcode.app/ramps.json`, shaped
/// `{ "features": { "codespaces": { "beta": 100, "stable": 0 } } }` — per feature,
/// the percentage of installs it is on for, per update channel. Changing a ramp is a
/// git push to Pages; setting a feature to 0 is the kill switch.
///
/// The client buckets *itself*: a stable hash of a per-install UUID, mod 100, so the
/// same install always lands in the same bucket and a raised percent only ever turns
/// a feature on for more installs — never off-and-on across launches. The hash is
/// SHA-256, not `Hasher`, whose per-process random seed would reshuffle every launch.
///
/// The fetched configuration is cached in `UserDefaults` and read synchronously at
/// render time; the refresh happens once per launch, in the background, and applies
/// from the next read on. No fetch ever *blocks* a feature decision — before the
/// first successful fetch, each feature's baked default percents answer.
enum FeatureRamps {
  struct Configuration: Equatable, Decodable {
    var features: [String: [String: Int]] = [:]
  }

  enum Feature: String {
    case codespaces
    case mailroom
    /// Codespace dials reusing one connection (issue #480). Beta-only until it has run
    /// against a live codespace; `graphcoded` reads it through
    /// `publishCodespaceMultiplexFlag`, having no ramps of its own.
    case codespaceMultiplex
    /// GraphCode Nod, the chat-native backend. Beta-only: every surface that offers Nod
    /// (setup, Settings › Agents, the agent menu) checks this as well as `isSpiked`.
    case nod
    /// Codex, OpenCode and Antigravity as Nod engines. The runtime reads them through
    /// `publishNodEngineFlags`.
    /// Not `nodCodex`, which has to stay at 0: 0.1.94-beta3 reads it, and would use the
    /// sign-in of the person's own Codex.
    case nodCodexPlan
    case nodOpenCode
    case nodAntigravity
    /// Sessions named after their loop's title. Beta-only; `graphcoded` reads it through
    /// `publishSessionNamingFlag`.
    case sessionNaming
    /// Remote host daemons owning their own projects while the Mac acts as a hub.
    /// `graphcoded` and the CLI read it through `publishRemoteDaemonsFlag`
    /// (`RemoteDaemons.isRampedOn`).
    case remoteDaemons

    /// The key this feature shipped under before it was renamed. ramps.json is fetched
    /// from graphcode.app, so a build that knew only the new spelling would stop seeing
    /// the kill switch the moment it shipped ahead of the deployed file.
    var legacyRawValue: String? {
      switch self {
      case .codespaces, .codespaceMultiplex, .nod, .nodCodexPlan, .nodOpenCode, .nodAntigravity,
        .sessionNaming, .remoteDaemons:
        return nil
      case .mailroom: return "artifactory"
      }
    }

    /// What answers when no ramps.json has ever been fetched (and when the fetch
    /// fails). Kept in step with the *shipped* ramp state: a feature ramped fully on
    /// moves its default up too, so an offline first launch isn't the one place it's
    /// missing — the fetched file stays the kill switch either way.
    var defaultPercents: [String: Int] {
      switch self {
      case .codespaces: return ["beta": 100, "stable": 100]
      case .mailroom: return ["beta": 100, "stable": 100]
      case .codespaceMultiplex: return ["beta": 100, "stable": 0]
      case .nod: return ["beta": 100, "stable": 0]
      case .nodCodexPlan, .nodAntigravity: return ["beta": 100, "stable": 0]
      case .nodOpenCode: return ["beta": 0, "stable": 0]
      case .sessionNaming: return ["beta": 100, "stable": 0]
      case .remoteDaemons: return ["beta": 100, "stable": 100]
      }
    }
  }

  static let rampsURL = URL(string: "https://graphcode.app/ramps.json")!
  static let configurationDefaultsKey = "rampsConfiguration"
  static let installIDDefaultsKey = "rampsInstallID"

  /// The live read the UI uses. Channel comes from the same rule updates follow
  /// (`UpdateChannel`): the override default wins, otherwise the installed version
  /// speaks for itself.
  static func isEnabled(
    _ feature: Feature,
    defaults: UserDefaults = .standard,
    version: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
  ) -> Bool {
    let channel = UpdateChannel.channel(
      for: version, override: defaults.string(forKey: "updateChannel"))
    return isEnabled(
      feature, configuration: cachedConfiguration(from: defaults), channel: channel.rawValue,
      installID: installID(in: defaults))
  }

  /// The pure decision, separated so tests can pin it without touching defaults,
  /// bundles, or the network.
  static func isEnabled(
    _ feature: Feature, configuration: Configuration?, channel: String, installID: String
  ) -> Bool {
    let percents =
      configuration?.features[feature.rawValue]
      ?? feature.legacyRawValue.flatMap { configuration?.features[$0] }
      ?? feature.defaultPercents
    let percent = percents[channel] ?? feature.defaultPercents[channel] ?? 0
    return bucket(installID: installID) < percent
  }

  /// 0...99, stable across launches and processes for one install.
  static func bucket(installID: String) -> Int {
    let digest = SHA256.hash(data: Data(installID.utf8))
    let leading = digest.withUnsafeBytes { $0.load(as: UInt32.self) }
    return Int(leading % 100)
  }

  /// Fetch-and-cache, called once per launch. Ignores the local URL cache so a ramp
  /// change is seen next launch, not whenever the cache expires; failures keep the
  /// last good configuration.
  static func refresh(
    defaults: UserDefaults = .standard,
    version: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
    codespaceMultiplexFlag: URL = RemoteProjectLocation.codespaceMultiplexFlag,
    nodFlag: URL = NodRuntimeLocator.rampFlag,
    nodEngineFlag: ((NodEngine) -> URL)? = nil,
    sessionNamingFlag: URL = SessionNaming.rampFlag,
    remoteDaemonsFlag: URL = RemoteDaemons.rampFlag,
    fetch: (URLRequest) async throws -> (Data, URLResponse) = {
      try await URLSession.shared.data(for: $0)
    }
  ) async {
    defer {
      publishCodespaceMultiplexFlag(
        enabled: isEnabled(.codespaceMultiplex, defaults: defaults, version: version),
        flag: codespaceMultiplexFlag)
      publishNodFlag(
        enabled: isEnabled(.nod, defaults: defaults, version: version), flag: nodFlag)
      publishNodEngineFlags(
        flag: nodEngineFlag
          ?? {
            nodFlag.deletingLastPathComponent().appendingPathComponent(
              NodRuntimeLocator.engineFlag($0).lastPathComponent)
          }
      ) { isEnabled($0, defaults: defaults, version: version) }
      publishSessionNamingFlag(
        enabled: isEnabled(.sessionNaming, defaults: defaults, version: version),
        flag: sessionNamingFlag)
      publishRemoteDaemonsFlag(
        enabled: isEnabled(.remoteDaemons, defaults: defaults, version: version),
        flag: remoteDaemonsFlag)
    }
    var request = URLRequest(url: rampsURL)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 10
    guard let (data, response) = try? await fetch(request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      (try? JSONDecoder().decode(Configuration.self, from: data)) != nil
    else { return }
    defaults.set(data, forKey: configurationDefaultsKey)
  }

  /// Mirrors the ramp into the file `graphcoded` checks before reusing a codespace
  /// connection. The daemon reads it on every dial, so turning the ramp off takes effect
  /// the next time the app launches, without a daemon restart.
  static func publishCodespaceMultiplexFlag(
    enabled: Bool, flag: URL = RemoteProjectLocation.codespaceMultiplexFlag
  ) {
    if enabled {
      try? FileManager.default.createDirectory(
        at: flag.deletingLastPathComponent(), withIntermediateDirectories: true)
      FileManager.default.createFile(atPath: flag.path, contents: nil)
    } else {
      try? FileManager.default.removeItem(at: flag)
    }
  }

  /// The same mirror for `.nod`, which `graphcoded` and the CLI check before creating or
  /// launching a Nod loop (`NodRuntimeLocator.isRampedOn`).
  static func publishNodFlag(enabled: Bool, flag: URL = NodRuntimeLocator.rampFlag) {
    publishCodespaceMultiplexFlag(enabled: enabled, flag: flag)
  }

  /// The same mirror for each installed engine, which the runtime checks before it starts one.
  static func publishNodEngineFlags(
    flag: (NodEngine) -> URL = NodRuntimeLocator.engineFlag,
    isEnabled: (Feature) -> Bool = { FeatureRamps.isEnabled($0) }
  ) {
    for engine in NodEngine.allCases {
      guard let feature = engine.ramp else { continue }
      publishCodespaceMultiplexFlag(enabled: isEnabled(feature), flag: flag(engine))
    }
  }

  /// The same mirror for `.sessionNaming`, which every launch path checks
  /// (`SessionNaming.isRampedOn`).
  static func publishSessionNamingFlag(enabled: Bool, flag: URL = SessionNaming.rampFlag) {
    publishCodespaceMultiplexFlag(enabled: enabled, flag: flag)
  }

  /// The same mirror for `.remoteDaemons`, which `graphcoded` and the CLI check
  /// (`RemoteDaemons.isRampedOn`).
  static func publishRemoteDaemonsFlag(enabled: Bool, flag: URL = RemoteDaemons.rampFlag) {
    publishCodespaceMultiplexFlag(enabled: enabled, flag: flag)
  }

  static func cachedConfiguration(from defaults: UserDefaults = .standard) -> Configuration? {
    guard let data = defaults.data(forKey: configurationDefaultsKey)
    else { return nil }
    return try? JSONDecoder().decode(Configuration.self, from: data)
  }

  /// Created on first read, then permanent — the identity the bucket is derived
  /// from. Nothing about the install rides along; it exists only so the bucket is
  /// stable.
  static func installID(in defaults: UserDefaults = .standard) -> String {
    if let existing = defaults.string(forKey: installIDDefaultsKey) {
      return existing
    }
    let fresh = UUID().uuidString
    defaults.set(fresh, forKey: installIDDefaultsKey)
    return fresh
  }
}

extension NodEngine {
  /// The switch of its own an engine has. `nil` for those that come with Nod.
  var ramp: FeatureRamps.Feature? {
    switch self {
    case .claudeAgentSDK, .copilotSDK: return nil
    case .codex: return .nodCodexPlan
    case .openCode: return .nodOpenCode
    case .antigravity: return .nodAntigravity
    }
  }

  @TaskLocal static var offeredOverride: [NodEngine]?

  /// The engines this install may use.
  static var offered: [NodEngine] {
    offeredOverride ?? allCases.filter { $0.ramp.map { FeatureRamps.isEnabled($0) } ?? true }
  }
}
