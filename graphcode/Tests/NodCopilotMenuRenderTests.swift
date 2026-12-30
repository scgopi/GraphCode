import AppKit
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws Copilot's list, into the folder of the other pictures of Nod.
@MainActor
@Suite
struct NodCopilotMenuRenderTests {
  @Test(arguments: [false, true])
  func copilotsListIsDrawn(isNarrow: Bool) async throws {
    let models = NodModelCatalog.models(for: .copilotSDK)
    let offer = NodEngineOffer(
      engine: .copilotSDK, status: .signedIn, models: models,
      newModels: ["claude-opus-5.5", "gpt-6-sol"])
    let facts = NodPickerFacts(
      offers: [offer], engine: .copilotSDK, model: "claude-opus-5.5",
      modelName: "Claude Opus 5.5", picked: nil)
    let size = CGSize(width: NodModelPickerView.size(isNarrow: isNarrow).width, height: 1240)
    let view = NodModelPickerView(
      model: NodPickerModel(facts: facts), isNarrow: isNarrow, height: size.height)
    let host = NSHostingView(
      rootView: view.background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "copilot-models\(isNarrow ? "-narrow" : "").png"))
  }
}
