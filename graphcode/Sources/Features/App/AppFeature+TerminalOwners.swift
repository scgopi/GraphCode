import ComposableArchitecture

extension AppFeature {
  /// Builds the terminals of a project again once another machine runs it. Asked for only when
  /// that may have been decided; the list on disk has the answer, since `hostsChanged` can
  /// be empty while the daemon has not read its own yet.
  var terminalOwnersReducer: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .daemonEvent(.hostsChanged):
        break
      case .daemonEvent(.handover(.changed(let progress))) where progress.outcome != nil:
        break
      default:
        return .none
      }
      let closed = terminalSurfaceClient.retireForNewOwner()
      let open = state.openLoop?.layout.tabs.flatMap(\.surfaces).map(\.id) ?? []
      if !closed.isDisjoint(with: open) { state.openLoop?.terminalGeneration += 1 }
      return .none
    }
  }
}
