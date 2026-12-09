import Foundation

/// Where a bundle transfer has got to, for a caller that wants to show it. Export walks
/// `fetchingSessions` then `packing`; import walks `unpacking`, `installingSessions`,
/// `importing`. The counted steps report `done` from 0 up to `total`, once per loop, in
/// order — a remote fetch reports as each dial finishes, not in graph order.
public enum TransferStep: Equatable, Sendable {
  case fetchingSessions(done: Int, total: Int)
  case packing
  case unpacking
  case installingSessions(done: Int, total: Int)
  case importing
}

public typealias TransferProgress = @Sendable (TransferStep) -> Void
