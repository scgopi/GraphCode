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
    case chats = "25-chats-loops-and-mail"
    case hidden = "25a-a-key-in-a-chat-is-hidden"

    var query: String {
      switch self {
      case .names: "release"
      case .contents, .chosen: "cloudflare downloads"
      case .cut: "tests"
      case .mistake: "notarisation"
      case .chats: "beta"
      case .hidden: "upload token"
      }
    }

    var found: [(title: String, said: LoopSearch.PlacedText)] {
      switch self {
      case .chats:
        [
          (
            "What a good changelog has",
            .init(
              place: .answer, text: "Each beta gets its own short list, and the newest is on top")
          ),
          (
            "NodPerf",
            .init(
              place: .person,
              text: "Measure the beta again with the long chat, and compare it with the last one")
          ),
        ]
      case .hidden:
        [
          (
            "Questions for the docs page",
            .init(place: .person, text: "The upload token: [hidden] is for the test server only")
          )
        ]
      default: []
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
      ("Release", "NodMerge", "Beta 1 is out. All seven files match."),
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

  private let chats: IdentifiedArrayOf<QuickChat> = [
    QuickChat(
      title: "Email to the beta testers", createdAt: SidebarBench.now.addingTimeInterval(-3600)),
    QuickChat(
      title: "What a good changelog has", createdAt: SidebarBench.now.addingTimeInterval(-250_000)),
    QuickChat(
      title: "Questions for the docs page", createdAt: SidebarBench.now.addingTimeInterval(-90_000)),
  ]

  @Test
  func drawTheSwitch() async throws {
    let view = Form { SearchInChatsSection() }.formStyle(.grouped).frame(width: 590, height: 150)
      .environment(\.colorScheme, .dark)
    try await save(NSHostingView(rootView: view), as: "settings-search-in-chats")
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: graphcode))
    state.projects.append(ProjectFeature.State(graph: website))
    state.jumpQuery = picture.query
    state.quickChats = chats
    let ids = Dictionary(
      chats.map { ($0.title, $0.id) }
        + state.projects.flatMap { $0.graph.nodes.map { ($0.title, $0.id) } }
    ) { first, _ in first }
    state.jumpChats = ChatAnswer(
      typed: picture.query,
      found: picture.found.compactMap { found in
        ids[found.title].map { ChatFound(id: $0, said: found.said) }
      })
    state.jumpSelection = picture == .chosen ? 1 : 0
    let store = Store(initialState: state) { AppFeature() }
    let host = NSHostingView(
      rootView: JumpPaletteView(store: store, now: SidebarBench.now)
        .environment(\.colorScheme, .dark))
    try await save(host, as: picture.rawValue)
    #expect(host.bounds.width == 640)
  }

  private func save(_ host: NSHostingView<some View>, as name: String) async throws {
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
      .write(to: folder.appending(path: "\(name).png"))
  }
}
