import ComposableArchitecture
import Foundation
import GraphcodeKit

/// A paste or import on its way into this project: where its placeholder card sits,
/// and — once the import command is sent — which loops will replace it.
struct TransferLandingState: Equatable, Identifiable {
  let id: UUID
  var parentID: UUID?
  var compositeID: UUID?
  /// `nil` while the transfer runs; the fresh ids once the daemon has the import.
  var awaitedNodeIDs: [UUID]?
}

extension ProjectFeature {
  enum TransferAction {
    /// A bundle is ready to move — `AppFeature` hands it to the window's transfer tray.
    case requested(TransferJob)
    case landingBegan(transferID: UUID, TransferJob.Landing)
    case landingEnded(transferID: UUID, nodeIDs: [UUID]?)
    /// A landing's loops never showed up; stop drawing it rather than spin forever.
    case landingExpired(UUID)
    case loopsRevealed([UUID])
    case revealFaded
  }

  private enum TransferCancelID: Hashable {
    case landingExpiry(UUID)
    case revealFade
  }

  static let landingPatience: Duration = .seconds(15)
  static let revealDuration: Duration = .seconds(3)

  func transferTrayReducer(_ state: inout State, _ action: Action) -> Effect<Action> {
    guard case .transfer(let transfer) = action else { return .none }
    @Dependency(\.continuousClock) var clock
    switch transfer {
    case .requested:
      return .none

    case .landingBegan(let id, let landing):
      state.transferLandings[id: id] = TransferLandingState(
        id: id, parentID: landing.parentID, compositeID: landing.compositeID)
      return .cancel(id: TransferCancelID.landingExpiry(id))

    case .landingEnded(let id, let nodeIDs):
      guard let nodeIDs, !nodeIDs.isEmpty else {
        state.transferLandings.remove(id: id)
        return .cancel(id: TransferCancelID.landingExpiry(id))
      }
      state.transferLandings[id: id]?.awaitedNodeIDs = nodeIDs
      Self.settleLandings(&state)
      guard state.transferLandings[id: id] != nil else { return .none }
      return .run { send in
        try await clock.sleep(for: Self.landingPatience)
        await send(.transfer(.landingExpired(id)))
      }
      .cancellable(id: TransferCancelID.landingExpiry(id), cancelInFlight: true)

    case .landingExpired(let id):
      state.transferLandings.remove(id: id)
      return .none

    case .loopsRevealed(let ids):
      state.revealedNodeIDs = Set(ids)
      return .run { send in
        try await clock.sleep(for: Self.revealDuration)
        await send(.transfer(.revealFaded))
      }
      .cancellable(id: TransferCancelID.revealFade, cancelInFlight: true)

    case .revealFaded:
      state.revealedNodeIDs = []
      return .none
    }
  }

  /// Drops every placeholder whose loops the daemon has now broadcast — into the
  /// project's own graph or the composite it was aimed at.
  static func settleLandings(_ state: inout State) {
    let arrived = state.transferLandings.filter { landing in
      guard let awaited = landing.awaitedNodeIDs else { return false }
      let graph =
        landing.compositeID.flatMap { state.graph.nodes[id: $0]?.subGraph } ?? state.graph
      return awaited.allSatisfy { graph.nodes[id: $0] != nil }
    }
    for landing in arrived { state.transferLandings.remove(id: landing.id) }
  }
}
