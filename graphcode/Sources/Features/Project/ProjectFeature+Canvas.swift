import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Where a folder canvas's cards go, and what a new graph does to the state derived from
/// it. Split out of `ProjectFeature` the way the template half is: these are the
/// mutations that answer "where is everything", and the reducer body is a list of what
/// the human did, not of how the canvas re-lays itself out.
extension ProjectFeature {
  /// Every position again, from the graph and the sidebar's order — the two things a
  /// card's place depends on, read from one place so no caller can pass one and forget
  /// the other.
  static func relayOut(_ state: inout State) {
    state.nodePositions = LaneLayout.positions(
      forCanvas: state.graph, order: state.sidebarNodeOrder)
  }

  /// Everything a fresh graph changes about the canvas around it: where the cards are,
  /// which reclaim offers still have a loop to belong to, and the human's sidebar order.
  ///
  /// Every card is placed again from the graph that just arrived, rather than only the
  /// ones that are new. Slots handed out at arrival time made the canvas a record of the
  /// order loops turned up in: a hand-off drawn between two cards the layout had no
  /// reason to put near each other ran behind whatever sat between them, and wiring a
  /// graph up changed nothing about how it looked. See `LaneLayout`.
  static func absorb(_ newGraph: LoopGraph, into state: inout State) {
    state.graph = newGraph
    // An offer only makes sense while its loop exists, stays resolved, and still points
    // at the worktree — a restarted or deleted loop takes it with it.
    state.worktreeReclaimOffers = state.worktreeReclaimOffers.filter { id, _ in
      newGraph.nodes[id: id].map { $0.isResolved && $0.worktreeBinding != nil } == true
    }
    // Keep the human's sidebar arrangement across broadcasts: drop ids the graph no
    // longer has, append ones it gained, and touch nothing else.
    let currentIDs = Set(newGraph.nodes.map(\.id))
    state.sidebarNodeOrder.removeAll { !currentIDs.contains($0) }
    for node in newGraph.nodes where !state.sidebarNodeOrder.contains(node.id) {
      state.sidebarNodeOrder.append(node.id)
    }
    if let cut = state.rewire.cut, !newGraph.containsAtAnyDepth(cut.nodeID) {
      state.rewire.cut = nil
    }
    // Last, so the order it lays out by already knows about the loops this graph added.
    relayOut(&state)
  }
}
