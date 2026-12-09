import Foundation

/// Why moving a loop under a different parent was refused. One value for the daemon,
/// which refuses the command, and the canvas, which refuses the drop before sending it,
/// so both say the same thing.
public enum EdgeRewireRefusal: Equatable, Sendable {
  case noSuchEdge
  case edgeChanged
  case noSuchLoop
  case selfParent
  case cycle
  case duplicate(EdgeKind)

  public var message: String {
    switch self {
    case .noSuchEdge: "move refused: that edge is no longer in this graph"
    case .edgeChanged: "move refused: the edge changed while it was being moved"
    case .noSuchLoop: "move refused: the new parent is not in this graph"
    case .selfParent: "move refused: a loop cannot be its own parent"
    case .cycle: "move refused: a loop cannot move under one of its own descendants"
    case .duplicate(let kind): "move refused: that parent already has a \(kind) edge to it"
    }
  }
}

extension LoopGraph {
  /// `nodeID` and everything that moves with it: edge targets and custody children
  /// (`createdBy`), transitively. The same reach an export takes along.
  public func subtree(of nodeID: UUID) -> Set<UUID> {
    var found: Set<UUID> = [nodeID]
    var frontier = [nodeID]
    while let current = frontier.popLast() {
      let next =
        edges.filter { $0.from == current }.map(\.to)
        + nodes.filter { $0.createdBy == current }.map(\.id)
      for id in next where found.insert(id).inserted {
        frontier.append(id)
      }
    }
    return found
  }

  /// The edge the canvas lays `nodeID` out under: the first that arrives at it.
  public func parentEdge(of nodeID: UUID) -> LoopEdge? {
    edges.first { $0.to == nodeID }
  }

  /// Why `edgeID` may not be re-wired to come from `newFrom`, or `nil` when it may.
  ///
  /// A guarded back-edge is a cycle on purpose, so only an unguarded edge is refused
  /// for landing inside its own target's subtree.
  public func rewireRefusal(
    edgeID: UUID, expectedFrom: UUID? = nil, newFrom: UUID
  ) -> EdgeRewireRefusal? {
    guard let edge = edges[id: edgeID] else { return .noSuchEdge }
    if let expectedFrom, edge.from != expectedFrom { return .edgeChanged }
    guard nodes[id: newFrom] != nil else { return .noSuchLoop }
    guard newFrom != edge.to else { return .selfParent }
    guard edge.cycleGuard != nil || !subtree(of: edge.to).contains(newFrom) else {
      return .cycle
    }
    guard
      !edges.contains(where: {
        $0.id != edgeID && $0.from == newFrom && $0.to == edge.to && $0.kind == edge.kind
      })
    else { return .duplicate(edge.kind) }
    return nil
  }

  /// Re-wire `edgeID` to come from `newFrom`, keeping its id, spec and fire count, so
  /// the target's readiness is exactly what it was before the move. Returns the refusal
  /// instead of applying anything when the move is not allowed.
  @discardableResult
  public mutating func rewireEdge(
    _ edgeID: UUID, expectedFrom: UUID? = nil, newFrom: UUID
  ) -> EdgeRewireRefusal? {
    if let refusal = rewireRefusal(edgeID: edgeID, expectedFrom: expectedFrom, newFrom: newFrom)
    {
      return refusal
    }
    guard let edge = edges[id: edgeID], edge.from != newFrom else { return nil }
    edges[id: edgeID] = LoopEdge(
      id: edge.id, from: newFrom, to: edge.to, spec: edge.spec, fireCount: edge.fireCount)
    return nil
  }

  /// Why `nodeID` may not move under `newParent` at all — before any edge is chosen.
  /// Covers a loop with no incoming edge, which a move gives one.
  public func reparentRefusal(of nodeID: UUID, under newParent: UUID) -> EdgeRewireRefusal? {
    guard nodes[id: nodeID] != nil, nodes[id: newParent] != nil else { return .noSuchLoop }
    guard nodeID != newParent else { return .selfParent }
    guard !subtree(of: nodeID).contains(newParent) else { return .cycle }
    return nil
  }
}
