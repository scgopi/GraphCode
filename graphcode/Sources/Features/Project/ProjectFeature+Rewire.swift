import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Moving a loop under a different parent: dragging an edge's arrowhead onto another
/// card, Cut Loop then Paste Loops Here, and the sidebar's same-folder drop
/// (`reparentRequested`).
///
/// Inside one folder a move is a re-wire — `GraphCommand.retargetEdge` swaps the parent
/// edge's source and nothing is exported, imported or restarted. Across folders it is
/// the transfer pipeline's import followed by deleting the source, and the delete waits
/// for the imported loops to arrive in this graph's broadcast.
extension ProjectFeature {
  struct RewireState: Equatable {
    var cut: CutLoop?
    var pendingMove: MovePlan?
    var notice: RewireNotice?
  }

  /// A loop that has been cut and not yet pasted. Nothing has changed in the daemon:
  /// its parent edge is hidden and its subtree is drawn translucent until a paste
  /// re-wires it or Cancel Cut brings it back.
  struct CutLoop: Equatable {
    let nodeID: UUID
    let edgeID: UUID?
    let subtree: Set<UUID>
    let title: String

    func marker(in projectPath: String) -> NodeClipboard.CutMarker {
      NodeClipboard.CutMarker(projectPath: projectPath, nodeID: nodeID)
    }
  }

  /// A cross-folder move whose import has been sent: the source loops are deleted only
  /// once every imported loop is in this graph.
  struct MovePlan: Equatable, Sendable {
    let sourcePath: String
    let sourceNodeIDs: [UUID]
    let importedNodeIDs: [UUID]
  }

  struct RewireNotice: Equatable {
    let text: String
    let isRefusal: Bool
  }

  @CasePathable
  enum RewireAction: Equatable {
    /// An edge's arrowhead was dropped on a card: the edge's target moves under it.
    case edgeDropped(edgeID: UUID, onto: UUID)
    case cutNodeRequested(UUID)
    /// A long-press or right-click on an edge: cut the loop it arrives at, by that edge.
    case cutEdgeRequested(UUID)
    case cancelCutTapped
    /// Paste, once the pasteboard has been read. `folderLevel` is the sidebar folder
    /// row's paste: the project's top level, whatever the canvas is drilled into.
    case pasteResolved(asChildOf: UUID?, folderLevel: Bool, cut: NodeClipboard.CutMarker?)
    case moveImportSent(MovePlan)
    case noticeDismissed
  }

  /// What a re-parent comes to, decided from the graph alone so it can be tested
  /// without a daemon.
  enum RewirePlan: Equatable {
    case command(GraphCommand, compositeID: UUID?)
    case unchanged
    case refused(EdgeRewireRefusal)
  }

  func reduceRewire(_ state: inout State, _ action: RewireAction) -> Effect<Action> {
    switch action {
    case .edgeDropped(let edgeID, let parentID):
      guard let edge = state.canvasGraph.edges[id: edgeID] else { return .none }
      return apply(
        Self.reparentPlan(state, nodeID: edge.to, under: parentID, preferredEdge: edgeID),
        to: &state, child: edge.to, parent: parentID)

    case .cutNodeRequested(let nodeID):
      return cut(&state, nodeID: nodeID, edgeID: state.canvasGraph.parentEdge(of: nodeID)?.id)

    case .cutEdgeRequested(let edgeID):
      guard let edge = state.canvasGraph.edges[id: edgeID] else { return .none }
      return cut(&state, nodeID: edge.to, edgeID: edgeID)

    case .cancelCutTapped:
      guard let cut = state.rewire.cut else { return .none }
      state.rewire.cut = nil
      let marker = cut.marker(in: state.graph.project.path)
      return .run { _ in await nodeClipboard.clearCut(marker) }

    case .pasteResolved(let parentID, let folderLevel, let marker):
      let path = state.graph.project.path
      guard let marker else {
        return folderLevel
          ? importLoops(projectPath: path, asChildOf: nil, into: nil, from: .clipboard)
          : importLoops(state, asChildOf: parentID, from: .clipboard)
      }
      if marker.projectPath == path,
        let inPlace = pasteInPlace(
          &state, marker: marker, under: parentID, folderLevel: folderLevel)
      {
        return inPlace
      }
      state.rewire.notice = RewireNotice(text: "Moving loops here…", isRefusal: false)
      return folderLevel
        ? importLoops(projectPath: path, asChildOf: nil, into: nil, from: .cut(marker))
        : importLoops(state, asChildOf: parentID, from: .cut(marker))

    case .moveImportSent(let plan):
      state.rewire.pendingMove = plan
      return completeMoveIfLanded(&state)

    case .noticeDismissed:
      state.rewire.notice = nil
      return .none
    }
  }

  /// The sidebar's same-folder drop, and the shared core of every in-folder move.
  func reparent(_ state: inout State, nodeID: UUID, under parentID: UUID?) -> Effect<Action> {
    guard let parentID else {
      return detach(&state, nodeID: nodeID, folderLevel: true, preferredEdge: nil) ?? .none
    }
    return apply(
      Self.reparentPlan(state, nodeID: nodeID, under: parentID, preferredEdge: nil),
      to: &state, child: nodeID, parent: parentID)
  }

  /// Removes the edge a loop sits under, leaving it at the top of its graph. `nil` when
  /// the loop isn't in that graph.
  private func detach(
    _ state: inout State, nodeID: UUID, folderLevel: Bool, preferredEdge: UUID?
  ) -> Effect<Action>? {
    let graph = folderLevel ? state.graph : state.canvasGraph
    let compositeID = folderLevel ? nil : state.openCompositeID
    guard graph.nodes[id: nodeID] != nil else { return nil }
    let edge =
      preferredEdge.flatMap { graph.edges[id: $0] }.flatMap { $0.to == nodeID ? $0 : nil }
      ?? graph.parentEdge(of: nodeID)
    state.rewire.notice = nil
    return edge.map {
      route(.deleteEdge($0.id), in: state.graph.project.path, through: compositeID)
    }
      ?? .none
  }

  /// The graph both loops share and the composite a command for it routes through.
  static func rewireScope(
    _ state: State, _ ids: UUID...
  ) -> (graph: LoopGraph, compositeID: UUID?)? {
    if ids.allSatisfy({ state.canvasGraph.nodes[id: $0] != nil }) {
      return (state.canvasGraph, state.openCompositeID)
    }
    if ids.allSatisfy({ state.graph.nodes[id: $0] != nil }) {
      return (state.graph, nil)
    }
    return nil
  }

  /// Moves `nodeID` under `parentID` by re-wiring `preferredEdge` when it arrives at
  /// `nodeID`, else the edge the canvas lays it out under. A loop with no incoming edge
  /// gets a plain hand-off from its new parent.
  static func reparentPlan(
    _ state: State, nodeID: UUID, under parentID: UUID, preferredEdge: UUID?
  ) -> RewirePlan {
    guard let scope = rewireScope(state, nodeID, parentID) else { return .refused(.noSuchLoop) }
    let graph = scope.graph
    let edge =
      preferredEdge.flatMap { graph.edges[id: $0] }.flatMap { $0.to == nodeID ? $0 : nil }
      ?? graph.parentEdge(of: nodeID)
    guard let edge else {
      if let refusal = graph.reparentRefusal(of: nodeID, under: parentID) {
        return .refused(refusal)
      }
      return .command(
        .createEdge(from: parentID, to: nodeID, spec: EdgeSpec()), compositeID: scope.compositeID)
    }
    if edge.from == parentID { return .unchanged }
    if let refusal = graph.rewireRefusal(
      edgeID: edge.id, expectedFrom: edge.from, newFrom: parentID)
    {
      return .refused(refusal)
    }
    return .command(
      .retargetEdge(id: edge.id, expectedFrom: edge.from, newFrom: parentID),
      compositeID: scope.compositeID)
  }

  private func apply(
    _ plan: RewirePlan, to state: inout State, child: UUID, parent: UUID
  ) -> Effect<Action> {
    switch plan {
    case .unchanged:
      return .none
    case .refused(let refusal):
      state.rewire.notice = RewireNotice(
        text: Self.refusalText(
          refusal, child: title(child, in: state), parent: title(parent, in: state)),
        isRefusal: true)
      return .none
    case .command(let command, let compositeID):
      state.rewire.notice = nil
      return route(command, in: state.graph.project.path, through: compositeID)
    }
  }

  private func cut(_ state: inout State, nodeID: UUID, edgeID: UUID?) -> Effect<Action> {
    guard let node = state.canvasGraph.nodes[id: nodeID] else { return .none }
    let cut = CutLoop(
      nodeID: nodeID, edgeID: edgeID, subtree: state.canvasGraph.subtree(of: nodeID),
      title: node.title)
    state.rewire.cut = cut
    state.rewire.notice = nil
    let path = state.graph.project.path
    return exportBundle(
      from: state.canvasGraph, projectPath: path, nodeIDs: [nodeID],
      suggestedName: node.title, to: .cut(cut.marker(in: path)))
  }

  /// A cut pasted back into its own folder: re-wire, or — pasted on the background —
  /// detach it from its parent. `nil` when the loop and the paste target don't share a
  /// graph (a composite's loop pasted at the top level), which then moves by import.
  private func pasteInPlace(
    _ state: inout State, marker: NodeClipboard.CutMarker, under parentID: UUID?,
    folderLevel: Bool
  ) -> Effect<Action>? {
    let preferred = state.rewire.cut?.nodeID == marker.nodeID ? state.rewire.cut?.edgeID : nil
    let effect: Effect<Action>
    if let parentID {
      guard Self.rewireScope(state, marker.nodeID, parentID) != nil else { return nil }
      let plan = Self.reparentPlan(
        state, nodeID: marker.nodeID, under: parentID, preferredEdge: preferred)
      effect = apply(plan, to: &state, child: marker.nodeID, parent: parentID)
      if case .refused = plan { return effect }
    } else {
      guard
        let detached = detach(
          &state, nodeID: marker.nodeID, folderLevel: folderLevel, preferredEdge: preferred)
      else { return nil }
      effect = detached
    }
    state.rewire.cut = nil
    return .merge(effect, .run { _ in await nodeClipboard.clearCut(marker) })
  }

  /// Called on every broadcast: once all of a pending move's loops have arrived, the
  /// source loops are deleted — never before, so a failed import loses nothing.
  func completeMoveIfLanded(_ state: inout State) -> Effect<Action> {
    guard let plan = state.rewire.pendingMove,
      plan.importedNodeIDs.allSatisfy({ state.graph.containsAtAnyDepth($0) })
    else { return .none }
    state.rewire.pendingMove = nil
    let count = plan.importedNodeIDs.count
    let from = URL(fileURLWithPath: plan.sourcePath).lastPathComponent
    state.rewire.notice = RewireNotice(
      text: count == 1 ? "Moved 1 loop from \(from)." : "Moved \(count) loops from \(from).",
      isRefusal: false)
    return .run { _ in
      for id in plan.sourceNodeIDs {
        try? await orchestratorClient.send(
          .graphCommand(projectPath: plan.sourcePath, command: .deleteNode(id)))
      }
    }
  }

  static func refusalText(_ refusal: EdgeRewireRefusal, child: String, parent: String) -> String {
    switch refusal {
    case .selfParent: "A loop can’t be its own parent."
    case .cycle: "Can’t move “\(child)” under “\(parent)” — “\(parent)” is inside “\(child)”."
    case .duplicate(let kind):
      "“\(parent)” already has a \(kind.displayName.lowercased()) edge to “\(child)”."
    case .noSuchLoop: "“\(child)” and “\(parent)” aren’t in the same graph."
    case .noSuchEdge, .edgeChanged: "That edge changed before the move — try again."
    }
  }

  /// The drag preview's shorter form, sized to sit beside the pointer.
  static func dragRefusalCaption(
    _ refusal: EdgeRewireRefusal?, child: String, parent: String?
  ) -> String {
    switch refusal {
    case .cycle: "Can’t move here — it’s inside “\(child)”"
    case .duplicate: "Already wired from “\(parent ?? "?")”"
    case .selfParent: "A loop can’t be its own parent"
    default: "Can’t move “\(child)” here"
    }
  }

  private func title(_ id: UUID, in state: State) -> String {
    state.canvasGraph.nodes[id: id]?.title ?? state.graph.nodes[id: id]?.title ?? "?"
  }

  private func route(
    _ command: GraphCommand, in projectPath: String, through compositeID: UUID?
  ) -> Effect<Action> {
    .run { _ in
      try? await orchestratorClient.send(
        .graphCommand(
          projectPath: projectPath,
          command: compositeID.map { .subGraphCommand(nodeID: $0, command: command) }
            ?? command))
    }
  }

  /// Paste reads the pasteboard first: a cut marker turns it into a move.
  func resolvePaste(asChildOf parentID: UUID?, folderLevel: Bool) -> Effect<Action> {
    .run { send in
      let marker = await nodeClipboard.cutMarker()
      await send(
        .rewire(.pasteResolved(asChildOf: parentID, folderLevel: folderLevel, cut: marker)))
    }
  }
}
