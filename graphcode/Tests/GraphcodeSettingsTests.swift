import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// The settings a human can change, and the file both the app and the daemon read them
/// from. The daemon is the process that builds a session's launch command, which is why
/// these live in `~/.graphcode/settings.json` rather than in the app's `UserDefaults`.
@Suite
struct GraphcodeSettingsTests {
  private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-settings-\(UUID().uuidString)", isDirectory: true)
      .appendingPathComponent("settings.json")
  }

  @Test
  func theDefaultsAreWhatWasHardcodedBefore() {
    let settings = GraphcodeSettings()
    #expect(settings.defaultBackend == .claudeCode)
    #expect(settings.defaultModelTier == .standard)
    #expect(settings.claudePermissionMode == .auto)
    #expect(settings.codexApprovals == .yolo)
    #expect(settings.copilotPermissions == .allowEverything)
    #expect(settings.copilotPreferredVersion.isEmpty)
    #expect(settings.briefsSessionsAboutTheGraph)
  }

  @Test
  func settingsRoundTripThroughTheFile() {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let settings = GraphcodeSettings(
      defaultBackend: .copilotCLI, defaultModelTier: .capable,
      codexApprovals: .unsandboxed, claudePermissionMode: .bypassPermissions,
      copilotPermissions: .ask, copilotPreferredVersion: "1.0.84-5",
      briefsSessionsAboutTheGraph: false,
      autoSelectsModel: true, showsActivityStrip: true, betaUpdates: true)

    #expect(GraphcodeSettingsStore.save(settings, to: url))
    #expect(GraphcodeSettingsStore.load(from: url) == settings)
  }

  @Test
  func defaultsAreCopiedIntoANewNodeDraft() {
    let settings = GraphcodeSettings(defaultBackend: .copilotCLI, defaultModelTier: .capable)
    #expect(settings.defaultBackend == .copilotCLI)
    #expect(settings.defaultModelTier == .capable)
    let draft = NodeDraft(
      title: "Ship", loopType: .goalBased, goal: GoalSpec(summary: "Tests pass"),
      backend: settings.defaultBackend, modelTier: settings.defaultModelTier)
    #expect(draft.backend == .copilotCLI)
    #expect(draft.modelTier == .capable)
  }

  @Test
  func aMissingOrCorruptFileFallsBackToDefaults() throws {
    // Refusing to start sessions because a preferences file didn't parse would be a far
    // worse failure than ignoring it.
    #expect(GraphcodeSettingsStore.load(from: temporaryURL()) == GraphcodeSettings())

    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "{ not json at all".write(to: url, atomically: true, encoding: .utf8)
    #expect(GraphcodeSettingsStore.load(from: url) == GraphcodeSettings())
  }

  /// A cache of text files that counts how often it decodes, and one file for it.
  private func withCachedFile(
    _ content: String,
    _ body: (DecodedFileCache<String>, URL, LockIsolated<Int>) throws -> Void
  ) throws {
    let url = temporaryURL()
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try content.write(to: url, atomically: true, encoding: .utf8)
    let decodes = LockIsolated(0)
    let cache = DecodedFileCache<String> { data in
      decodes.withValue { $0 += 1 }
      let text = String(decoding: data, as: UTF8.self)
      return text.hasPrefix("corrupt") ? nil : text
    }
    try body(cache, url, decodes)
  }

  @Test
  func anUnchangedFileIsDecodedOnce() throws {
    try withCachedFile("one") { cache, url, decodes in
      let other = url.deletingLastPathComponent().appendingPathComponent("other.json")
      try "two".write(to: other, atomically: true, encoding: .utf8)
      for _ in 0..<5 {
        #expect(cache.value(at: url) == "one")
        #expect(cache.value(at: other) == "two")
      }
      #expect(decodes.value == 2)
    }
  }

  @Test
  func everyKindOfChangeShowsOnTheNextRead() throws {
    try withCachedFile("one") { cache, url, _ in
      #expect(cache.value(at: url) == "one")

      try "two".write(to: url, atomically: true, encoding: .utf8)
      #expect(cache.value(at: url) == "two")

      try "three".write(to: url, atomically: false, encoding: .utf8)
      #expect(cache.value(at: url) == "three")

      let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]
      try "seven".write(to: url, atomically: false, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.modificationDate: try #require(modified)], ofItemAtPath: url.path)
      #expect(cache.value(at: url) == "seven")
    }
  }

  @Test
  func aFileThatCannotBeReadIsTriedAgain() throws {
    try withCachedFile("one") { cache, url, decodes in
      #expect(cache.value(at: url) == "one")

      try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
      #expect(cache.value(at: url) == nil)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      #expect(cache.value(at: url) == "one")

      try "corrupt".write(to: url, atomically: true, encoding: .utf8)
      let before = decodes.value
      #expect(cache.value(at: url) == nil)
      #expect(cache.value(at: url) == nil)
      #expect(decodes.value == before + 2)

      try FileManager.default.removeItem(at: url)
      #expect(cache.value(at: url) == nil)
      try "back".write(to: url, atomically: true, encoding: .utf8)
      #expect(cache.value(at: url) == "back")
    }
  }

  @Test
  func aLinkedFileIsFollowed() throws {
    try withCachedFile("one") { cache, url, _ in
      let link = url.deletingLastPathComponent().appendingPathComponent("link.json")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
      #expect(cache.value(at: link) == "one")
      try "seven".write(to: url, atomically: false, encoding: .utf8)
      #expect(cache.value(at: link) == "seven")
    }
  }

  @Test
  func readersNeverGoBackWhileTheFileIsBeingReplaced() throws {
    try withCachedFile("1000") { cache, url, _ in
      let wentBack = LockIsolated(0)
      DispatchQueue.concurrentPerform(iterations: 9) { worker in
        if worker == 0 {
          for version in 1001...1200 {
            try? "\(version)".write(to: url, atomically: true, encoding: .utf8)
          }
          return
        }
        var last = 0
        for _ in 0..<500 {
          let seen = cache.value(at: url).flatMap { Int($0) } ?? -1
          if seen < last { wentBack.withValue { $0 += 1 } }
          last = seen
        }
      }
      #expect(wentBack.value == 0)
      #expect(cache.value(at: url) == "1200")
    }
  }

  @Test
  func aHandEditAppliesToTheNextLoad() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(GraphcodeSettingsStore.save(GraphcodeSettings(mailroomEnabled: true), to: url))
    #expect(GraphcodeSettingsStore.load(from: url).mailroomEnabled)

    let edited = try String(contentsOf: url, encoding: .utf8)
      .replacingOccurrences(of: "\"mailroomEnabled\" : true", with: "\"mailroomEnabled\" : false")
    try edited.write(to: url, atomically: false, encoding: .utf8)
    #expect(!GraphcodeSettingsStore.load(from: url).mailroomEnabled)

    #expect(GraphcodeSettingsStore.setDefaultBackend(.codex, to: url))
    let loaded = GraphcodeSettingsStore.load(from: url)
    #expect(loaded.defaultBackend == .codex)
    #expect(!loaded.mailroomEnabled)
  }

  @Test
  func aFileFromAnotherVersionKeepsTheKeysItHas() throws {
    // A missing key takes its default rather than failing the whole read — otherwise
    // adding one field would silently revert every other setting.
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // `windowOpacity` is a *retired* key — graphcode used to apply it as
    // `NSWindow.alphaValue` and no longer has the setting at all. Every existing settings
    // file still carries it, so a file that has it must still load rather than throwing
    // and reverting everything else to defaults.
    try #"{"windowOpacity": 0.7, "claudePermissionMode": "dontAsk"}"#
      .write(to: url, atomically: true, encoding: .utf8)

    let loaded = GraphcodeSettingsStore.load(from: url)
    #expect(loaded.claudePermissionMode == .dontAsk)
    #expect(loaded.briefsSessionsAboutTheGraph)
    #expect(loaded.defaultBackend == .claudeCode)
    #expect(loaded.copilotPreferredVersion.isEmpty)
  }

  @Test
  func thePermissionSettingIsWhatReachesTheCommandLine() {
    let strict = GraphcodeSettings(claudePermissionMode: .manual, copilotPermissions: .ask)
    let claude = CLISessionBackendKind.claudeCode.launchArguments(
      prompt: "go", tier: .standard, settings: strict)
    #expect(Array(claude.prefix(2)) == ["--permission-mode", "manual"])

    let copilot = CLISessionBackendKind.copilotCLI.launchArguments(
      prompt: "go", tier: .standard, settings: strict)
    #expect(!copilot.contains("--allow-all-tools"))

    let loose = GraphcodeSettings(
      claudePermissionMode: .bypassPermissions, copilotPermissions: .allowEverything)
    // Emitted as `--yolo` — the same flag as `--allow-all`, under the name Copilot
    // itself promotes.
    #expect(
      CLISessionBackendKind.copilotCLI.launchArguments(
        prompt: "go", tier: .standard, settings: loose
      ).contains("--yolo"))

    // Autopilot rides on top of YOLO's permissions rather than replacing them (issue
    // #86) — both flags have to reach the command line, and the default stays plain
    // `--yolo`.
    let autopilot = GraphcodeSettings(copilotPermissions: .yoloAutopilot)
    let args = CLISessionBackendKind.copilotCLI.launchArguments(
      prompt: "go", tier: .standard, settings: autopilot)
    #expect(args.contains("--yolo") && args.contains("--autopilot"))
    #expect(GraphcodeSettings().copilotPermissions == .allowEverything)
  }

  @Test
  func everySpikedBackendIsOfferedAsADefault() {
    // Codex was withheld while it had no adapter — making it the default would have set
    // every new loop to something that never starts. It has one now (issue #1).
    #expect(
      CLISessionBackendKind.offerableAsDefault == [
        .claudeCode, .copilotCLI, .codex, .openCode, .pi, .antigravity,
      ])
    #expect(GraphcodeSettings(defaultBackend: .codex).defaultBackend == .codex)
  }

  @Test
  func planModeIsNotOfferedBecauseALoopInItWouldDoNothing() {
    // It's a real CLI mode, deliberately absent: a loop that produces a plan and changes
    // nothing would resolve having done no work.
    #expect(
      !GraphcodeSettings.ClaudePermissionMode.allCases.contains {
        $0.rawValue == "plan"
      })
  }
}
