import Foundation

/// Applies commands other machines send, each id once.
public actor RelayReceiver {
  public enum Destination: Sendable {
    case store(GraphStore)
    /// The project may be reachable later, so the sender keeps the command.
    case notNow(String)
    /// It never will be, so the sender gives up on it.
    case never(String)
  }

  private let ledger: RelayLedger
  private let destination: @Sendable (String) async -> Destination
  private var applying: [UUID: Task<RelayReply, Never>] = [:]

  /// `destination` finds the store for a project path as the sender spelled it.
  public init(
    ledger: RelayLedger, destination: @escaping @Sendable (String) async -> Destination
  ) {
    self.ledger = ledger
    self.destination = destination
  }

  /// A sender that stops waiting sends the same id again while the first copy may still be
  /// running. The second copy waits for the first one's answer.
  public func receive(_ relayed: RelayedCommand) async -> RelayReply {
    if let running = applying[relayed.id] { return await running.value }
    let task = Task { await apply(relayed) }
    applying[relayed.id] = task
    let reply = await task.value
    applying.removeValue(forKey: relayed.id)
    return reply
  }

  private func apply(_ relayed: RelayedCommand) async -> RelayReply {
    // First of all: the project may have closed, or the loop gone, since this was applied.
    if await ledger.contains(relayed.id) { return .applied }
    do {
      try relayed.validated()
    } catch {
      return .refused("\(error)")
    }
    switch await destination(relayed.projectPath) {
    case .notNow(let reason): return .retryLater(reason)
    case .never(let reason): return .refused(reason)
    case .store(let store):
      let reply = await store.applyRelayed(relayed)
      guard reply == .applied else { return reply }
      do {
        try await ledger.record(relayed)
      } catch {
        await store.deliverRelayed()
        return .retryLater("applied, but the record of it could not be saved: \(error)")
      }
      await store.forgetRelayed(ledger.known(among: store.unrecordedRelays))
      // Not before the record: its flush would hold up the save that follows the typing, and
      // a crash in between types the message again.
      await store.deliverRelayed()
      return .applied
    }
  }
}
