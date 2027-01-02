import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the drop highlights — on sidebar rows and on a whole canvas — to PNGs under
/// `.build/loop-drop-renders` for review. See `NodSetupRenderTests` for the method.
@MainActor
@Suite struct LoopDropRenderTests {
  static let directory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: ".build/loop-drop-renders")

  static func render(_ view: some View, _ name: String, size: CGSize) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let host = NSHostingView(
      rootView: view.frame(width: size.width, height: size.height)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: directory.appending(path: "\(name).png"))
    #expect(NodSetupRenderTests.distinctColours(rep) > 3, "\(name) rendered blank")
  }

  /// A sidebar column drawn with the real row view and highlight modifier, one row per
  /// state: idle, copy, option-drag move, same-folder reparent, and refused.
  @Test func sidebarRowHighlights() throws {
    let store = Store(initialState: AppFeature.State()) { AppFeature() }
    func loopRow(_ node: LoopNode) -> CodeList.Loop {
      var graph = LoopGraph(project: ProjectRef(path: "/tmp/widget", name: "widget"))
      graph.nodes.append(node)
      return CodeList(
        projects: [ProjectFeature.State(graph: graph)], attention: [], folds: SidebarFolds(),
        now: Date()
      ).projects[0].loops[0]
    }
    func node(_ title: String, _ type: LoopType) -> LoopNode {
      LoopNode(title: title, loopType: type, goal: GoalSpec(summary: title))
    }
    struct Row {
      var folder: String?
      var node: LoopNode
      var highlight: LoopDropHighlight?
      var depth: Int
    }
    let rows = [
      Row(folder: "widget", node: node("Idle row", .goalBased), depth: 0),
      Row(node: node("Copy here", .goalBased), highlight: .copy, depth: 0),
      Row(node: node("Option-drag: move here", .goalBased), highlight: .move, depth: 1),
      Row(
        folder: "api @ build-box", node: node("Same folder: becomes child", .timeBased),
        highlight: .reparent, depth: 0),
      Row(node: node("Onto itself: refused", .goalBased), highlight: .refused, depth: 1),
    ]
    let column = VStack(alignment: .leading, spacing: 2) {
      ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
        if let folder = row.folder {
          HStack(spacing: 6) {
            SidebarIcon(systemName: folder.contains("@") ? "network" : "folder", tint: .primary)
            Text(folder).lineLimit(1)
            Spacer()
          }
          .padding(.vertical, 4)
          .padding(.top, 6)
        }
        CodeLoopRow(loop: loopRow(row.node), look: SidebarRowLook(), store: store)
          .padding(.leading, CGFloat(row.depth) * 16)
          .loopDropHighlight(row.highlight)
      }
      Spacer()
    }
    .padding(10)
    try Self.render(column, "sidebar-rows", size: CGSize(width: 260, height: 260))
  }

  @Test func canvasBanners() throws {
    for (name, highlight) in [
      ("canvas-copy", LoopDropHighlight.copy), ("canvas-move", .move),
      ("canvas-refused", .refused),
    ] {
      let canvas = ZStack {
        NotebookGrid(cellSize: NotebookGrid.defaultCellSize, offset: .zero, scale: 1)
          .background(Theme.canvasBackground)
        CanvasDropBanner(highlight: highlight)
      }
      try Self.render(canvas, name, size: CGSize(width: 420, height: 220))
    }
  }
}
