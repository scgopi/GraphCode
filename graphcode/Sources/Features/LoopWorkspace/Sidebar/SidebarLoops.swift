import Foundation
import GraphcodeKit

/// A loop in the sidebar's list: its name, its dot, and a word only for what is out of the
/// ordinary.
struct SidebarLoop: Identifiable, Equatable {
  let id: UUID
  let title: String
  let tone: LoopTopBarContent.Tone
  /// Always a word, for VoiceOver. On screen a running loop has only its dot.
  let state: String
  let note: String?
  let isRunning: Bool

  var needsYou: Bool { tone == .attention }

  /// What stands behind the name, and what stays when there is no room for all of it.
  var words: (full: String?, short: String?) {
    if isRunning { return (note, note) }
    if let note, note == Self.startsLater { return (note, note) }
    guard let note else { return (state, state) }
    return ("\(note), \(state.lowercased())", state)
  }

  var spoken: String { [title, state, note].compactMap { $0 }.joined(separator: ", ") }

  static let startedThis = "Started this loop"
  static let handsOnToThis = "Hands on to this loop"
  static let startsLater = "Starts when this is done"
  static let notStarted = "Not started"
  static let onFailure = "On failure"
}

/// The loops this one starts, and the ones it came from.
struct SidebarLoops: Equatable {
  let rows: [SidebarLoop]
  let isConnected: Bool

  /// With more than six the first five are shown, so that "Show 2 more" is the least it says.
  static let most = 6
  static let shownAtFirst = 5

  var title: String { isConnected ? "Connected loops" : "Child loops" }

  var count: String {
    let running = rows.count(where: \.isRunning)
    return isConnected || running == 0 ? "\(rows.count)" : "\(rows.count), \(running) running"
  }

  func shown(all: Bool) -> [SidebarLoop] {
    all || rows.count <= Self.most ? rows : Array(rows.prefix(Self.shownAtFirst))
  }

  init(node: LoopNode, graph: LoopGraph) {
    var notes: [UUID: String] = [:]
    var order: [UUID] = []
    func add(_ id: UUID, _ note: String?) {
      guard id != node.id, graph.nodes[id: id] != nil else { return }
      if !order.contains(id) { order.append(id) }
      if notes[id] == nil { notes[id] = note }
    }
    for edge in graph.edges where edge.to == node.id {
      add(
        edge.from,
        edge.from == node.createdBy ? SidebarLoop.startedThis : SidebarLoop.handsOnToThis)
    }
    isConnected = !order.isEmpty
    for edge in graph.edges where edge.from == node.id {
      add(edge.to, graph.nodes[id: edge.to].flatMap { Self.note(edge, $0) })
    }
    let all = order.compactMap { id in
      graph.nodes[id: id].map { Self.row($0, note: notes[id]) }
    }
    rows = all.filter(\.needsYou) + all.filter { !$0.needsYou }
  }

  private static func note(_ edge: LoopEdge, _ target: LoopNode) -> String? {
    if edge.spawnRefusal != nil { return SidebarLoop.notStarted }
    if edge.condition == .onFailure { return SidebarLoop.onFailure }
    let waits = !edge.fired && edge.kind != .message && target.displayState == .idle
    return waits && target.state == .idle ? SidebarLoop.startsLater : nil
  }

  static func row(_ node: LoopNode, note: String? = nil) -> SidebarLoop {
    let shown = node.displayState
    return SidebarLoop(
      id: node.id, title: node.title, tone: LoopTopBarContent.tone(of: shown),
      state: LoopTopBarContent.word(for: node), note: note, isRunning: shown == .running)
  }
}

/// The last results of a goal loop, and how the newest one changed.
struct SidebarPasses: Equatable {
  let count: Int
  /// 0 to 1, oldest first. A higher bar is a better result, also when less is better.
  let bars: [Double]
  let last: String
  let change: String
  let spoken: String

  static let most = 7

  init?(node: LoopNode) {
    let history = node.metricHistory.map(\.value)
    guard history.count >= 2, let newest = history.last else { return nil }
    let values = Array(history.suffix(Self.most))
    let low = values.min() ?? 0
    let high = values.max() ?? 0
    let lessIsBetter = node.goal?.metricDirection == .minimize
    bars = values.map { value in
      guard high > low else { return 0.5 }
      let part = (value - low) / (high - low)
      return lessIsBetter ? 1 - part : part
    }
    count = history.count
    last = LoopCardPresentation.number(newest)
    change = Self.change(from: history[history.count - 2], to: newest, "in this pass")
    spoken =
      "The last \(values.count) passes: " + Self.change(from: values[0], to: newest, "in all")
  }

  private static func change(from old: Double, to new: Double, _ span: String) -> String {
    if new == old { return "no change \(span)" }
    let size = LoopCardPresentation.number(abs(new - old))
    return "\(new > old ? "up" : "down") \(size) \(span)"
  }
}
