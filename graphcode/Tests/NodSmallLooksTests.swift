import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Looks that were wrong once, measured in the drawn picture.
@MainActor
@Suite(.serialized)
struct NodSmallLooksTests {
  private struct Picture {
    let rep: NSBitmapImageRep
    var scale: CGFloat { CGFloat(rep.pixelsWide) / rep.size.width }

    /// How bright the brightest point is, from 0 to 1.
    func light(_ area: CGRect) -> CGFloat {
      var most: CGFloat = 0
      for y in stride(from: Int(area.minY * scale), to: Int(area.maxY * scale), by: 1) {
        for x in stride(from: Int(area.minX * scale), to: Int(area.maxX * scale), by: 1) {
          most = max(
            most, rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0)
        }
      }
      return most
    }

    /// Where the first bright point of each line of points stands, of those that have one.
    func starts(_ area: CGRect, brighterThan limit: CGFloat) -> [CGFloat] {
      stride(from: area.minY, to: area.maxY, by: 1 / scale).compactMap { y in
        stride(from: area.minX, to: area.maxX, by: 1 / scale).first { x in
          (rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)?
            .brightnessComponent ?? 0) > limit
        }
      }
    }
  }

  private func draw(_ name: String, _ size: CGSize, _ view: some View) async throws -> Picture {
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let folder = NodSetupRenderTests.directory
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "small-\(name).png"))
    return Picture(rep: rep)
  }

  @Test
  func aMainButtonThatCannotBePressedIsNotBright() async throws {
    let buttons = HStack(spacing: 0) {
      Button("Send reply") {}.disabled(true).frame(width: 150)
      Button("Send reply") {}.frame(width: 150)
    }
    .buttonStyle(NodButtonStyle(weight: .primary))
    let picture = try await draw("send-reply", CGSize(width: 300, height: 60), buttons)
    #expect(picture.light(CGRect(x: 150, y: 0, width: 150, height: 60)) > 0.9)
    #expect(picture.light(CGRect(x: 0, y: 0, width: 150, height: 60)) < 0.7)
  }

  @Test
  func theWayToTheLatestIsDrawnWithinItsShape() async throws {
    let list = NodListModel()
    list.isAtBottom = false
    let store = Store(
      initialState: NodChatFeature.State(
        nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    ) { NodChatFeature() }
    let button = NodJumpToLatest(store: store, list: list)
    let ideal = NSHostingView(rootView: button).fittingSize
    let picture = try await draw(
      "latest", CGSize(width: ideal.width + 40, height: ideal.height + 40), button)
    // The ends of a capsule touch its left and right side in one point only, at half its height.
    let left = picture.starts(
      CGRect(x: 0, y: 20, width: 60, height: ideal.height - 10), brighterThan: 0.2)
    let first = try #require(left.min())
    #expect(first >= 20)
    #expect(left.filter { $0 < first + 0.5 }.count <= 16)
  }

  @Test
  func aWaitingMessageWithoutACardStandsAtTheLeft() async throws {
    let text = "[graphcode] Relay: the tests pass on my side, you can merge."
    var log = NodLog(startingAt: Date())
    log.session(engine: "antigravity")
    log.add("turnStarted", ["turn": 1, "origin": "user"])
    log.say("The relay saves before it answers.", turn: 1, id: "m1")
    log.endTurn(1)
    log.user(text, id: "loop1")
    log.add(
      "queueChanged",
      [
        "items": [], "waitsBecause": "stopped",
        "forPerson": [
          ["id": "loop1", "text": text, "attachments": [], "held": false] as [String: Any]
        ],
      ])
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .goalBased)
    state.transcript = log.transcript
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
    }
    let pane = NodChatPaneView(store: store, projectName: "graphcode")
      .environment(\.nodGraphSlots, NodGraphSlots(loops: { _ in [] }))
    let picture = try await draw("waiting-mail", CGSize(width: 940, height: 460), pane)
    let starts = picture.starts(
      CGRect(x: 0, y: 40, width: 940, height: 280), brighterThan: 0.45)
    // In points, as displays differ. The answer above alone has 13, and with the heading 25.
    #expect(CGFloat(starts.count) / picture.scale > 30)
    // Some lines of points only touch the top or the tail of a later letter.
    #expect(starts.filter { $0 < 140 }.count * 3 > starts.count * 2)
  }

  @Test
  func headingsAreInLineWithTheWordsAboutThePlan() async throws {
    let offer = NodEngineOffer(
      engine: .copilotSDK, status: .signedIn, models: NodModelCatalog.models(for: .copilotSDK))
    let facts = NodPickerFacts(
      offers: [offer], engine: .copilotSDK, model: "claude-opus-5.5",
      modelName: "Claude Opus 5.5", picked: nil)
    let size = CGSize(width: NodModelPickerView.size(isNarrow: true).width, height: 640)
    let picker = NodModelPickerView(
      model: NodPickerModel(facts: facts), isNarrow: true, height: size.height)
    let picture = try await draw("headings", size, picker)
    let plan = picture.starts(CGRect(x: 8, y: 98, width: 100, height: 18), brighterThan: 0.4).min()
    let newest = picture.starts(CGRect(x: 8, y: 156, width: 100, height: 18), brighterThan: 0.4)
      .min()
    #expect(abs(try #require(plan) - #require(newest)) <= 1.5)
  }
}
