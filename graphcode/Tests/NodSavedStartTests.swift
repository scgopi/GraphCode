import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Where a model that was picked or saved must not reach, and what Settings says of it.
@MainActor
@Suite(.serialized)
struct NodSavedStartTests {
  private func launch(_ node: LoopNode, _ nod: NodSettings, onHost: Bool) -> [String] {
    var settings = GraphcodeSettings()
    settings.nod = nod
    let arguments = NodAvailability.$hostOverride.withValue(onHost) {
      ZmxSessionLauncher.nodArguments(forNode: node, projectPath: nil, settings: settings)
    }
    return ["--engine", "--model", "--level"].map { flag in
      arguments.firstIndex(of: flag).map { arguments[$0 + 1] } ?? "-"
    }
  }

  private func loop(_ pick: NodPick?, lineage: LoopLineage? = nil) -> LoopNode {
    var node = LoopNode(title: "Relay", loopType: .goalBased, backend: .nod)
    node.nodPick = pick
    node.lineage = lineage
    return node
  }

  // MARK: On a host

  @Test
  func aPickOfAnotherProviderCountsAsNoneOnAHost() {
    let node = loop(NodPick(engine: .claudeAgentSDK, model: "opus", level: .high))
    var nod = NodSettings(engine: .copilotSDK, modelsByLoopType: ["goalBased": "gpt-6-sol"])
    #expect(launch(node, nod, onHost: false) == ["claude", "opus", "high"])
    #expect(launch(node, nod, onHost: true) == ["copilot", "gpt-6-sol", "-"])
    nod.setDefault("haiku", on: .claudeAgentSDK, for: .goalBased)
    nod.rememberPick("sonnet", on: .claudeAgentSDK)
    #expect(launch(loop(nil), nod, onHost: true) == ["copilot", "gpt-6-sol", "-"])
    #expect(launch(loop(nil), NodSettings(), onHost: true) == ["copilot", "-", "-"])
  }

  @Test
  func aCopilotPickIsKeptOnAHost() {
    let node = loop(NodPick(engine: .copilotSDK, model: "gpt-5.5", level: .low))
    #expect(launch(node, NodSettings(), onHost: true) == ["copilot", "gpt-5.5", "low"])
  }

  @Test
  func aForkOfAnotherProvidersChatStartsOnCopilotOnAHost() {
    func fork(_ engine: NodEngine, _ model: String) -> LoopNode {
      loop(
        nil,
        lineage: LoopLineage(
          kind: .fork, sourceNodeID: UUID(), startsOn: NodPick(engine: engine, model: model)))
    }
    #expect(launch(fork(.claudeAgentSDK, "opus"), NodSettings(), onHost: true)[0] == "copilot")
    #expect(launch(fork(.claudeAgentSDK, "opus"), NodSettings(), onHost: true)[1] == "-")
    #expect(launch(fork(.copilotSDK, "gpt-5.5"), NodSettings(), onHost: true)[1] == "gpt-5.5")
  }

  @Test
  func theFormOffersOnlyCopilotForAProjectOnAHost() {
    let field = NodDraftModelField(
      pick: .constant(nil), start: NodSettings(engine: .copilotSDK).start(for: .goalBased),
      settings: NodSettings(engine: .copilotSDK), loopType: .goalBased, isOnHost: true)
    let picker = NodModelPicker(facts: field.facts)
    #expect(picker.tabs == [.favorites, .provider(.copilotSDK)])
    #expect(!picker.rows.isEmpty)
    #expect(picker.foot.newLoops == nil, "it would be saved for this Mac")
  }

  // MARK: In Settings

  private func row(_ nod: NodSettings, _ loopType: LoopType) -> String? {
    NodSavedStartOption.all(for: loopType, in: nod)
      .first { $0.start == nod.saved(for: loopType) }?.title
  }

  @Test
  func theRowNamesWhatReallyStarts() {
    var nod = NodSettings(modelsByLoopType: ["goalBased": "opus"])
    #expect(row(nod, .goalBased) == "Opus")
    #expect(row(nod, .sketch) == "Not chosen: Sonnet")
    nod.setDefault("gpt-6-sol", level: .high, on: .copilotSDK, for: .goalBased)
    #expect(row(nod, .goalBased) == "GitHub Copilot, GPT-6 Sol, High")
    #expect(nod.start(for: .goalBased).engine == .copilotSDK)
    nod.setDefault("opus", level: .high, on: .claudeAgentSDK, for: .goalBased)
    #expect(row(nod, .goalBased) == "Opus, High")
    nod.setDefault("gone", on: .codex, for: .sketch)
    #expect(row(nod, .sketch)?.hasPrefix("Codex, ") == true)
    #expect(row(nod, .sketch)?.hasSuffix(", not offered at the moment") == true)
  }

  @Test
  func theRowCanBePutBack() {
    var nod = NodSettings(modelsByLoopType: ["goalBased": "opus"])
    nod.setDefault("gpt-6-sol", level: .high, on: .copilotSDK, for: .goalBased)
    nod.setDefault("gpt-6-sol", on: .copilotSDK, for: .sketch)

    nod.setSaved(NodPick(engine: .claudeAgentSDK, model: "opus"), for: .goalBased)
    #expect(row(nod, .goalBased) == "Opus")
    #expect(nod.start(for: .goalBased).engine == .claudeAgentSDK)
    #expect(nod.start(for: .goalBased).level == nil)
    nod.setSaved(nil, for: .goalBased)
    #expect(row(nod, .goalBased) == "Not chosen: Sonnet")
    #expect(nod.start(for: .goalBased).reason == .nobodyChose)
    #expect(nod.start(for: .sketch).engine == .copilotSDK, "the other rows stay")
  }

  // MARK: When the app starts

  @Test
  func theAnnouncementDoesNotWaitForClaudesModels() async {
    let (announced, tell) = AsyncStream<Void>.makeStream()
    let wasFirst = LockIsolated(false)
    let store = TestStore(initialState: AppFeature.State()) {
      Reduce<AppFeature.State, AppFeature.Action> { _, _ in
        AppFeature.refresh(
          ramps: {}, announce: { tell.finish() },
          claudeModels: {
            await withTaskGroup(of: Bool.self) { group in
              group.addTask {
                for await _ in announced {}
                return !Task.isCancelled
              }
              group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
              }
              let isAnnounced = await group.next() == true
              wasFirst.setValue(isAnnounced)
              group.cancelAll()
            }
          })
      }
    }
    store.exhaustivity = .off
    await store.send(.checkForUpdatesInBackground)
    await store.finish(timeout: .seconds(10))
    #expect(wasFirst.value)
  }

  @Test
  func anotherRuntimeIsAskedHoweverOldItIs() async throws {
    let before = NodModelCatalog.discoveredClaudeModels
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-claude-\(UUID().uuidString)")
    defer {
      NodModelCatalog.discoveredClaudeModels = before
      try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let (binary, list) = (folder.appendingPathComponent("nod"), folder.appendingPathComponent("l"))
    let asked = LockIsolated(0)
    func install(_ contents: String, built: TimeInterval) throws {
      try Data(contents.utf8).write(to: binary)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: built)], ofItemAtPath: binary.path)
    }
    func start(answer: String? = #"{"models":[{"id":"opus","name":"Opus"}]}"#) async {
      await NodModelDiscovery.refreshClaude(from: binary, into: list) {
        asked.withValue { $0 += 1 }
        return answer.map { Data($0.utf8) }
      }
    }
    try install("one", built: 2_000)
    await start()
    await start()
    #expect(asked.value == 1, "the same runtime is asked once")
    try install("two", built: 1_000)
    await start(answer: nil)
    #expect(asked.value == 2, "built earlier, installed later")
    await start()
    await start()
    #expect(asked.value == 3, "no answer is asked for again, an answer is kept")
  }
}
