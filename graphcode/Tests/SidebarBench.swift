import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import SwiftUI
import Testing

@testable import graphcode

/// The sidebar as the workspace shows it, with the mail and the loops of the design's pictures.
@MainActor
enum SidebarBench {
  nonisolated static let now = Calendar.current.date(
    from: DateComponents(year: 2027, month: 1, day: 1, hour: 15, minute: 24))!

  static let names = [
    "NodPerf", "NodMerge", "NodAutoAccuracy", "NodCopilotSDK2", "NodNeon", "NodTidyTests",
    "OneTopBar", "NodGitCommits", "Release",
  ]

  static func graph(
    loops: Bool = true, mail: Bool = true, goal: Bool = false, path: String = "/tmp/sidebar-bench"
  ) -> LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: path, name: "graphcode"))
    let parent = LoopNode(title: "Monetization", state: .running)
    var main = LoopNode(
      title: "NodChatImprovements (2)", loopType: goal ? .goalBased : .turnBased,
      createdBy: goal ? parent.id : nil, state: .running,
      createdAt: now.addingTimeInterval(-100 * 3600))
    var others = names.map {
      LoopNode(title: $0, state: $0 == "NodTidyTests" ? .succeeded : .running)
    }
    main.presence = PresenceReading(presence: .busy, confidence: .reported)
    if goal {
      main.goal = GoalSpec(
        summary: "Green", metricCommand: "count", metricDirection: .maximize)
      main.metricHistory = [20, 22, 25, 30, 34, 38, 42, 47, 52, 58, 64, 68].map {
        MetricSample(value: $0, recordedAt: now)
      }
      main.summary = LoopSummary(beats: [
        SummaryBeat(
          id: "a", at: now.addingTimeInterval(-1500), pass: 12, kind: .reading,
          text: "Read both failing tests", endsTurn: false),
        SummaryBeat(
          id: "b", at: now.addingTimeInterval(-720), pass: 12, kind: .reading,
          text: "Fixing the two tests that still fail. The fold test reads the message now, "
            + "and the link test waits for the page.", endsTurn: false),
      ])
      let asks = others.firstIndex { $0.title == "NodGitCommits" }
      if let asks { others[asks].state = .awaitingInput }
      others.append(LoopNode(title: "Loops Article", state: .idle))
      graph.nodes.append(parent)
      graph.edges.append(LoopEdge(from: parent.id, to: main.id))
    }
    graph.nodes.append(main)
    for other in others {
      graph.nodes.append(other)
      let isShown =
        goal ? ["NodGitCommits", "NodPerf", "Loops Article"].contains(other.title) : true
      if loops, isShown { graph.edges.append(LoopEdge(from: main.id, to: other.id)) }
    }
    if mail { graph.mailroom = posts(graph) }
    return graph
  }

  static func main(_ graph: LoopGraph) -> LoopNode {
    graph.nodes.first { $0.title == "NodChatImprovements (2)" } ?? graph.nodes[0]
  }

  private struct Letter {
    let from: String
    let to: String?
    let topic: String?
    let minutes: Double
    let text: String

    init(_ from: String, _ to: String?, _ topic: String?, _ minutes: Double, _ text: String) {
      (self.from, self.to, self.topic, self.minutes, self.text) = (from, to, topic, minutes, text)
    }
  }

  private static func posts(_ graph: LoopGraph) -> [MailroomPost] {
    let improvements = "NodChatImprovements (2)"
    let rows: [Letter] = [
      Letter(
        "Release", improvements, nil, 1342,
        "Beta 14 is out. All seven files match their published hashes."
      ),
      Letter(
        "NodGitCommits", nil, "claims", 1264,
        "Commits are signed off and say what changed, not how."
      ),
      Letter(
        "NodNeon", "Release", nil, 277,
        "No change of mine is in this beta. You can leave me out of the report."
      ),
      Letter("You", nil, "release", 259, "0.1.95 goes out only when every check is green."),
      Letter(
        "NodPerf", improvements, nil, 132,
        "Long chats open in 0.4 s with 10,000 rows. The rest is the first code block. "
          + "Nothing for you to do."
      ),
      Letter(
        "NodTidyTests", nil, "build", 44,
        "Do not run two test suites at once on the Mac. SideFilePageTests needs the page "
          + "to answer within a second."
      ),
      Letter(
        "OneTopBar", improvements, nil, 26,
        "The title row test is right on macOS 26 now. The window showed its title, and the "
          + "app hides it. 19 of 19 passed."
      ),
      Letter(
        "Release", improvements, nil, 5,
        "4632 tests, 4630 passed, 1 skipped, 1 failed. Failed: "
          + "SideFilePageTests.aPressCountsFromWhenThePageGetsIt, timed out. Alone, same "
          + "build: 18 of 18 passed."
      ),
      Letter(
        improvements, "Release", nil, 2,
        "The person answered in MY chat, right after I told them you want their own yes "
          + "for the stable: 'Yes go ahead and publish'. This is a relay, and I say so."
      ),
      Letter(
        "Release", improvements, nil, 1,
        "Thanks for being clear it is a relay. My rule needs their yes in my own chat, so "
          + "I will ask them once there when everything is green. Open before that: your word "
          + "on the red SideFilePageTests.aPressCountsFromWhenThePageGetsIt. Until you decide, "
          + "I build nothing."
      ),
      Letter(
        improvements, "Release", nil, 1,
        "My word on aPressCountsFromWhenThePageGetsIt: go on with Nod's suite and the DMG. "
          + "I read the code: a link opens only if less than 1 s lies between the page's word "
          + "of the press and WebKit's question. In your run the page got the click and the "
          + "app was asked, but refused."
      ),
    ]
    return rows.enumerated().map { index, row in
      return MailroomPost(
        id: index + 1, at: now.addingTimeInterval(-row.minutes * 60),
        authorID: graph.nodes.first { $0.title == row.from }?.id,
        author: row.from == "You" ? "a human" : row.from,
        topic: row.to == nil ? row.topic : "direct",
        body: row.to.map { "@\($0): \(row.text)" } ?? row.text,
        kind: row.to == nil ? .notice : .letter,
        wasWritten: true)
    }
  }

  static func state(_ graph: LoopGraph, seen: Int = 6) -> LoopWorkspaceFeature.State {
    let node = main(graph)
    var state = LoopWorkspaceFeature.State(
      node: node, graph: graph, layout: .defaultLayout(forNode: node.id),
      projectPath: graph.project.path, projectName: graph.project.name)
    state.isRailVisible = true
    state.isSummaryFolded = false
    state.seenMailroomPostID = seen
    state.sidebar.filter = .all
    state.sidebar.areLoopsFolded = false
    state.sidebar.note = SidebarNote()
    return state
  }

  static func store(_ state: LoopWorkspaceFeature.State) -> StoreOf<LoopWorkspaceFeature> {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    return Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
    }
  }

  static func window(_ view: some View, _ size: CGSize) -> NSWindow {
    let window = NSWindow(
      contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
    window.orderFrontRegardless()
    return window
  }
}

@MainActor
@Observable
final class SidebarArrivals {
  var posts: [MailroomPost]
  init(_ posts: [MailroomPost]) { self.posts = posts }
}

struct SidebarBenchView: View {
  let store: StoreOf<LoopWorkspaceFeature>
  let width: CGFloat
  var summarising = true
  var arrived: SidebarArrivals?

  private var graph: LoopGraph {
    guard let arrived else { return store.graph }
    var graph = store.graph
    graph.mailroom = arrived.posts
    return graph
  }

  var body: some View {
    LoopWorkspaceRail(
      node: store.node, graph: graph, now: SidebarBench.now, width: width,
      isSummaryFolded: store.isSummaryFolded, isBoardFolded: store.isBoardFolded,
      mailroomEnabled: true, seenMailroomPostID: store.seenMailroomPostID,
      sidebar: store.sidebar, keyboardRequest: store.chatFocusRequests,
      summarising: summarising, drawing: false,
      onSummaryFoldToggled: { store.send(.summaryFoldToggled) },
      onSummaryAnswerTapped: {}, onBoardFoldToggled: {}, onBoardExpanded: {},
      onTargetTapped: { _ in }, onSidebar: { store.send(.sidebar($0)) })
  }
}
