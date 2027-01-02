import Foundation
import GraphcodeKit
import IdentifiedCollections
import SwiftUI

/// What the tab Graphs shows, as values: the views draw these and compare them, so that one loop's
/// change draws one row.
struct CodeList: Equatable {
  enum Group: String, Codable, CaseIterable {
    case projects, otherComputers

    var title: String {
      switch self {
      case .projects: "Projects"
      case .otherComputers: "On other computers"
      }
    }
  }

  struct Folder: Equatable, Identifiable {
    let path: String
    let name: String
    let isGraph: Bool
    let glyph: String
    let tint: Color
    let tip: String?
    let isFolded: Bool
    let loopCount: Int
    /// Something in it waits for a person, and its own row is not on screen.
    let needsYou: Bool
    let note: String?
    let awayReason: String?
    let waitingMessages: Int
    let loops: [Loop]

    var id: String { path }
    var canFold: Bool { loopCount > 0 }

    func note(isNarrow: Bool) -> String? {
      isNarrow ? note?.components(separatedBy: " since ").first : note
    }

    var spoken: String {
      var parts = [name]
      if needsYou { parts.append(CodeList.needsYou) }
      if let note { parts.append(note) }
      if isFolded { parts.append(loopCount == 1 ? "1 loop" : "\(loopCount) loops") }
      return parts.joined(separator: ", ")
    }
  }

  struct Loop: Equatable, Identifiable {
    enum Ending: Equatable {
      case age(String)
      case needsYou
      case word(String)
    }

    let id: UUID
    let path: String
    let title: String
    let type: LoopType
    let tone: LoopTopBarContent.Tone
    let state: String
    let ending: Ending
    let startedAt: Date
    let depth: Int
    let hasChildren: Bool
    let isFolded: Bool
    let watching: String?
    let isResolved: Bool
    let canArm: Bool
    let awayReason: String?

    var isInGraph: Bool { path == LoopGraphScope.globalPath }

    var tip: String {
      let started = startedAt.formatted(date: .abbreviated, time: .shortened)
      let asks = ending == .needsYou ? ", needs you" : ""
      return "\(title)\n\(type.displayName), \(state.lowercased())\(asks)\nStarted \(started)"
    }

    var spoken: String {
      var parts = [title, type.displayName]
      switch ending {
      case .needsYou: parts.append(CodeList.needsYou)
      case .word(let word): parts.append(word)
      case .age(let age):
        parts += [state, age == CodeList.justNow ? "started just now" : "started \(age) ago"]
      }
      if let watching { parts.append(watching) }
      return parts.joined(separator: ", ")
    }
  }

  static let needsYou = "Needs you"
  static let justNow = "now"

  var graph: Folder?
  var projects: [Folder] = []
  var otherComputers: [Folder] = []
  var foldedGroups: Set<Group> = []

  init(
    projects all: IdentifiedArrayOf<ProjectFeature.State>, attention: [AttentionItem],
    folds: SidebarFolds, now: Date
  ) {
    foldedGroups = folds.groups
    let waiting = Set(attention.map(\.nodeID))
    for project in all {
      let folder = Self.folder(project, waiting: waiting, folds: folds, now: now)
      if folder.isGraph {
        graph = folder
      } else if RemoteProjectLocation.parse(projectPath: project.id) == nil {
        projects.append(folder)
      } else {
        otherComputers.append(folder)
      }
    }
  }

  /// Everything the arrow keys stop at, in the order it is drawn.
  var items: [SidebarItem] {
    func rows(_ folder: Folder) -> [SidebarItem] {
      [.folder(folder.path)] + folder.loops.map { .loop($0.id, in: $0.path) }
    }
    var items: [SidebarItem] = [.new, .search]
    if let graph { items += rows(graph) }
    for (group, folders) in [(Group.projects, projects), (.otherComputers, otherComputers)]
    where !foldedGroups.contains(group) {
      items += folders.flatMap(rows)
    }
    return items
  }

  func folder(_ path: String) -> Folder? {
    ([graph].compactMap { $0 } + projects + otherComputers).first { $0.path == path }
  }

  // MARK: Folders and loops

  private static func folder(
    _ project: ProjectFeature.State, waiting: Set<UUID>, folds: SidebarFolds, now: Date
  ) -> Folder {
    let graph = project.graph
    let isFolded = !graph.nodes.isEmpty && folds.folders.contains(project.id)
    let look = project.host.map { HostAppearance($0, path: project.id) }
    return Folder(
      path: project.id, name: graph.project.shownName, isGraph: graph.isGlobal,
      glyph: look?.glyph ?? glyph(of: graph, path: project.id),
      tint: tint(look, project.host),
      tip: project.host?.summary(of: project.id), isFolded: isFolded,
      loopCount: graph.nodes.count,
      needsYou: isFolded && graph.nodes.contains { waiting.contains($0.id) },
      note: project.host.flatMap { away($0, now: now) },
      awayReason: project.hostAwayReason,
      waitingMessages: project.host?.waitingMessages ?? 0,
      loops: isFolded ? [] : loops(of: project, waiting: waiting, folds: folds, now: now))
  }

  /// Orange is for what a person has to do. A computer that is only away says so in words.
  private static func tint(_ look: HostAppearance?, _ host: HostStatus?) -> Color {
    if case .away = host?.state { return NodStyle.secondary }
    return look?.tint == .orange ? NodStyle.attention : NodStyle.secondary
  }

  private static func glyph(of graph: LoopGraph, path: String) -> String {
    if graph.isGlobal { return "rectangle.3.group" }
    return RemoteProjectLocation.parse(projectPath: path) != nil ? "network" : "folder"
  }

  private static func away(_ host: HostStatus, now: Date) -> String? {
    switch host.state {
    case .connected: return nil
    case .connecting: return "Connecting"
    case .refused: return "Not available"
    case .away(let since, _):
      let isToday = Calendar.current.isDate(since, inSameDayAs: now)
      let time = since.formatted(
        isToday
          ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day())
      return "Away since \(time)"
    }
  }

  /// The loops of a folder that are on screen, parents first. Loops can be wired in a ring, so
  /// each is shown once.
  private static func loops(
    of project: ProjectFeature.State, waiting: Set<UUID>, folds: SidebarFolds, now: Date
  ) -> [Loop] {
    let graph = project.graph
    let places = Dictionary(
      project.sidebarNodeOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    func ordered(_ ids: [UUID]) -> [UUID] {
      ids.enumerated()
        .sorted { one, other in
          let (a, b) = (places[one.element] ?? .max, places[other.element] ?? .max)
          return a == b ? one.offset < other.offset : a < b
        }
        .map(\.element)
    }
    var children: [UUID: [UUID]] = [:]
    var parents: [UUID: [UUID]] = [:]
    for edge in graph.edges where graph.nodes[id: edge.to] != nil {
      children[edge.from, default: []].append(edge.to)
      parents[edge.to, default: []].append(edge.from)
    }
    var aboveWaiting: Set<UUID> = []
    var climb = graph.nodes.map(\.id).filter(waiting.contains)
    while let id = climb.popLast() {
      for parent in parents[id] ?? [] where aboveWaiting.insert(parent).inserted {
        climb.append(parent)
      }
    }

    var rows: [Loop] = []
    var shown: Set<UUID> = []
    func add(_ id: UUID, depth: Int) {
      guard let node = graph.nodes[id: id], shown.insert(id).inserted else { return }
      let below = children[id] ?? []
      let isFolded = !below.isEmpty && !folds.openLoops.contains(id)
      rows.append(
        row(
          node, in: project, depth: depth, hasChildren: !below.isEmpty, isFolded: isFolded,
          waits: waiting.contains(id), hidesWaiting: isFolded && aboveWaiting.contains(id),
          now: now))
      guard !isFolded else { return }
      for child in ordered(below) { add(child, depth: depth + 1) }
    }
    for root in ordered(graph.sidebarRoots) { add(root, depth: 0) }
    return rows
  }

  private static func row(
    _ node: LoopNode, in project: ProjectFeature.State, depth: Int, hasChildren: Bool,
    isFolded: Bool, waits: Bool, hidesWaiting: Bool, now: Date
  ) -> Loop {
    let shown = node.displayState
    let word = LoopTopBarContent.word(for: node)
    let isBroken = shown == .failed || shown == .stalled
    let needsYou = hidesWaiting || (waits && !isBroken)
    // One that only waits for the loop before it has nothing to ask of anyone.
    let tone: LoopTopBarContent.Tone =
      needsYou ? .attention : shown == .blocked ? .quiet : LoopTopBarContent.tone(of: shown)
    return Loop(
      id: node.id, path: project.id, title: node.title, type: node.loopType, tone: tone,
      state: word,
      ending: needsYou
        ? .needsYou
        : isBroken ? .word(word) : .age(age(now.timeIntervalSince(node.createdAt))),
      startedAt: node.createdAt, depth: depth, hasChildren: hasChildren, isFolded: isFolded,
      watching: MailroomWatchPresentation.tooltip(for: node), isResolved: node.isResolved,
      canArm: node.pilotState.canArm, awayReason: project.hostAwayReason)
  }

  /// How long ago, in one unit.
  static func age(_ seconds: TimeInterval) -> String {
    let minutes = Int(max(seconds, 0)) / 60
    if minutes == 0 { return justNow }
    if minutes >= 24 * 60 { return "\(minutes / (24 * 60))d" }
    return minutes >= 60 ? "\(minutes / 60)h" : "\(minutes)m"
  }
}

/// The tab Chats: the pinned ones, then the last used on top.
struct SidebarChats: Equatable {
  struct Chat: Equatable, Identifiable {
    let id: UUID
    let title: String
    let type = LoopType.sketch
    /// Nothing for a Nod chat.
    let terminalAgent: String?
    let isPinned: Bool
    let isWriting: Bool
    let needsYou: Bool

    init(_ chat: QuickChat) {
      id = chat.id
      title = chat.title
      terminalAgent = chat.backend == .nod ? nil : chat.backend.displayName
      isPinned = chat.pinnedPlace != nil
      isWriting = chat.isWriting
      needsYou = chat.needsYou
    }

    private var state: String? { needsYou ? "needs you" : isWriting ? "writing an answer" : nil }

    var tip: String {
      let kind = [type.displayName, state].compactMap { $0 }.joined(separator: ", ")
      return "\(title)\n\(kind)"
    }

    var spoken: String {
      [
        title, type.displayName, terminalAgent.map { "in a terminal, \($0)" },
        isPinned ? "pinned" : nil, state,
      ].compactMap { $0 }.joined(separator: ", ")
    }
  }

  static let shownAtFirst = 30

  let pinned: [Chat]
  let recents: [Chat]
  let hasMore: Bool

  init(_ chats: IdentifiedArrayOf<QuickChat>, open: UUID?, showsAll: Bool) {
    pinned = Self.pinned(chats).map(Chat.init)
    let sorted = chats.filter { $0.pinnedPlace == nil }.sorted(by: Self.isNewer)
    let place = sorted.firstIndex { $0.id == open } ?? 0
    let count = showsAll ? sorted.count : max(Self.shownAtFirst, place + 1)
    recents = sorted.prefix(count).map(Chat.init)
    hasMore = sorted.count > count
  }

  var items: [SidebarItem] { [.new, .search] + (pinned + recents).map { .chat($0.id) } }

  static func pinned(_ chats: IdentifiedArrayOf<QuickChat>) -> [QuickChat] {
    chats.filter { $0.pinnedPlace != nil }.sorted {
      ($0.pinnedPlace ?? 0, $0.createdAt) < ($1.pinnedPlace ?? 0, $1.createdAt)
    }
  }

  private static func isNewer(_ one: QuickChat, _ other: QuickChat) -> Bool {
    (one.lastUsedAt ?? one.createdAt, one.createdAt)
      > (other.lastUsedAt ?? other.createdAt, other.createdAt)
  }
}

extension ProjectRef {
  /// "Graph" is its name in the daemon and on the command line.
  var shownName: String { path == LoopGraphScope.globalPath ? "Overview" : name }
}

/// A row of the sidebar that can be chosen.
enum SidebarItem: Hashable {
  case new, search
  case folder(String)
  case loop(UUID, in: String)
  case chat(UUID)
}
