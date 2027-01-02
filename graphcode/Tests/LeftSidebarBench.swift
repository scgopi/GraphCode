import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import SwiftUI

@testable import graphcode

/// The folders, loops and chats of the design's pictures 12 to 19.
@MainActor
enum LeftSidebarBench {
  /// The list reads the clock itself.
  nonisolated static let now = Date()

  private static let types: [String: LoopType] = [
    "StatusAgnosticSend": .sketch, "NodeClipboard": .sketch, "AntigravitySupport": .sketch,
    "UsageTelemetry": .sketch, "NodChatImprovements (2)": .sketch, "RestartResume": .timeBased,
    "Release": .goalBased, "UsageCounts": .goalBased, "NodPerf": .goalBased,
    "NodMerge": .goalBased, "NodAutoAccuracy": .goalBased, "NodNeon": .goalBased,
    "NodAsksLess": .goalBased, "NodTidyTests": .goalBased, "OneTopBar": .goalBased,
    "LinuxAgyFlake": .goalBased, "SidebarMail": .goalBased, "Deploy": .composite,
  ]

  static func loop(
    _ title: String, _ state: LoopState = .idle, hours: Double, asks: Bool = false
  ) -> LoopNode {
    var node = LoopNode(
      title: title, loopType: types[title] ?? .turnBased, state: asks ? .running : state,
      createdAt: now.addingTimeInterval(-hours * 3600))
    if state == .running || asks {
      node.presence = PresenceReading(
        presence: asks ? .awaitingInput : .busy, confidence: .reported)
    }
    return node
  }

  static func folder(
    _ name: String, _ loops: [(LoopNode, under: String?)], path: String? = nil
  ) -> ProjectFeature.State {
    var graph = LoopGraph(project: ProjectRef(path: path ?? "/tmp/left/\(name)", name: name))
    for (node, under) in loops {
      graph.nodes.append(node)
      if let parent = graph.nodes.first(where: { $0.title == under }) {
        graph.edges.append(LoopEdge(from: parent.id, to: node.id))
      }
    }
    var state = ProjectFeature.State(graph: graph)
    state.sidebarNodeOrder = graph.nodes.map(\.id)
    return state
  }

  static var graphcode: ProjectFeature.State {
    let nod = "NodChatImprovements (2)"
    var release = loop("Release", hours: 120 * 24)
    release.mailroomWatch = MailroomWatch()
    return folder(
      "graphcode",
      [
        (release, nil),
        (loop("StatusAgnosticSend", hours: 36 * 24), nil),
        (loop("NodeClipboard", hours: 24 * 24), nil),
        (loop("AntigravitySupport", hours: 11 * 24), nil),
        (loop("RestartResume", hours: 8 * 24), nil),
        (loop("UsageTelemetry", hours: 5 * 24), nil),
        (loop("UsageCounts", .succeeded, hours: 5 * 24), "UsageTelemetry"),
        (loop(nod, .running, hours: 5 * 24 + 4), nil),
        (loop("NodPerf", hours: 5 * 24), nod),
        (loop("NodMerge", hours: 4 * 24), nod),
        (loop("NodAutoAccuracy", hours: 3 * 24), nod),
        (loop("NodNeon", hours: 2 * 24, asks: true), nod),
        (loop("NodAsksLess", hours: 24), nod),
        (loop("NodTidyTests", hours: 20, asks: true), nod),
        (loop("OneTopBar", hours: 7), nod),
        (loop("LinuxAgyFlake", .succeeded, hours: 3), "OneTopBar"),
        (loop("SidebarMail", .succeeded, hours: 2), nod),
        (loop("SearchContents", .running, hours: 1), nod),
      ])
  }

  static var chats: [QuickChat] {
    [
      ("How launchd restarts a daemon", CLISessionBackendKind.claudeCode),
      ("Compare Postgres and SQLite", .nod), ("Explain actor isolation", .nod),
      ("Mac Mini storage for the upgrade", .nod), ("Plan for the weekend build", .nod),
      ("Regex for version numbers", .codex), ("What a good changelog has", .nod),
      ("Email to the beta testers", .nod), ("Why ps shows no start time", .copilotCLI),
      ("Colors that read well on dark", .nod), ("Draft: talk about loops", .nod),
      ("SwiftUI toolbar on macOS 26", .nod), ("Ideas for the icon", .nod),
      ("Git worktrees in short", .claudeCode),
    ].enumerated().map { index, chat in
      QuickChat(
        title: chat.0, backend: chat.1,
        createdAt: now.addingTimeInterval(-Double(index) * 3600),
        activity: index == 0 ? doing(.busy) : index == 4 ? doing(.awaitingInput) : nil)
    }
  }

  static var pinnedChats: [QuickChat] {
    [
      "Names for the next release", "Questions for the docs page",
      "Words in the app, plain English",
    ]
    .enumerated().map { QuickChat(title: $1, backend: .nod, createdAt: now, pinnedPlace: $0) }
  }

  static func doing(_ presence: Presence) -> QuickChatActivity {
    QuickChatActivity(
      sequence: 1, presence: PresenceReading(presence: presence, confidence: .reported))
  }

  static func state() -> AppFeature.State {
    var state = AppFeature.State()
    state.projects = [
      folder("Graph", [], path: LoopGraphScope.globalPath), graphcode,
      folder("looping", [(loop("One", hours: 2), nil), (loop("Two", hours: 3), nil)]),
      folder("supacode", []),
    ]
    state.quickChats = IdentifiedArray(uniqueElements: pinnedChats + chats)
    state.sidebar.folds.folders = ["/tmp/left/looping"]
    state.sidebar.folds.openLoops = Set(state.projects.flatMap { $0.graph.nodes.map(\.id) })
    return state
  }

  static func list(_ state: AppFeature.State, now: Date = now) -> CodeList {
    CodeList(
      projects: state.projects, attention: state.attentionItems, folds: state.sidebar.folds,
      now: now)
  }
}
