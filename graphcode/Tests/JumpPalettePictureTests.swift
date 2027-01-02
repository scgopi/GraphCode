import AppKit
import ComposableArchitecture
import GraphcodeKit
import IdentifiedCollections
import MailroomKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws quick search with the words of the design's picture 21, and with loops that only their
/// contents found.
@MainActor
@Suite(.serialized)
struct JumpPalettePictureTests {
  enum Picture: String, CaseIterable {
    case names = "21-quick-search"
    case contents = "21a-found-by-contents"
    case chosen = "21b-a-loop-found-by-contents-is-chosen"
    case cut = "21c-more-than-six"
    case mistake = "21d-one-wrong-letter"

    var query: String {
      switch self {
      case .names: "release"
      case .contents, .chosen: "cloudflare downloads"
      case .cut: "tests"
      case .mistake: "notarisation"
      }
    }
  }

  private func loop(
    _ title: String, _ state: LoopState = .running, task: String? = nil, goal: String? = nil,
    result: String? = nil
  ) -> LoopNode {
    var node = LoopNode(
      title: title, firstInstruction: task, goal: goal.map { GoalSpec(summary: $0) }, state: state)
    node.resolution = result.map { LoopResolution(basis: .agentReported, detail: $0) }
    return node
  }

  private var graphcode: LoopGraph {
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/picture-graphcode", name: "graphcode"),
      nodes: IdentifiedArrayOf<LoopNode>(uniqueElements: [
        loop("Release", goal: "Wait for the notarization, then publish the disk image"),
        loop(
          "DownloadCount", .idle,
          task: "Look at the numbers of every version so far. You can take them from Cloudflare "
            + "and compare the downloads with what GitHub counts"),
        loop("NodTidyTests", .succeeded),
        loop("FoldRows", goal: "Make the fold tests pass on the Mac"),
        loop("LinkPage", goal: "The link tests wait for the page"),
        loop("OneTopBar", .succeeded, result: "All tests of the title row are green"),
        loop("NodPerf", goal: "Run the speed tests with a long chat"),
        loop("NodMerge", goal: "Join the five parts and run all tests"),
        loop("NodNeon", .awaitingInput, goal: "No tests may ask for a sign-in"),
        loop("Colors", goal: "Write tests for the list of colors"),
        loop("Fonts", .idle, task: "Add tests for the smallest text size"),
      ]))
    let letters = [
      ("Release", "NodPerf", "Thanks for being clear it is a relay."),
      ("NodPerf", "Release", "The person answered in my chat."),
      ("NodMerge", "NodPerf", "Wait for the next release before you go on."),
    ]
    graph.mailroom = letters.enumerated().map { index, letter in
      MailroomPost(
        id: index + 1, at: SidebarBench.now.addingTimeInterval(Double(index - 3) * 60),
        authorID: graph.nodes.first { $0.title == letter.0 }?.id, author: letter.0,
        topic: "direct", body: "@\(letter.1): \(letter.2)", kind: .letter, wasWritten: true)
    }
    return graph
  }

  private var website: LoopGraph {
    LoopGraph(
      project: ProjectRef(path: "/tmp/picture-website", name: "website"),
      nodes: IdentifiedArrayOf<LoopNode>(uniqueElements: [
        loop("Release notes", .idle),
        loop(
          "SiteTraffic", .succeeded, goal: "Say where visitors come from",
          result: "Cloudflare counts visits, not downloads"),
      ]))
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: graphcode))
    state.projects.append(ProjectFeature.State(graph: website))
    state.jumpQuery = picture.query
    state.jumpSelection = picture == .chosen ? 1 : 0
    let store = Store(initialState: state) { AppFeature() }
    let host = NSHostingView(
      rootView: JumpPaletteView(store: store, now: SidebarBench.now)
        .environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let size = host.bounds.size
    #expect(size.width == 640)
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory.appending(path: "quick-search")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(picture.rawValue).png"))
  }
}
