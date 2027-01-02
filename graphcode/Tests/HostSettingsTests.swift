import Foundation
import Testing

@testable import GraphcodeKit

/// The settings a Mac sends for the loops a host's daemon runs: which go, what the host makes
/// of them, and that no gap ever allows more than the person did.
@Suite
struct HostSettingsTests {
  private static let staysOnTheMac: Set<String> = [
    "defaultModelTier", "worktreePolicies", "showsActivityStrip", "betaUpdates",
    "keepsMacAwakeWhileLoopsRun", "keepsLinuxHostsUpToDate",
    "searchesChats",
  ]
  private static let nodStaysOnTheMac: Set<String> = [
    "engine", "olderEngine", "tokenCap", "shellAllowlist", "projectAllowlists",
    "disabledMCPServers", "unrecognizedEngine", "lastPicked", "loopEngine",
    "savedStarts", "savedContexts",
  ]
  private static let nodSent: Set<String> = Set(nodModels).union([
    "shell", "network", "editsInWorktree", "editsOutsideWorktree", "messagesOtherLoops",
    "spendCapUSD", "levelsByLoopType", "contextsByLoopType", "instructions",
  ])
  /// Those of GitHub Copilot, out of `choicesByEngine`.
  private static let nodModels = ["modelsByLoopType", "compositeChildModel", "goalEvaluatorModel"]
  private static let sent = Set(HostSettings.CodingKeys.allCases.map(\.rawValue))

  private var chosen: GraphcodeSettings {
    GraphcodeSettings(
      defaultBackend: .codex, codexApprovals: .workspace, openCodePermissions: .ask,
      piProjectTrust: .ask, antigravityPermissions: .auto, claudePermissionMode: .acceptEdits,
      copilotPermissions: .allowTools, copilotPreferredVersion: "1.2.3-beta.4",
      briefsSessionsAboutTheGraph: false, autoSelectsModel: true, summarisesLoops: true,
      summaryUsesModel: true, visualisesSummaries: true, daemonHeartbeatEnabled: true,
      mailroomEnabled: false, endsResolvedSessionsAfterMinutes: 45)
  }

  private var permissive: GraphcodeSettings {
    GraphcodeSettings(
      codexApprovals: .yolo, openCodePermissions: .auto, piProjectTrust: .approve,
      antigravityPermissions: .skipPermissions, claudePermissionMode: .bypassPermissions,
      copilotPermissions: .yoloAutopilot)
  }

  private func fields(of value: Any) -> Set<String> {
    Set(Mirror(reflecting: value).children.compactMap(\.label))
  }

  private func decode(_ json: String) throws -> HostSettings {
    try JSONDecoder().decode(HostSettings.self, from: Data(json.utf8))
  }

  private func isStrictest(_ settings: GraphcodeSettings) -> Bool {
    settings.claudePermissionMode == .manual && settings.copilotPermissions == .ask
      && settings.codexApprovals == .ask && settings.openCodePermissions == .ask
      && settings.piProjectTrust == .ask && settings.antigravityPermissions == .ask
  }

  private func withDirectory(host: Bool = true, _ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hst-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    if host { try Data().write(to: RemoteDaemons.hostMark(in: directory)) }
    try body(directory)
  }

  // MARK: - What goes

  /// A new setting fails here until somebody decides: add it to `HostSettings`, or to the
  /// lists above and to the table in `investigation/contracts/remote-daemons-phase3.md`.
  @Test
  func everySettingIsInOneList() {
    let all = fields(of: GraphcodeSettings())
    #expect(all.subtracting(Self.sent).subtracting(Self.staysOnTheMac) == [])
    #expect(Self.sent.intersection(Self.staysOnTheMac) == [])
    #expect(Self.staysOnTheMac.subtracting(all) == [])
    #expect(Self.sent.subtracting(all) == ["namesSessions"])
    #expect(
      fields(of: NodSettings()).subtracting(["choicesByEngine"])
        == Self.nodStaysOnTheMac.union(Self.nodSent)
        .subtracting(Self.nodModels + ["levelsByLoopType", "contextsByLoopType"]))
    #expect(fields(of: HostNodSettings(NodSettings())) == Self.nodSent)
    #expect(fields(of: HostSettings()) == Self.sent.union(["misread"]))
  }

  @Test
  func whatIsSentAndNothingElseReachesTheHost() throws {
    var mac = chosen
    mac.nod.shellAllowlist = ["curl -H token=hunter2"]
    mac.nod.disabledMCPServers = ["hunter2-server"]
    mac.nod.modelsByLoopType = ["goalBased": "hunter2-model"]
    mac.worktreePolicies = ["/Users/hunter2/work": WorktreeHygienePolicy()]
    mac.betaUpdates = true
    let data = try JSONEncoder().encode(HostSettings(mac, namesSessions: true))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == Self.sent.subtracting(["nod"]))
    #expect(!String(decoding: data, as: UTF8.self).contains("hunter2"))

    let applied = try JSONDecoder().decode(HostSettings.self, from: data).applied(to: permissive)
    #expect(applied.settings == chosen)
    #expect(applied.unusable == [])
    #expect(applied.strict == [])
  }

  @Test
  func theSizeSavedWithACopilotModelGoesAlong() throws {
    var mac = GraphcodeSettings()
    mac.nod.setDefault(
      "claude-opus-5.5", level: .high, context: .long, on: .copilotSDK, for: .goalBased)
    let data = try JSONEncoder().encode(HostSettings(mac, namesSessions: true, hasNod: true))
    let host = try JSONDecoder().decode(HostSettings.self, from: data)
      .applied(to: GraphcodeSettings()).settings.nod
    #expect(
      host.saved(for: .goalBased)
        == NodPick(engine: .copilotSDK, model: "claude-opus-5.5", level: .high, context: .long))
    #expect(host.saved(for: .timeBased)?.context == nil)
  }

  @Test
  func withNodOnItsRulesGoAndItsListsStay() throws {
    var mac = chosen
    mac.nod.shellAllowlist = ["curl -H token=hunter2"]
    mac.nod.projectAllowlists = ["/Users/hunter2": ["make"]]
    mac.nod.disabledMCPServers = ["hunter2-server"]
    mac.nod.shell = .never
    mac.nod.messagesOtherLoops = .send
    mac.nod.modelsByLoopType = ["goalBased": "hunter2-model"]
    let settings = HostSettings(mac, namesSessions: true, hasNod: true)
    let text = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
    #expect(!text.contains("hunter2"))
    #expect(settings.withoutNod == HostSettings(mac, namesSessions: true))

    var own = GraphcodeSettings()
    own.nod.shell = .always
    own.nod.shellAllowlist = ["make *"]
    let applied = try JSONDecoder().decode(HostSettings.self, from: Data(text.utf8))
      .applied(to: own)
    #expect(applied.unusable == [])
    #expect(applied.settings.nod.engine == .copilotSDK)
    #expect(applied.settings.nod.shell == .never)
    #expect(applied.settings.nod.messagesOtherLoops == .send)
    #expect(applied.settings.nod.shellAllowlist == ["make *"])

    mac.nod.setDefault("gpt-6-sol", on: .copilotSDK, for: .goalBased)
    mac.nod.setDefault("gpt-6.1-sol", on: .codex, for: .turnBased)
    for engine in NodEngine.allCases {
      mac.nod.engine = engine
      #expect(
        HostSettings(mac, namesSessions: true, hasNod: true).nod?.modelsByLoopType
          == ["goalBased": "gpt-6-sol"])
    }
  }

  @Test
  func whatWasPickedLastOnAHostDoesNotWinOverItsMac() throws {
    var own = GraphcodeSettings()
    own.nod.rememberPick("opus", on: .claudeAgentSDK)
    let nod = try decode(#"{"nod":{}}"#).applied(to: own).settings.nod
    #expect(nod.start(for: .goalBased).engine == .copilotSDK)
  }

  @Test
  func aNodRuleThatIsMissingOrUnknownIsStrict() throws {
    var own = GraphcodeSettings()
    own.nod = NodSettings(
      shell: .always, network: .always, editsOutsideWorktree: .always, messagesOtherLoops: .send)
    let json = #"{"nod":{"shell":"sometimes","network":3,"messagesOtherLoops":"sometimes"}}"#
    let nod = try decode(json).applied(to: own).settings.nod
    #expect(nod.shell == .ask)
    #expect(nod.network == .ask)
    #expect(nod.editsInWorktree == .reviewHunks)
    #expect(nod.editsOutsideWorktree == .never)
    #expect(nod.messagesOtherLoops == .draftForMe)
  }

  @Test
  func messagesGoOutOnAHostWhoseMacHasNoRuleForThem() throws {
    var own = GraphcodeSettings()
    own.nod.messagesOtherLoops = .never
    let nod = try decode(#"{"nod":{"spendCapUSD":-1}}"#).applied(to: own).settings.nod
    #expect(nod.messagesOtherLoops == .send)
    #expect(nod.spendCapUSD == 0)
  }

  @Test
  func aHostHasNodOnlyWhileItsMacSaysSo() throws {
    try withDirectory { directory in
      let file = HostSettingsFile(directory: directory)
      #expect(file.hasNod == false)
      try file.save(HostSettings(chosen, namesSessions: false, hasNod: true))
      #expect(file.hasNod == true)
      try file.save(HostSettings(chosen, namesSessions: false))
      #expect(file.hasNod == false)
    }
    try withDirectory(host: false) { directory in
      let file = HostSettingsFile(directory: directory)
      try file.save(HostSettings(chosen, namesSessions: false, hasNod: true))
      #expect(file.hasNod == nil)
    }
  }

  @Test
  func theDefaultAgentStaysTheHostsOwnWhenItIsNod() throws {
    let json = #"{"defaultBackend":"nod"}"#
    let own = GraphcodeSettings(defaultBackend: .codex)
    #expect(try decode(json).applied(to: own).settings.defaultBackend == .codex)
    #expect(try decode(json).applied(to: own).unusable == ["defaultBackend"])
    #expect(HostSettings(chosen, namesSessions: false).defaultBackend == "codex")
  }

  // MARK: - Gaps

  @Test
  func aPermissionThatIsMissingOrUnknownIsTheStrictest() throws {
    let all: Set<CLISessionBackendKind> = [
      .claudeCode, .copilotCLI, .codex, .openCode, .pi, .antigravity,
    ]
    let nothing = HostSettings().applied(to: permissive)
    #expect(isStrictest(nothing.settings))
    #expect(nothing.strict == all)
    #expect(nothing.unusable == [])

    let unknown = try decode(
      #"""
      {"claudePermissionMode":"fromTheFuture","copilotPermissions":7,"codexApprovals":null,
       "openCodePermissions":["auto"],"piProjectTrust":"","antigravityPermissions":true,
       "summarisesLoops":true}
      """#
    ).applied(to: permissive)
    #expect(isStrictest(unknown.settings))
    #expect(unknown.strict == all)
    #expect(unknown.settings.summarisesLoops)

    let one = try decode(#"{"codexApprovals":"yolo"}"#).applied(to: permissive)
    #expect(one.settings.codexApprovals == .yolo)
    #expect(one.settings.claudePermissionMode == .manual)
    #expect(one.strict == all.subtracting([.codex]))
  }

  @Test
  func anotherValueThatIsMissingOrUnusableLeavesTheHostsOwn() throws {
    var own = GraphcodeSettings()
    own.copilotPreferredVersion = "1.0.0"
    own.endsResolvedSessionsAfterMinutes = 30
    own.mailroomEnabled = false
    let applied = try decode(
      #"""
      {"copilotPreferredVersion":"1; rm -rf ~","endsResolvedSessionsAfterMinutes":10081,
       "mailroomEnabled":"yes","fromTheFuture":{"a":1}}
      """#
    ).applied(to: own)
    #expect(applied.settings.copilotPreferredVersion == "1.0.0")
    #expect(applied.settings.endsResolvedSessionsAfterMinutes == 30)
    #expect(!applied.settings.mailroomEnabled)
    #expect(
      applied.unusable == ["copilotPreferredVersion", "endsResolvedSessionsAfterMinutes"])
    #expect(try decode(#"{"mailroomEnabled":"yes"}"#).misread == ["mailroomEnabled"])
    for text in ["-g", "1.0 2.0", "1\n2", "$(x)", String(repeating: "1", count: 65)] {
      var settings = HostSettings()
      settings.copilotPreferredVersion = text
      #expect(settings.applied(to: own).settings.copilotPreferredVersion == "1.0.0")
    }
    var long = GraphcodeSettings()
    long.endsResolvedSessionsAfterMinutes = 99_999
    #expect(HostSettings(long, namesSessions: false).endsResolvedSessionsAfterMinutes == 10080)
  }

  // MARK: - On the host

  @Test
  func aHostUsesWhatItsMacSentAndKeepsItsOwnFile() throws {
    try withDirectory { directory in
      let own = directory.appendingPathComponent("settings.json")
      #expect(GraphcodeSettingsStore.save(permissive, to: own))
      let bytes = try Data(contentsOf: own)

      // Before anything arrived: nobody's choice is known.
      let file = HostSettingsFile(directory: directory)
      #expect(isStrictest(GraphcodeSettingsStore.load(from: own)))
      #expect(file.strictReason(for: .codex)?.contains("Codex") == true)

      try file.save(HostSettings(chosen, namesSessions: true))
      #expect(GraphcodeSettingsStore.load(from: own) == chosen)
      #expect(file.namesSessions == true)
      #expect(file.strictReason(for: .codex) == nil)
      #expect(try Data(contentsOf: own) == bytes)

      #expect(GraphcodeSettingsStore.setDefaultBackend(.pi, to: own))
      var expected = permissive
      expected.defaultBackend = .pi
      #expect(GraphcodeSettingsStore.loadOwn(from: own) == expected)

      for damage in [Data("{".utf8), Data(count: HostSettings.maxBytes + 1)] {
        try damage.write(to: file.url)
        #expect(isStrictest(GraphcodeSettingsStore.load(from: own)))
        #expect(file.strictReason(for: .claudeCode) != nil)
      }
    }
  }

  @Test
  func aMachineThatIsNoHostNeverLooksAtIt() throws {
    try withDirectory(host: false) { directory in
      let own = directory.appendingPathComponent("settings.json")
      #expect(GraphcodeSettingsStore.save(permissive, to: own))
      let file = HostSettingsFile(directory: directory)
      try file.save(HostSettings(chosen, namesSessions: true))
      #expect(GraphcodeSettingsStore.load(from: own) == permissive)
      #expect(file.namesSessions == nil)
      #expect(file.strictReason(for: .codex) == nil)
    }
  }

  @Test
  func settingsTooLargeToBeRealAreNotKept() throws {
    try withDirectory { directory in
      let file = HostSettingsFile(directory: directory)
      try file.save(HostSettings(chosen, namesSessions: false))
      let before = try Data(contentsOf: file.url)
      var large = HostSettings()
      large.codexApprovals = String(repeating: "x", count: HostSettings.maxBytes)
      #expect(throws: HostSettingsFile.SaveError.tooLarge) { try file.save(large) }
      #expect(try Data(contentsOf: file.url) == before)
    }
  }
}
