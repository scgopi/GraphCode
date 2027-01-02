import Foundation
import GraphcodeKit

extension AppSidebarView {
  /// The parents to disclose after a graph change: the ancestor chain of every loop an
  /// edge that wasn't there before now points at.
  ///
  /// Watching the *edges* rather than the nodes is the whole point. A loop created from
  /// a card's + handle is two daemon commands, so it arrives in two broadcasts: the node
  /// first, with no inbound edge and therefore no chain to disclose, and the hand-off
  /// edge second — which moves it from a root row to a child row under a parent that may
  /// well be collapsed. The node set is unchanged by that second broadcast, so keying on
  /// nodes meant nothing looked again and the loop simply had no visible row.
  static func parentsToExpand(
    forEdgesNotIn known: Set<UUID>, in graphs: [LoopGraph]
  ) -> Set<UUID> {
    let targets = graphs.flatMap { $0.edges }.filter { !known.contains($0.id) }.map(\.to)
    return parentsToExpand(for: Set(targets), in: graphs)
  }

  /// The parents to disclose so every newly created loop is visible: each new node's
  /// full inbound-edge chain, walked across every open graph. The sidebar tree nests
  /// by edges, so visibility means the whole chain up to a root — a grandchild behind
  /// a collapsed grandparent is exactly as hidden as one behind its parent. The
  /// visited set guards the walk against edge cycles, which the graph allows.
  static func parentsToExpand(for newIDs: Set<UUID>, in graphs: [LoopGraph]) -> Set<UUID> {
    var parents: Set<UUID> = []
    for newID in newIDs {
      var id = newID
      var visited: Set<UUID> = [newID]
      while let parent = graphs.lazy.compactMap({ graph in
        graph.edges.first { $0.to == id }?.from
      }).first,
        visited.insert(parent).inserted
      {
        parents.insert(parent)
        id = parent
      }
    }
    return parents
  }
}
