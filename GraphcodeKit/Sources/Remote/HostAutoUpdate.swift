import Foundation

/// Brings the hosts that own a project of this Mac to its version without a person asking, one
/// after another. The update itself is `HandoverDirector`'s, the same as by hand.
actor HostAutoUpdate {
  struct Timing: Sendable {
    /// Lets a new connection open its projects first.
    var settling: Duration = .seconds(30)
    /// How soon it looks again whether what it waits for is over.
    var look: Duration = .seconds(20)
    var firstPause: Duration = .seconds(60)
    var longestPause: Duration = .seconds(3_600)
    var pauseWhenTooSlow: Duration = .seconds(86_400)
  }

  enum Attempt: Sendable {
    /// Nothing was begun.
    case waits(String)
    /// `nil` also when there was nothing to do.
    case ended((any Error)?)
  }

  init(
    version: String?, supportDirectory: URL, timing: Timing = Timing(),
    attempt: @escaping @Sendable (RemoteProjectLocation) async -> Attempt,
    show: @escaping @Sendable (HostStatus.Update?, _ host: String) async -> Void
  ) {}

  func begin() async {}
  func answered(_ host: String, version: String?) async {}
  func wentAway(_ host: String) {}
  func endedByHand(_ host: String, _ error: (any Error)?) async {}
}
