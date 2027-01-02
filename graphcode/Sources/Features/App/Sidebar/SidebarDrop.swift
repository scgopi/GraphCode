import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// What letting go of a loop over this row would do.
enum SidebarDropMark: Equatable {
  case onto(LoopDropHighlight)
  case before, after
}

enum SidebarReorder {
  /// Near its edge a row makes room beside it, in its middle it takes the loop under it. Only
  /// loops at the top of one folder have an order of their own.
  static func mark(
    _ dragged: LoopDragPayload, over row: CodeList.Loop, at y: CGFloat, roots: [UUID]
  ) -> SidebarDropMark? {
    guard dragged.projectPath == row.path, dragged.nodeID != row.id, row.depth == 0,
      roots.contains(dragged.nodeID)
    else { return nil }
    let edge = LeftSidebarStyle.loop / 4
    if y < edge { return .before }
    // Under a loop that shows its children, the next line is a child's.
    if y > LeftSidebarStyle.loop - edge, !row.hasChildren || row.isFolded { return .after }
    return nil
  }

  static func moving(_ id: UUID, _ mark: SidebarDropMark, _ target: UUID, in roots: [UUID])
    -> [UUID]
  {
    var order = roots.filter { $0 != id }
    guard let place = order.firstIndex(of: target) else { return roots }
    order.insert(id, at: mark == .before ? place : place + 1)
    return order
  }

  static func roots(_ project: ProjectFeature.State) -> [UUID] {
    let order = project.sidebarNodeOrder
    let roots = project.graph.sidebarRoots
    return order.filter(roots.contains) + roots.filter { !order.contains($0) }
  }
}

@MainActor
struct SidebarDropDelegate: DropDelegate {
  let target: LoopDropTarget
  let row: CodeList.Loop?
  let store: StoreOf<AppFeature>
  @Binding var mark: SidebarDropMark?

  private var movesOnDrop: Bool {
    LoopDropPlanner.movesDrop(optionHeld: NSEvent.modifierFlags.contains(.option))
  }

  private func currentMark(_ info: DropInfo) -> SidebarDropMark? {
    guard let dragged = LoopDragSession.current,
      let project = store.projects[id: target.projectPath]
    else { return nil }
    if let row,
      let beside = SidebarReorder.mark(
        dragged, over: row, at: info.location.y, roots: SidebarReorder.roots(project))
    {
      return beside
    }
    return .onto(
      LoopDropPlanner.highlight(for: dragged, onto: target, move: movesOnDrop, in: project.graph))
  }

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.graphcodeLoop]) }

  func dropEntered(info: DropInfo) { mark = currentMark(info) }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    let next = currentMark(info)
    if mark != next { mark = next }
    switch next {
    case .before, .after: return DropProposal(operation: .move)
    case .onto(let highlight): return DropProposal(operation: highlight.operation)
    case nil: return DropProposal(operation: .forbidden)
    }
  }

  func dropExited(info: DropInfo) { mark = nil }

  func performDrop(info: DropInfo) -> Bool {
    let last = currentMark(info)
    let dragged = LoopDragSession.current
    mark = nil
    LoopDragSession.current = nil
    guard let last, let dragged, let project = store.projects[id: target.projectPath] else {
      return false
    }
    switch last {
    case .onto(.refused): return false
    case .onto:
      send(.loopDropped(dragged, onto: target, move: movesOnDrop))
    case .before, .after:
      guard let row else { return false }
      send(
        .sidebarNodesReordered(
          SidebarReorder.moving(
            dragged.nodeID, last, row.id, in: SidebarReorder.roots(project))))
    }
    return true
  }

  private func send(_ action: ProjectFeature.Action) {
    store.send(.projects(.element(id: target.projectPath, action: action)))
  }
}

/// Chats are only put in order, so a drag of one means nothing outside of this list.
@MainActor
enum ChatDrag {
  static var current: UUID?

  static func begin(_ id: UUID) -> NSItemProvider {
    current = id
    LoopDragSession.current = nil
    let provider = NSItemProvider()
    provider.registerDataRepresentation(
      forTypeIdentifier: UTType.graphcodeLoop.identifier, visibility: .ownProcess
    ) { done in
      done(Data(), nil)
      return nil
    }
    return provider
  }
}

/// A chat let go over a pinned one takes the place above or below it.
@MainActor
struct ChatDropDelegate: DropDelegate {
  let chat: SidebarChats.Chat
  let store: StoreOf<AppFeature>
  @Binding var mark: SidebarDropMark?

  private func currentMark(_ info: DropInfo) -> SidebarDropMark? {
    guard chat.isPinned, LoopDragSession.current == nil, let dragged = ChatDrag.current,
      dragged != chat.id
    else { return nil }
    return info.location.y < LeftSidebarStyle.row / 2 ? .before : .after
  }

  func validateDrop(info: DropInfo) -> Bool { currentMark(info) != nil }
  func dropEntered(info: DropInfo) { mark = currentMark(info) }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    let next = currentMark(info)
    if mark != next { mark = next }
    return DropProposal(operation: next == nil ? .forbidden : .move)
  }

  func dropExited(info: DropInfo) { mark = nil }

  func performDrop(info: DropInfo) -> Bool {
    let last = currentMark(info)
    let dragged = ChatDrag.current
    mark = nil
    ChatDrag.current = nil
    guard let last, let dragged else { return false }
    let pinned = SidebarChats.pinned(store.quickChats).map(\.id)
    store.send(.sidebar(.pinsOrdered(SidebarReorder.moving(dragged, last, chat.id, in: pinned))))
    return true
  }
}

extension View {
  /// One shape for all marks: a row that became another view while a loop is over it would lose
  /// the drop.
  func sidebarDropMark(_ mark: SidebarDropMark?) -> some View {
    var highlight: LoopDropHighlight?
    if case .onto(let onto) = mark { highlight = onto }
    return loopDropHighlight(highlight)
      .overlay(alignment: mark == .after ? .bottom : .top) {
        if mark == .before || mark == .after {
          Capsule().fill(NodTokens.Palette.focusRing).frame(height: 2).padding(.horizontal, 14)
        }
      }
  }
}
