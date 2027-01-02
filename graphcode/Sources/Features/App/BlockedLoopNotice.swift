import Foundation
import GraphcodeKit

/// What the alert for a refused loop tap says — built at the moment of refusal, so it
/// can name the upstream loops the graph is actually waiting on.
struct BlockedLoopNotice: Equatable {
  var title: String
  var message: String

  init(node: LoopNode, graph: LoopGraph?) {
    title = "“\(node.title)” is waiting its turn"
    let upstream = graph?.unfiredUpstreamTitles(of: node.id) ?? []
    let waitingOn =
      upstream.isEmpty
      ? "a hand-off that hasn't fired yet"
      : upstream.map { "“\($0)”" }.joined(separator: " and ") + " to finish"
    // "Released", not "its session starts": firing unblocks the loop and stages the
    // hand-off nudge, but the daemon relaunches a dead unattended session at boot and
    // on the liveness sweep, not at the moment of firing — don't promise more.
    message = "It's waiting on \(waitingOn) — the hand-off will release it automatically."
  }
}
