import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// The no-backend rollout ramp: `ramps.json` on the site, decoded and answered
/// per-install. What matters is determinism — the same install must get the same
/// answer every launch, and a raised percent must only ever add installs.
@Suite
struct FeatureRampsTests {
  @Test
  func theBucketIsStableAndCoversTheRange() {
    let id = "6E7F4C2A-9B1D-4E3F-8A5C-2D0B9F714E68"
    let bucket = FeatureRamps.bucket(installID: id)
    // Stable across calls (and, because it is SHA-256 rather than `Hasher`, across
    // launches — Hasher's per-process seed was the trap here).
    #expect(FeatureRamps.bucket(installID: id) == bucket)
    #expect((0..<100).contains(bucket))
    // Different installs spread: a hundred UUIDs should not all share one bucket.
    let buckets = Set((0..<100).map { _ in FeatureRamps.bucket(installID: UUID().uuidString) })
    #expect(buckets.count > 10)
  }

  @Test
  func percentEdgesAreAbsolute() {
    let off = FeatureRamps.Configuration(features: ["codespaces": ["beta": 0, "stable": 0]])
    let on = FeatureRamps.Configuration(features: ["codespaces": ["beta": 100, "stable": 100]])
    for _ in 0..<20 {
      let id = UUID().uuidString
      #expect(
        !FeatureRamps.isEnabled(.codespaces, configuration: off, channel: "beta", installID: id))
      #expect(
        FeatureRamps.isEnabled(.codespaces, configuration: on, channel: "stable", installID: id))
    }
  }

  @Test
  func rampsJSONDecodesAndDrivesTheDecision() throws {
    // docs/ramps.json's shape, holding stable off — the kill-switch posture, which a
    // fetched file must impose over any baked default.
    let json = #"{ "features": { "codespaces": { "beta": 100, "stable": 0 } } }"#
    let configuration = try JSONDecoder().decode(
      FeatureRamps.Configuration.self, from: Data(json.utf8))
    let id = UUID().uuidString
    #expect(
      FeatureRamps.isEnabled(
        .codespaces, configuration: configuration, channel: "beta", installID: id))
    #expect(
      !FeatureRamps.isEnabled(
        .codespaces, configuration: configuration, channel: "stable", installID: id))
  }

  @Test
  func missingConfigurationFallsBackToTheBakedDefaults() {
    // Before any fetch (and after a failed one): the shipped state answers — fully
    // ramped on both channels since 0.1.54-beta3.
    let id = UUID().uuidString
    #expect(
      FeatureRamps.isEnabled(.codespaces, configuration: nil, channel: "beta", installID: id))
    #expect(
      FeatureRamps.isEnabled(.codespaces, configuration: nil, channel: "stable", installID: id))
    // A fetched file that omits a channel falls back per-channel, not per-file.
    let partial = FeatureRamps.Configuration(features: ["codespaces": ["stable": 100]])
    #expect(
      FeatureRamps.isEnabled(.codespaces, configuration: partial, channel: "beta", installID: id))
    #expect(
      FeatureRamps.isEnabled(.codespaces, configuration: partial, channel: "stable", installID: id))
  }

  @Test
  func anUnknownChannelIsOff() {
    // A garbage override can't turn a ramp on: no percent for the channel and no
    // baked default means 0.
    let configuration = FeatureRamps.Configuration(features: ["codespaces": ["beta": 100]])
    #expect(
      !FeatureRamps.isEnabled(
        .codespaces, configuration: configuration, channel: "nightly",
        installID: UUID().uuidString))
  }

  @Test
  func mailroomShipsOnEverywhere() {
    // The Mailroom is ramped fully on, so — the codespaces rule — its baked default
    // moved up with it: an offline first launch on either channel gets the board, and
    // the served file is the kill switch rather than the opener.
    let id = UUID().uuidString
    #expect(
      FeatureRamps.isEnabled(.mailroom, configuration: nil, channel: "beta", installID: id))
    #expect(
      FeatureRamps.isEnabled(.mailroom, configuration: nil, channel: "stable", installID: id))
    // The fetched file stays both the opener and the kill switch either way: raised
    // to 100 everywhere it turns stable installs on, dropped to 0 it turns even beta
    // installs off.
    let everywhere = FeatureRamps.Configuration(
      features: ["mailroom": ["beta": 100, "stable": 100]])
    #expect(
      FeatureRamps.isEnabled(
        .mailroom, configuration: everywhere, channel: "stable", installID: id))
    let nowhere = FeatureRamps.Configuration(features: ["mailroom": ["beta": 0, "stable": 0]])
    #expect(
      !FeatureRamps.isEnabled(
        .mailroom, configuration: nowhere, channel: "beta", installID: id))
  }
}

@Suite
struct NodRampTests {
  @Test
  func nodIsBetaOnlyByDefault() {
    for _ in 0..<20 {
      let id = UUID().uuidString
      #expect(FeatureRamps.isEnabled(.nod, configuration: nil, channel: "beta", installID: id))
      #expect(!FeatureRamps.isEnabled(.nod, configuration: nil, channel: "stable", installID: id))
    }
  }

  @Test
  func theShippedRampsFileHoldsNodToBeta() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("docs/ramps.json")
    let configuration = try JSONDecoder().decode(
      FeatureRamps.Configuration.self, from: Data(contentsOf: url))

    #expect(configuration.features["nod"] == ["beta": 100, "stable": 0])
    // 0.1.94-beta3 would use the sign-in of the person's own Codex.
    #expect(configuration.features["nodCodex"] == ["beta": 0, "stable": 0])
    #expect(configuration.features["nodOpenCode"] == ["beta": 0, "stable": 0])
    // An entry would also turn them on or off in the releases before 0.1.94-beta6.
    #expect(configuration.features["nodCodexPlan"] == nil)
    #expect(configuration.features["nodAntigravity"] == nil)
  }

  @Test
  func codexAndAntigravityAreOnInBetaUntilTheWebsiteSaysNo() {
    func isOn(
      _ feature: FeatureRamps.Feature, _ channel: String, _ live: [String: [String: Int]]?
    ) -> Set<Bool> {
      Set(
        (0..<20).map { _ in
          FeatureRamps.isEnabled(
            feature, configuration: live.map { .init(features: $0) }, channel: channel,
            installID: UUID().uuidString)
        })
    }
    for feature in [FeatureRamps.Feature.nodCodexPlan, .nodAntigravity] {
      // Never fetched, or kept from a release before them.
      for live in [nil, ["nod": ["beta": 100, "stable": 0]]] {
        #expect(isOn(feature, "beta", live) == [true])
        #expect(isOn(feature, "stable", live) == [false])
      }
      #expect(isOn(feature, "beta", [feature.rawValue: ["beta": 0, "stable": 0]]) == [false])
      #expect(isOn(feature, "beta", [feature.rawValue: ["beta": 0]]) == [false])
    }
    for channel in ["beta", "stable"] { #expect(isOn(.nodOpenCode, channel, nil) == [false]) }
    #expect(NodEngine.claudeAgentSDK.ramp == nil && NodEngine.copilotSDK.ramp == nil)
    #expect(NodEngine.antigravity.ramp == .nodAntigravity)
    #expect(NodRuntimeLocator.engineFlag(.antigravity).lastPathComponent == "antigravity.on")
    #expect(NodEngine.allCases.allSatisfy { !$0.isInstalledProgram || $0.ramp != nil })
  }

  @Test
  func eachEngineIsTurnedOnAndOffFromTheWebsite() async throws {
    let suite = "nod-engines-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer { try? FileManager.default.removeItem(at: root) }
    let codex = root.appendingPathComponent("nod/codex-plan.on").path
    let openCode = root.appendingPathComponent("nod/opencode.on").path
    let antigravity = root.appendingPathComponent("nod/antigravity.on").path

    func refresh(_ version: String, codex: Int) async {
      await FeatureRamps.refresh(
        defaults: defaults, version: version,
        codespaceMultiplexFlag: root.appendingPathComponent("multiplex"),
        nodFlag: root.appendingPathComponent("nod/ramp.on"),
        sessionNamingFlag: root.appendingPathComponent("naming"),
        remoteDaemonsFlag: root.appendingPathComponent("remote"),
        fetch: { request in
          let json = #"{"features":{"nodCodexPlan":{"beta":\#(codex),"stable":0}}}"#
          let url = try #require(request.url)
          return (
            Data(json.utf8),
            try #require(
              HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
          )
        })
    }
    await refresh("0.2.0-beta1", codex: 100)
    #expect(FileManager.default.fileExists(atPath: codex))
    #expect(!FileManager.default.fileExists(atPath: openCode))
    // The name 0.1.94-beta3 looks for.
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent("nod/codex.on").path))
    #expect(FileManager.default.fileExists(atPath: antigravity))
    await refresh("0.2.0", codex: 100)
    #expect(!FileManager.default.fileExists(atPath: codex))
    #expect(!FileManager.default.fileExists(atPath: antigravity))
    await refresh("0.2.0-beta1", codex: 100)
    await refresh("0.2.0-beta1", codex: 0)
    #expect(!FileManager.default.fileExists(atPath: codex))
  }
}

@Suite
struct RemoteDaemonsRampTests {
  private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "dev.graphcode.tests.remote-daemons.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
  }

  private func okResponse(for request: URLRequest, json: String) throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
    return (Data(json.utf8), response)
  }

  @Test
  func remoteDaemonsIsOnForEveryChannelByDefault() {
    #expect(FeatureRamps.Feature.remoteDaemons.defaultPercents == ["beta": 100, "stable": 100])
    for _ in 0..<20 {
      let id = UUID().uuidString
      #expect(
        FeatureRamps.isEnabled(
          .remoteDaemons, configuration: nil, channel: "beta", installID: id))
      #expect(
        FeatureRamps.isEnabled(
          .remoteDaemons, configuration: nil, channel: "stable", installID: id))
    }
  }

  @Test
  func theShippedRampsFileTurnsRemoteDaemonsOnForEveryChannel() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("docs/ramps.json")
    let configuration = try JSONDecoder().decode(
      FeatureRamps.Configuration.self, from: Data(contentsOf: url))

    #expect(configuration.features["remoteDaemons"] == ["beta": 100, "stable": 100])
    let id = UUID().uuidString
    #expect(
      FeatureRamps.isEnabled(
        .remoteDaemons, configuration: configuration, channel: "beta", installID: id))
    #expect(
      FeatureRamps.isEnabled(
        .remoteDaemons, configuration: configuration, channel: "stable", installID: id))
  }

  @Test
  func rampFlagLivesInSupportDirectoryAndReadsDiskAndOverrideState() throws {
    #expect(
      RemoteDaemons.rampFlag == SupportDirectory.url.appendingPathComponent("remote-daemons.on"))

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-daemons-flag-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let flag = directory.appendingPathComponent("remote-daemons.on")

    #expect(!RemoteDaemons.isRampedOn(flag: flag))
    FeatureRamps.publishRemoteDaemonsFlag(enabled: true, flag: flag)
    #expect(FileManager.default.fileExists(atPath: flag.path))
    #expect(RemoteDaemons.isRampedOn(flag: flag))

    FeatureRamps.publishRemoteDaemonsFlag(enabled: false, flag: flag)
    #expect(!FileManager.default.fileExists(atPath: flag.path))
    #expect(!RemoteDaemons.isRampedOn(flag: flag))

    RemoteDaemons.$rampOverride.withValue(false) {
      #expect(!RemoteDaemons.isRampedOn)
    }
    RemoteDaemons.$rampOverride.withValue(true) {
      #expect(RemoteDaemons.isRampedOn)
    }
  }

  @Test
  func refreshMirrorsRemoteDaemonsFlagAsTheRampTurnsOnAndOff() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-daemons-refresh-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let codespaceFlag = root.appendingPathComponent("codespace-dials/multiplex.on")
    let nodFlag = root.appendingPathComponent("nod/ramp.on")
    let sessionNamingFlag = root.appendingPathComponent("session-naming.on")
    let remoteDaemonsFlag = root.appendingPathComponent("remote-daemons.on")

    let betaOnJSON = #"{ "features": { "remoteDaemons": { "beta": 100, "stable": 0 } } }"#
    await FeatureRamps.refresh(
      defaults: defaults,
      version: "0.1.91",
      codespaceMultiplexFlag: codespaceFlag,
      nodFlag: nodFlag,
      sessionNamingFlag: sessionNamingFlag,
      remoteDaemonsFlag: remoteDaemonsFlag,
      fetch: { try okResponse(for: $0, json: betaOnJSON) })
    #expect(!FileManager.default.fileExists(atPath: remoteDaemonsFlag.path))
    #expect(!RemoteDaemons.isRampedOn(flag: remoteDaemonsFlag))

    await FeatureRamps.refresh(
      defaults: defaults,
      version: "0.1.91-beta1",
      codespaceMultiplexFlag: codespaceFlag,
      nodFlag: nodFlag,
      sessionNamingFlag: sessionNamingFlag,
      remoteDaemonsFlag: remoteDaemonsFlag,
      fetch: { try okResponse(for: $0, json: betaOnJSON) })
    #expect(FileManager.default.fileExists(atPath: remoteDaemonsFlag.path))
    #expect(RemoteDaemons.isRampedOn(flag: remoteDaemonsFlag))

    let bothOffJSON = #"{ "features": { "remoteDaemons": { "beta": 0, "stable": 0 } } }"#
    await FeatureRamps.refresh(
      defaults: defaults,
      version: "0.1.91-beta1",
      codespaceMultiplexFlag: codespaceFlag,
      nodFlag: nodFlag,
      sessionNamingFlag: sessionNamingFlag,
      remoteDaemonsFlag: remoteDaemonsFlag,
      fetch: { try okResponse(for: $0, json: bothOffJSON) })
    #expect(!FileManager.default.fileExists(atPath: remoteDaemonsFlag.path))
    #expect(!RemoteDaemons.isRampedOn(flag: remoteDaemonsFlag))
  }

  @Test
  func killSwitchWorksFromCachedConfiguration() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-daemons-cache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let codespaceFlag = root.appendingPathComponent("codespace-dials/multiplex.on")
    let nodFlag = root.appendingPathComponent("nod/ramp.on")
    let sessionNamingFlag = root.appendingPathComponent("session-naming.on")
    let remoteDaemonsFlag = root.appendingPathComponent("remote-daemons.on")

    let betaOnJSON = #"{ "features": { "remoteDaemons": { "beta": 100, "stable": 0 } } }"#
    defaults.set(Data(betaOnJSON.utf8), forKey: FeatureRamps.configurationDefaultsKey)

    await FeatureRamps.refresh(
      defaults: defaults,
      version: "0.1.91-beta1",
      codespaceMultiplexFlag: codespaceFlag,
      nodFlag: nodFlag,
      sessionNamingFlag: sessionNamingFlag,
      remoteDaemonsFlag: remoteDaemonsFlag,
      fetch: { _ in throw URLError(.notConnectedToInternet) })
    #expect(FeatureRamps.isEnabled(.remoteDaemons, defaults: defaults, version: "0.1.91-beta1"))
    #expect(FileManager.default.fileExists(atPath: remoteDaemonsFlag.path))
    #expect(RemoteDaemons.isRampedOn(flag: remoteDaemonsFlag))

    let killSwitchJSON = #"{ "features": { "remoteDaemons": { "beta": 0, "stable": 0 } } }"#
    defaults.set(Data(killSwitchJSON.utf8), forKey: FeatureRamps.configurationDefaultsKey)

    await FeatureRamps.refresh(
      defaults: defaults,
      version: "0.1.91-beta1",
      codespaceMultiplexFlag: codespaceFlag,
      nodFlag: nodFlag,
      sessionNamingFlag: sessionNamingFlag,
      remoteDaemonsFlag: remoteDaemonsFlag,
      fetch: { _ in throw URLError(.notConnectedToInternet) })
    #expect(!FeatureRamps.isEnabled(.remoteDaemons, defaults: defaults, version: "0.1.91-beta1"))
    #expect(!FileManager.default.fileExists(atPath: remoteDaemonsFlag.path))
    #expect(!RemoteDaemons.isRampedOn(flag: remoteDaemonsFlag))
  }
}

/// `remote-daemons.trial`: the one file a person makes by hand.
@Suite
struct RemoteDaemonsTrialTests {
  private struct NoNetwork: Error {}

  private func withFolder(
    _ body: (_ flag: URL, _ trial: URL, _ refresh: (Int?) async throws -> Void) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-trial-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "gc-trial-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let flag = root.appendingPathComponent("remote-daemons.on")
    let trial = root.appendingPathComponent("remote-daemons.trial")
    try await body(flag, trial) { percent in
      await FeatureRamps.refresh(
        defaults: defaults, version: "0.2.0",
        codespaceMultiplexFlag: root.appendingPathComponent("multiplex"),
        nodFlag: root.appendingPathComponent("nod"),
        sessionNamingFlag: root.appendingPathComponent("naming"), remoteDaemonsFlag: flag,
        fetch: { request in
          guard let percent, let url = request.url,
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
          else { throw NoNetwork() }
          let json = #"{"features":{"remoteDaemons":{"beta":\#(percent),"stable":\#(percent)}}}"#
          return (Data(json.utf8), ok)
        })
    }
  }

  @Test(arguments: [0, 100, nil])
  func anAppLaunchLeavesItAlone(percent: Int?) async throws {
    try await withFolder { flag, trial, refresh in
      try Data("mine".utf8).write(to: trial)
      try await refresh(percent)
      #expect(try Data(contentsOf: trial) == Data("mine".utf8))
      #expect(RemoteDaemons.isRampedOn(flag: flag))

      try FileManager.default.removeItem(at: trial)
      try await refresh(percent)
      #expect(!FileManager.default.fileExists(atPath: trial.path))
      #expect(RemoteDaemons.isRampedOn(flag: flag) == (percent != 0))
    }
  }

  @Test
  func aTestsOwnAnswerStillWins() async throws {
    try await withFolder { flag, trial, _ in
      try Data().write(to: trial)
      #expect(
        !RemoteDaemons.$rampOverride.withValue(false) { RemoteDaemons.isRampedOn(flag: flag) })
    }
  }
}
