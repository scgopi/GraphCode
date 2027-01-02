import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// What a drop target shows while a loop hovers over it.
enum LoopDropHighlight: Equatable, Sendable {
  case copy
  case move
  case reparent
  case refused

  var symbolName: String {
    switch self {
    case .copy: "plus.circle.fill"
    case .move: "arrow.right.circle.fill"
    case .reparent: "arrow.turn.down.right"
    case .refused: "nosign"
    }
  }

  var operation: DropOperation {
    switch self {
    case .copy: .copy
    case .move, .reparent: .move
    case .refused: .forbidden
    }
  }
}

/// The one target under the pointer, so only its row lights up.
struct LoopDropHover: Equatable {
  var target: LoopDropTarget
  var highlight: LoopDropHighlight
}

extension LoopDropPlanner {
  /// The highlight for hovering `payload` over `target`, from the target folder's graph
  /// alone: only a drop inside one folder can be refused for shape (itself, its own
  /// descendant), and that folder's graph is the one in hand.
  static func highlight(
    for payload: LoopDragPayload, onto target: LoopDropTarget, move: Bool,
    in targetGraph: LoopGraph
  ) -> LoopDropHighlight {
    if payload.projectPath != target.projectPath {
      if targetGraph.isGlobal || payload.projectPath == LoopGraphScope.globalPath {
        return .refused
      }
      if case .loop(let id, _) = target, targetGraph.nodes[id: id] == nil { return .refused }
      return move ? .move : .copy
    }
    let plan = plan(
      payload, onto: target, move: move, graphs: [target.projectPath: targetGraph],
      transferID: UUID(), zipFolder: zipFolder)
    switch plan {
    case .refused: return .refused
    case .reparent: return .reparent
    case .transfer: return .copy
    }
  }
}

/// A sidebar row or canvas surface that accepts loop rows.
struct LoopDropDelegate: DropDelegate {
  let target: LoopDropTarget
  let graph: LoopGraph
  @Binding var hover: LoopDropHover?
  let onDrop: (LoopDragPayload, Bool) -> Void

  private var movesOnDrop: Bool {
    LoopDropPlanner.movesDrop(optionHeld: NSEvent.modifierFlags.contains(.option))
  }

  @MainActor
  private func currentHighlight() -> LoopDropHighlight? {
    guard let payload = LoopDragSession.current else { return nil }
    return LoopDropPlanner.highlight(
      for: payload, onto: target, move: movesOnDrop, in: graph)
  }

  func validateDrop(info: DropInfo) -> Bool {
    info.hasItemsConforming(to: [.graphcodeLoop])
  }

  func dropEntered(info: DropInfo) {
    MainActor.assumeIsolated {
      hover = currentHighlight().map { LoopDropHover(target: target, highlight: $0) }
    }
  }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    MainActor.assumeIsolated {
      let highlight = currentHighlight()
      let next = highlight.map { LoopDropHover(target: target, highlight: $0) }
      if hover != next { hover = next }
      return DropProposal(operation: highlight?.operation ?? .forbidden)
    }
  }

  func dropExited(info: DropInfo) {
    if hover?.target == target { hover = nil }
  }

  func performDrop(info: DropInfo) -> Bool {
    MainActor.assumeIsolated {
      defer {
        hover = nil
        LoopDragSession.current = nil
      }
      guard let payload = LoopDragSession.current, currentHighlight() != .refused else {
        return false
      }
      onDrop(payload, movesOnDrop)
      return true
    }
  }
}

extension View {
  /// A row, card or canvas that takes dropped loop rows: lights up while one hovers and
  /// hands the drop on (`ProjectFeature.Action.loopDropped`).
  func loopDropTarget(
    _ target: LoopDropTarget, graph: LoopGraph, hover: Binding<LoopDropHover?>,
    onDrop: @escaping (LoopDragPayload, Bool) -> Void
  ) -> some View {
    loopDropHighlight(hover.wrappedValue?.target == target ? hover.wrappedValue?.highlight : nil)
      .onDrop(
        of: [.graphcodeLoop],
        delegate: LoopDropDelegate(target: target, graph: graph, hover: hover, onDrop: onDrop))
  }

  /// The ring and trailing badge a drop target wears while a loop hovers over it:
  /// accent for a drop that will land, red for one that won't.
  func loopDropHighlight(_ highlight: LoopDropHighlight?) -> some View {
    modifier(LoopDropHighlightModifier(highlight: highlight))
  }
}

struct LoopDropHighlightModifier: ViewModifier {
  let highlight: LoopDropHighlight?

  func body(content: Content) -> some View {
    // Room for the badge only while one shows, so it never covers a row's state dot.
    content
      .padding(.trailing, highlight == nil ? 0 : 20)
      .background {
        if let highlight {
          RoundedRectangle(cornerRadius: 6)
            .fill(tint(highlight).opacity(highlight == .refused ? 0.10 : 0.22))
        }
      }
      .overlay {
        if let highlight {
          RoundedRectangle(cornerRadius: 6)
            .strokeBorder(
              tint(highlight),
              style: StrokeStyle(lineWidth: 1.5, dash: highlight == .refused ? [4, 3] : []))
        }
      }
      .overlay(alignment: .trailing) {
        if let highlight {
          Image(systemName: highlight.symbolName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint(highlight))
            .padding(.trailing, 4)
        }
      }
  }

  private func tint(_ highlight: LoopDropHighlight) -> Color {
    highlight == .refused ? .red : .accentColor
  }
}

enum LoopDragProvider {
  /// A dragged loop row: the in-app reference that folder rows and canvases accept, and
  /// a file promise Finder fulfils by exporting the loop's zip where it was dropped.
  @MainActor
  static func make(for node: LoopNode, in graph: LoopGraph) -> NSItemProvider {
    let payload = LoopDragPayload(projectPath: graph.project.path, nodeID: node.id)
    LoopDragSession.current = payload
    let provider = NSItemProvider()
    provider.suggestedName = NodeClipboard.fileName(for: node.title)
    if let data = try? JSONEncoder().encode(payload) {
      provider.registerDataRepresentation(
        forTypeIdentifier: UTType.graphcodeLoop.identifier, visibility: .ownProcess
      ) { completion in
        completion(data, nil)
        return nil
      }
    }
    // A loop of the Graph has an order there and no other place to go.
    guard !graph.isGlobal else { return provider }
    let title = node.title
    provider.registerFileRepresentation(
      forTypeIdentifier: UTType.zip.identifier, fileOptions: [], visibility: .all
    ) { completion in
      Task {
        let url = LoopDropPlanner.zipFolder
          .appendingPathComponent(UUID().uuidString, isDirectory: true)
          .appendingPathComponent(NodeClipboard.fileName(for: title))
        do {
          _ = try await ProjectFeature.exportWork(
            graph: graph, projectPath: graph.project.path, nodeIDs: [node.id],
            suggestedName: title, chosen: nil, destination: .file(url)
          )({ _ in })
          completion(url, false, nil)
        } catch {
          completion(nil, false, error)
        }
      }
      return nil
    }
    return provider
  }
}

/// A whole canvas lit as a drop target: a ring around the pane and a caption saying
/// what letting go does, since there is no row for a badge to sit on.
struct CanvasDropBanner: View {
  let highlight: LoopDropHighlight?

  var body: some View {
    if let highlight {
      let tint: Color = highlight == .refused ? .red : .accentColor
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(
          tint, style: StrokeStyle(lineWidth: 2, dash: highlight == .refused ? [6, 4] : [])
        )
        .padding(6)
        .overlay(alignment: .top) {
          Label(caption(highlight), systemImage: highlight.symbolName)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(tint))
            .padding(.top, 14)
        }
        .allowsHitTesting(false)
    }
  }

  private func caption(_ highlight: LoopDropHighlight) -> String {
    switch highlight {
    case .copy: "Copy into this folder"
    case .move: "Move into this folder — ⌥ to copy"
    case .reparent: "Move to the top level"
    case .refused: "Can't drop here"
    }
  }
}

extension View {
  /// A folder canvas as a drop target: a sidebar loop let go on empty canvas lands as
  /// the folder row would take it, with the pane-wide banner while it hovers.
  func canvasLoopDrop(
    store: StoreOf<ProjectFeature>, hover: Binding<LoopDropHover?>
  ) -> some View {
    let target = LoopDropTarget.folder(store.graph.project.path)
    return
      self
      .onDrop(
        of: [.graphcodeLoop],
        delegate: LoopDropDelegate(target: target, graph: store.graph, hover: hover) {
          store.send(.loopDropped($0, onto: target, move: $1))
        }
      )
      .overlay {
        if hover.wrappedValue?.target == target {
          CanvasDropBanner(highlight: hover.wrappedValue?.highlight)
        }
      }
  }
}
