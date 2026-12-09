import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The window's transfer tray, wired to the projects it moves loops between: a
/// project's `.transfer(.requested)` starts a row, and the tray's delegate calls come
/// back as placeholder cards and the reveal on whichever project they name — which
/// need not be the one that started the transfer.
extension AppFeature {
  @ReducerBuilder<State, Action>
  var transfersReducer: some ReducerOf<Self> {
    Scope(state: \.transfers, action: \.transfers) { TransferTrayFeature() }
    Reduce { state, action in
      switch action {
      case .projects(.element(_, .transfer(.requested(let job)))):
        return .send(.transfers(.start(job)))

      case .transfers(.delegate(.landingBegan(let job))):
        guard let landing = job.landing, state.projects[id: landing.projectPath] != nil else {
          return .none
        }
        return .send(
          .projects(
            .element(
              id: landing.projectPath,
              action: .transfer(.landingBegan(transferID: job.id, landing)))))

      case .transfers(.delegate(.landingEnded(let job, let nodeIDs))):
        guard let path = job.landing?.projectPath, state.projects[id: path] != nil else {
          return .none
        }
        return .send(
          .projects(
            .element(
              id: path, action: .transfer(.landingEnded(transferID: job.id, nodeIDs: nodeIDs))))
        )

      // A cut pasted into another folder: once the import is with the daemon, the target
      // canvas deletes the source as soon as the imported loops are in its broadcast.
      case .transfers(.finished(let id, .success(.landed(let landed)))):
        guard state.transfers.transfers[id: id]?.job.verb == .move,
          let source = landed.sourceProject, state.projects[id: landed.projectPath] != nil
        else { return .none }
        return .send(
          .projects(
            .element(
              id: landed.projectPath,
              action: .rewire(
                .moveImportSent(
                  ProjectFeature.MovePlan(
                    sourcePath: source, sourceNodeIDs: landed.sourceNodeIDs,
                    importedNodeIDs: landed.nodeIDs))))))

      case .transfers(.delegate(.revealLoops(let path, let nodeIDs))):
        guard state.projects[id: path] != nil else { return .none }
        state.openLoop = nil
        state.selectedProjectPath = path
        return .send(.projects(.element(id: path, action: .transfer(.loopsRevealed(nodeIDs)))))

      default:
        return .none
      }
    }
  }
}
