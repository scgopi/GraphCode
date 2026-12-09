import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Loop rows dragged in the sidebar or onto a canvas. A drop arrives in the target
/// folder's scope as `.loopDropped`; this decides what it means (`LoopDropPlanner`).
/// Inside one folder that is a reparent. Across folders it is one transfer-tray job that
/// exports from the source and imports into the target through the shared pipeline, so
/// a remote folder at either end works the way Export and Import already do, and the
/// tray shows its progress.
///
/// Every `.move` the tray lands — a drag with ⌥ held, or a Cut pasted into another
/// folder — hands its ids to the target's `moveImportSent`, which deletes the source
/// once the imported loops are in the target's graph. A failed or cancelled transfer
/// never lands, so its source stays.
extension AppFeature {
  var loopDropReducer: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .projects(.element(_, .loopDropped(let payload, let target, let move))):
        @Dependency(\.uuid) var uuid
        let graphs = Dictionary(
          state.projects.map { ($0.id, $0.graph) }, uniquingKeysWith: { first, _ in first })
        let plan = LoopDropPlanner.plan(
          payload, onto: target, move: move, graphs: graphs, transferID: uuid(),
          zipFolder: LoopDropPlanner.zipFolder)
        return perform(plan, state)

      case .transfers(.finished(let id, .success(.landed(let landed)))):
        guard state.transfers.transfers[id: id]?.job.verb == .move,
          let sourcePath = landed.sourceProject,
          state.projects[id: landed.projectPath] != nil
        else { return .none }
        let plan = ProjectFeature.MovePlan(
          sourcePath: sourcePath, sourceNodeIDs: landed.sourceNodeIDs,
          importedNodeIDs: landed.nodeIDs)
        return .send(
          .projects(.element(id: landed.projectPath, action: .rewire(.moveImportSent(plan)))))

      default:
        return .none
      }
    }
  }

  private func perform(_ plan: LoopDropPlan, _ state: State) -> Effect<Action> {
    switch plan {
    case .refused:
      return .none
    case .reparent(let nodeID, let parentID, let projectPath):
      return .send(
        .projects(
          .element(
            id: projectPath, action: .reparentRequested(nodeID: nodeID, newParent: parentID))))
    case .transfer(let transfer):
      guard let source = state.projects[id: transfer.sourcePath],
        let target = state.projects[id: transfer.targetPath]
      else { return .none }
      return .send(.transfers(.start(transferJob(transfer, from: source.graph, to: target))))
    }
  }

  /// A drop on a folder lands at its top level whatever composite its canvas is in; a
  /// drop on a loop follows the loop into the composite it lives in.
  func transferJob(
    _ transfer: LoopTransfer, from graph: LoopGraph, to target: ProjectFeature.State
  ) -> TransferJob {
    let compositeID = transfer.parentID.flatMap {
      target.canvasGraph.nodes[id: $0] != nil ? target.openCompositeID : nil
    }
    let place = TransferJob.placeName(forProjectPath: transfer.targetPath)
    let parentTitle = transfer.parentID.flatMap {
      (target.canvasGraph.nodes[id: $0] ?? target.graph.nodes[id: $0])?.title
    }
    let client = orchestratorClient
    return TransferJob(
      id: transfer.id, verb: transfer.isMove ? .move : .copy, subject: transfer.title,
      destination: parentTitle.map { "“\($0)”" } ?? place,
      landing: .init(
        projectPath: transfer.targetPath, parentID: transfer.parentID, compositeID: compositeID)
    ) { report in
      let folder = transfer.zipURL.deletingLastPathComponent()
      defer { try? FileManager.default.removeItem(at: folder) }
      _ = try await ProjectFeature.exportWork(
        graph: graph, projectPath: transfer.sourcePath, nodeIDs: [transfer.rootID],
        suggestedName: transfer.title, chosen: nil, destination: .file(transfer.zipURL)
      )(report)
      return try await ProjectFeature.importWork(
        chosen: transfer.zipURL, projectPath: transfer.targetPath, place: place,
        parentID: transfer.parentID, compositeID: compositeID, client: client
      )(report)
    }
  }
}
