import Foundation

extension GraphcodeCommand {
  /// A person who opens a finished loop wants its conversation back. A terminal that lost its
  /// session does not know whether the loop is over, and must not bring it back.
  public enum OpenRequest: Equatable, Sendable {
    case open
    case unlessFinished
    /// Answers like `unlessFinished` and starts nothing.
    case check
  }

  /// `node open` will not open the loop however often it is asked. The words go to stderr.
  public static let openRefusedExitCode: Int32 = 3

  /// Why asking for a session of this loop cannot give one, or `nil`.
  public static func refusalToOpen(
    _ nodeID: UUID, in graph: LoopGraph, how: OpenRequest = .open
  ) -> String? {
    if how != .open, let node = graph.nodesAtAnyDepth.first(where: { $0.id == nodeID }),
      node.isResolved, node.state != .stopped
    {
      return "this loop is finished"
    }
    if let node = graph.nodes[id: nodeID] {
      if node.loopType == .composite {
        return "this is a composite, which has no session of its own"
      }
      guard node.state == .stopped else { return nil }
      let reason = node.launchFailure.map { ": \($0.title)" } ?? ""
      return "this loop is stopped\(reason); restart it to run it again"
    }
    guard let inside = graph.nodesAtAnyDepth.first(where: { $0.id == nodeID }) else {
      return "there is no loop \(nodeID.uuidString) in this project any more"
    }
    // The daemon starts these with their composite and keeps the unattended ones alive.
    return inside.runsUnattended && inside.state != .stopped
      ? nil : "this loop is inside a composite; run the composite to start it"
  }
}
