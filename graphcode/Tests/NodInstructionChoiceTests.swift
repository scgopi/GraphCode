import AppKit
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
@Suite struct NodInstructionChoiceTests {
  private func again(_ settings: NodSettings) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: JSONEncoder().encode(settings))
  }

  private func decode(_ json: String) throws -> NodSettings {
    try JSONDecoder().decode(NodSettings.self, from: Data(json.utf8))
  }

  @Test
  func nobodyChoseAndAllAreOn() throws {
    for json in [
      "{}", #"{"modelsByLoopType":{"instructions/claude":"perhaps"}}"#,
      #"{"modelsByLoopType":7}"#,
    ] {
      let settings = try decode(json)
      #expect(NodInstructionSource.allCases.allSatisfy { settings.loads($0) })
    }
  }

  @Test
  func aChoiceIsKeptAndOneTakenBackLeavesNothing() throws {
    var settings = NodSettings()
    settings.setLoads(.claude, false)
    settings.setLoads(.codex, false)
    settings.modelsByLoopType = ["goalBased": "m"]
    let kept = try again(settings)
    #expect(kept == settings)
    #expect(!kept.loads(.claude) && !kept.loads(.codex) && kept.loads(.project))
    #expect(kept.modelsByLoopType == ["goalBased": "m"])
    settings.setLoads(.claude, true)
    settings.setLoads(.codex, true)
    #expect(settings.instructions.isEmpty)
  }

  /// Releases up to 0.1.94-beta10 write back every `x/y` they find among the models, and drop
  /// any other key they do not know.
  @Test
  func itStandsWhereAnEarlierReleaseKeepsIt() throws {
    var settings = NodSettings()
    settings.setLoads(.project, false)
    let object = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    #expect(object["modelsByLoopType"] as? [String: String] == ["instructions/project": "off"])
    #expect(object["instructions"] == nil)
    #expect(
      try again(decode(#"{"modelsByLoopType":{"instructions/later":"off"}}"#)).instructions
        == ["later": "off"])
  }

  @Test
  func aHostGetsTheChoiceAndNoUnknownWords() throws {
    var settings = try decode(#"{"modelsByLoopType":{"instructions/later":"hunter2"}}"#)
    settings.setLoads(.copilot, false)
    let sent = HostNodSettings(settings)
    #expect(sent.instructions == ["copilot": "off"])
    #expect(!sent.onAHost.loads(.copilot) && sent.onAHost.loads(.claude))
  }

  private static let answer = """
    {"instructions":[
    {"source":"graphcode","path":"HOME/.graphcode/AGENTS.md","isThere":false,"problems":[]},
    {"source":"claude","path":"HOME/.claude/CLAUDE.md","isThere":true,"problems":[
    {"path":"HOME/notes/style.md","problem":"Not used: it cannot be read.","isUnused":true}]},
    {"source":"copilot","path":"HOME/.copilot/copilot-instructions.md","isThere":true,"problems":[
    {"path":"HOME/.copilot/copilot-instructions.md",
    "problem":"Too long: only the first 38,112 characters are used."}]},
    {"source":"codex","path":"HOME/.codex/AGENTS.md","isThere":true,"problems":[]},
    {"source":"gemini","path":"HOME/.gemini/GEMINI.md","isThere":false,"problems":[]}]}
    """.replacingOccurrences(of: "HOME", with: NSHomeDirectory())

  private var files: [NodInstructionFile] { NodInstructionFile.parse(Data(Self.answer.utf8)) }

  @Test
  func theProblemsAreToldInSettings() {
    #expect(files.count == 5)
    #expect(files[0].notes == ["File not found"])
    #expect(files[1].notes == ["~/notes/style.md: Not used: it cannot be read."])
    #expect(files[2].notes == ["Too long: only the first 38,112 characters are used."])
    #expect(files[3].notes == [])
    #expect(NodInstructionFile.parse(Data("no answer".utf8)).isEmpty)
    #expect(NodInstructionFile.short("/Volumes/x/AGENTS.md") == "/Volumes/x/AGENTS.md")
  }

  @Test
  func theNewOnesAreShownOnlyWhereTheyAre() {
    let usual: [NodInstructionSource] = [.graphcode, .claude, .copilot, .project]
    #expect(NodInstructionsSection.shown([]) == usual)
    #expect(
      NodInstructionsSection.shown(files)
        == [.graphcode, .claude, .copilot, .codex, .project])
    var both = files
    both[4].isThere = true
    #expect(NodInstructionsSection.shown(both) == NodInstructionSource.allCases)
    #expect(NodInstructionSource.codex.onlyWith == .codex)
    #expect(NodInstructionSource.gemini.onlyWith == .antigravity)
  }

  @Test
  func theChatDoesNotNameThem() {
    var log = NodLog()
    log.add(
      "sessionStarted",
      [
        "engine": "claude", "model": "m", "conversationID": "c", "resumed": true,
        "instructions": [["path": "/Users/ann/.claude/CLAUDE.md", "problem": "Too long"]],
      ])
    log.add("turnStarted", ["turn": 1, "origin": "user"])
    let input = NodRowInput(
      transcript: log.transcript, hasAfterTurn: false, style: NodMarkdownStyle())
    #expect(
      !NodRowBuilder().allRows(input).contains {
        if case .note = $0.content { true } else { false }
      })
  }

  @Test
  func pictures() async throws {
    let files = files
    try await draw("instructions-usual", files, NodSettings())
    var changed = NodSettings()
    changed.setLoads(.claude, false)
    changed.setLoads(.codex, false)
    var off = files
    off[4].isThere = true
    off[4].problems = [
      .init(path: off[4].path, problem: "Not used: the files before it are too long.")
    ]
    off[1].problems = []
    off[1].note = "Helpers that Copilot starts still get this file."
    try await draw("instructions-changed", off, changed)
    try await draw("instructions-narrow", off, changed, width: 460)
    try await draw("instructions-no-answer", [], NodSettings())
  }

  private func draw(
    _ name: String, _ files: [NodInstructionFile], _ settings: NodSettings, width: CGFloat = 640
  ) async throws {
    let box = NodSetupRenderTests.Box()
    box.settings = settings
    let pane = NodSettingsPane(
      settings: Binding(get: { box.settings }, set: { box.settings = $0 }),
      setup: NodSetupRenderTests.setupModel(engine: .claudeAgentSDK), mcpServers: [.graphcode],
      readInstructions: { files })
    let size = CGSize(width: width, height: 1500)
    let host = NSHostingView(
      rootView: pane.frame(width: size.width, height: size.height)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(500))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let folder = NodSetupRenderTests.directory
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(name).png"))
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
  }
}
