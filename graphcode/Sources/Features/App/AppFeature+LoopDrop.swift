import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Loop rows dragged in the sidebar or onto a canvas. A drop arrives in the target
/// folder's scope as `.loopDropped`; this decides what it means (`LoopDropPlanner`) and,
/// for a drop on another folder, walks the transfer through both scopes: export in the
/// source, import in the target, and — for an option-drag move — delete the source
/// only once the import succeeded. Every leg is the shared Export/Import pipeline, so a
/// remote folder at either end works the way Export and Import already do.
extension AppFeature {
  var loopDropReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .projects(.element(_, let projectAction)) = action else { return .none }
      switch projectAction {
      case .loopDropped(let payload, let target, let move):
        @Dependency(\.uuid) var uuid
        let graphs = Dictionary(
          state.projects.map { ($0.id, $0.graph) }, uniquingKeysWith: { first, _ in first })
        let plan = LoopDropPlanner.plan(
          payload, onto: target, move: move, graphs: graphs, transferID: uuid(),
          zipFolder: LoopDropPlanner.zipFolder)
        return perform(plan)

      case .loopTransfer(.exported(let transfer, let succeeded)):
        guard succeeded else { return Self.discardZip(of: transfer) }
        return .send(
          .projects(
            .element(id: transfer.targetPath, action: .loopTransfer(.importRequested(transfer)))))

      case .loopTransfer(.imported(let transfer, let succeeded)):
        let cleanup = Self.discardZip(of: transfer)
        guard succeeded, transfer.isMove else { return cleanup }
        return .merge(
          cleanup,
          .send(
            .projects(
              .element(
                id: transfer.sourcePath, action: .loopTransfer(.sourceRemovalRequested(transfer)))))
        )

      default:
        return .none
      }
    }
  }

  private func perform(_ plan: LoopDropPlan) -> Effect<Action> {
    switch plan {
    case .refused:
      return .none
    case .reparent(let nodeID, let parentID, let projectPath):
      return .send(
        .projects(
          .element(id: projectPath, action: .reparentRequested(nodeID: nodeID, newParent: parentID))
        ))
    case .transfer(let transfer):
      return .send(
        .projects(
          .element(id: transfer.sourcePath, action: .loopTransfer(.exportRequested(transfer)))))
    }
  }

  private static func discardZip(of transfer: LoopTransfer) -> Effect<Action> {
    .run { _ in
      try? FileManager.default.removeItem(at: transfer.zipURL.deletingLastPathComponent())
    }
  }
}
