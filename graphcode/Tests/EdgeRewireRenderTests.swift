import AppKit
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the edge drag and the cut state headless for review. PNGs land in the repo's
/// `.build/edge-rewire-renders`.
@MainActor
@Suite
struct EdgeRewireRenderTests {
  private static let outputDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/edge-rewire-renders", isDirectory: true)

  private static let size = CGSize(width: 900, height: 420)
  private let lead = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "a"))
  private let other = LoopNode(
    title: "Release", loopType: .goalBased, goal: GoalSpec(summary: "b"))
  private let worker = LoopNode(
    title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "c"))
  private let helper = LoopNode(
    title: "Helper", loopType: .goalBased, goal: GoalSpec(summary: "d"))
  private let positions: [String: CGPoint] = [
    "Lead": CGPoint(x: 160, y: 120), "Release": CGPoint(x: 160, y: 300),
    "Worker": CGPoint(x: 480, y: 120), "Helper": CGPoint(x: 760, y: 120),
  ]

  private func frame(_ title: String) -> CGRect {
    let centre = positions[title] ?? .zero
    let size = LoopCardView.Metrics.size
    return CGRect(
      x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width,
      height: size.height)
  }

  private func card(_ node: LoopNode, cut: Bool = false) -> some View {
    LoopCardView(node: node, reason: nil, now: Date(), onPrimaryAction: {})
      .cutAppearance(cut)
      .position(positions[node.title] ?? .zero)
  }

  private func edge(_ from: LoopNode, _ to: LoopNode, emphasis: CanvasEmphasis = .normal)
    -> some View
  {
    EdgeLineView(
      from: positions[from.title] ?? .zero, to: positions[to.title] ?? .zero, kind: .handoff,
      fired: false, emphasis: emphasis)
  }

  private func canvas(@ViewBuilder _ content: () -> some View) -> some View {
    ZStack { content() }
      .frame(width: Self.size.width, height: Self.size.height)
      .background(Theme.canvasBackground)
  }

  @discardableResult
  private func render(_ name: String, height: CGFloat? = nil, _ view: some View) throws -> Int {
    let size = CGSize(width: Self.size.width, height: height ?? Self.size.height)
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    var colours = Set<String>()
    for x in stride(from: 0, to: rep.pixelsWide, by: 23) {
      for y in stride(from: 0, to: rep.pixelsHigh, by: 23) {
        if let colour = rep.colorAt(x: x, y: y) { colours.insert(colour.description) }
      }
    }
    #expect(colours.count > 3, "\(name) rendered blank")
    try FileManager.default.createDirectory(
      at: Self.outputDirectory, withIntermediateDirectories: true)
    let png = try #require(rep.representation(using: .png, properties: [:]))
    try png.write(to: Self.outputDirectory.appendingPathComponent("\(name).png"))
    return colours.count
  }

  @Test
  func draggingAnArrowheadOntoAnotherCard() throws {
    let target = frame("Release")
    try render(
      "1-drag-valid",
      canvas {
        edge(lead, worker, emphasis: .dimmed)
        edge(worker, helper)
        card(lead)
        card(other)
        card(worker)
        card(helper)
        EdgeRewirePreview(
          child: positions["Worker"] ?? .zero, pointer: CGPoint(x: 230, y: 300), target: target,
          caption: "Move “Worker” under “Release”", isRefused: false)
      })
  }

  @Test
  func draggingAnArrowheadOntoItsOwnDescendant() throws {
    let target = frame("Helper")
    try render(
      "2-drag-refused",
      canvas {
        edge(lead, worker, emphasis: .dimmed)
        edge(worker, helper)
        card(lead)
        card(other)
        card(worker)
        card(helper)
        EdgeRewirePreview(
          child: positions["Worker"] ?? .zero, pointer: CGPoint(x: 720, y: 140), target: target,
          caption: ProjectFeature.dragRefusalCaption(.cycle, child: "Worker", parent: "Helper"),
          isRefused: true)
      })
  }

  @Test
  func aCutSubtreeWithItsBar() throws {
    try render(
      "3-cut", height: Self.size.height + 70,
      VStack(spacing: 0) {
        CanvasRewireBar(
          cutTitle: "Worker",
          notice: ProjectFeature.RewireNotice(
            text: ProjectFeature.refusalText(.cycle, child: "Worker", parent: "Helper"),
            isRefusal: true),
          onCancelCut: {}, onDismissNotice: {})
        canvas {
          edge(worker, helper)
          card(lead)
          card(other)
          card(worker, cut: true)
          card(helper, cut: true)
        }
        Spacer(minLength: 0)
      })
  }
}
