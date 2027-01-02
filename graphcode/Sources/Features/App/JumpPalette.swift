import Foundation
import GraphcodeKit

/// What ⌘K searches and how it ranks what it finds.
///
/// A workspace of four folders is thirty loops, and the two ways to reach one were a
/// sidebar you scroll and a canvas you pan. Neither is a way to reach a loop *whose name
/// you know*. This is that — and because it is, ranking is the whole feature: a palette
/// that puts a substring match above the loop you typed the first three letters of is a
/// palette you stop trusting after the second wrong Return.
///
/// The ranking is in `LoopSearch`. Pure functions over the graphs, so it is checkable without a
/// keystroke.
enum JumpPalette {
  struct Result: Identifiable, Equatable {
    let nodeID: UUID
    let projectPath: String
    let title: String
    let projectName: String
    let loopType: LoopType
    let state: LoopState
    /// Whether the rollup says this one wants a human. Sorts first on an empty query and
    /// breaks ties everywhere else — the palette opens on what you most likely came for.
    let needsHuman: Bool
    var titleMarks: [Range<String.Index>] = []
    /// Why it is here, if its name does not say so.
    var line: LoopSearch.Line?

    var id: UUID { nodeID }

    /// `"Goal · RUNNING · graphcode"`.
    var subtitle: String {
      "\(loopType.displayName) · \(state.displayWord(for: loopType)) · \(projectName)"
    }
  }

  struct Mail: Identifiable, Equatable {
    let message: SidebarMessage
    let projectPath: String
    let projectName: String

    var id: String { "\(projectPath)#\(message.id)" }

    func when(now: Date, calendar: Calendar = .current) -> String {
      let when = SidebarMailRow.when(message.at, now: now, calendar: calendar)
      return "\(projectName), \(when)"
    }
  }

  /// Everything the arrows stop at, in the order it is drawn.
  enum Row: Identifiable, Equatable {
    case loop(Result)
    /// How many loops were found in all.
    case allLoops(Int)
    case mail(Mail)
    case allMail(Int)

    var id: String {
      switch self {
      case .loop(let result): "loop-\(result.projectPath)#\(result.nodeID)"
      case .allLoops: "all-loops"
      case .mail(let mail): mail.id
      case .allMail: "all-mail"
      }
    }

    var isMail: Bool {
      switch self {
      case .loop, .allLoops: false
      case .mail, .allMail: true
      }
    }
  }

  static let mailShownAtFirst = 4

  static func rows(loops: Loops, mail: [Mail], showsAllMail: Bool) -> [Row] {
    let cuts = !showsAllMail && mail.count > mailShownAtFirst
    return loops.shown.map(Row.loop)
      + (loops.hidden > 0 ? [.allLoops(loops.shown.count + loops.hidden)] : [])
      + (cuts ? Array(mail.prefix(mailShownAtFirst)) : mail).map(Row.mail)
      + (cuts ? [.allMail(mail.count)] : [])
  }

  /// Newest first over all projects, by the rule of the sidebar's own search.
  static func mail(query: String, graphs: [(graph: LoopGraph, path: String)]) -> [Mail] {
    let query = SidebarQuery(query)
    guard !query.isEmpty else { return [] }
    return graphs.flatMap { entry in
      SidebarMessage.all(in: entry.graph)
        .filter { !$0.isReceipt && query.matches($0) }
        .map {
          Mail(
            message: $0, projectPath: entry.path, projectName: entry.graph.project.name)
        }
    }
    .sorted { $0.message.at > $1.message.at }
  }

  /// The loop beside which a message of a project with no loop open is shown: who wrote it, who
  /// got it, or any that opens.
  static func host(of message: SidebarMessage, in graph: LoopGraph) -> LoopNode? {
    var ids = [message.senderID]
    if case .loop(_, let id) = message.receiver { ids.append(id) }
    let near = ids.compactMap { $0 }.compactMap { graph.nodes[id: $0] }
    return (near + graph.nodes).first(where: \.opensOnHumanTap)
  }

  struct Loops: Equatable {
    var shown: [Result] = []
    var hidden = 0
  }

  /// Nothing typed lists every loop: the ones waiting on a human, then the order of the sidebar.
  /// - Parameter forgives: whether one wrong letter may be overlooked when no loop is found.
  static func loops(
    query: String, graphs: [(graph: LoopGraph, path: String)], attention: Set<UUID>,
    showsAll: Bool = true, forgives: Bool = true
  ) -> Loops {
    let nodes = graphs.flatMap { entry in
      entry.graph.nodes.map { (node: $0, graph: entry.graph, path: entry.path) }
    }
    let all = nodes.map { node, graph, path in
      Result(
        nodeID: node.id, projectPath: path, title: node.title, projectName: graph.project.name,
        loopType: node.loopType, state: node.state, needsHuman: attention.contains(node.id))
    }
    guard !query.allSatisfy(\.isWhitespace) else {
      // A partition, not a sort: `sorted` is not stable.
      return Loops(shown: all.filter(\.needsHuman) + all.filter { !$0.needsHuman })
    }
    let search = LoopSearch(
      zip(nodes, all).map { LoopSearch.Candidate($0.node, shownAs: $1) })
    let found = search.find(query, forgives: forgives)
    let (matches, hidden) = found.shown(all: showsAll)
    let shown = matches.map { match in
      var result = all[match.index]
      result.titleMarks = found.titleMarks(of: match)
      result.line = found.line(of: match)
      return result
    }
    return Loops(shown: shown, hidden: hidden)
  }
}

extension LoopSearch.Candidate {
  init(_ node: LoopNode, shownAs result: JumpPalette.Result) {
    var texts: [LoopSearch.PlacedText] = []
    func add(_ place: LoopSearch.Place, _ text: String?) {
      guard let text, !text.isEmpty else { return }
      texts.append(.init(place: place, text: text))
    }
    add(.goal, node.goal?.summary)
    add(.firstTask, node.firstInstruction)
    add(.firstTask, node.triggerPrompt)
    add(.result, node.resolution?.detail)
    for beat in (node.summary?.beats ?? []).reversed() { add(.summary, beat.text) }
    for pass in (node.summary?.passes ?? []).reversed() { add(.summary, pass.text) }
    self.init(
      title: node.title,
      attributes: [node.loopType.displayName, node.state.displayWord(for: node.loopType)],
      project: result.projectName, texts: texts, needsHuman: result.needsHuman,
      createdAt: node.createdAt)
  }
}
