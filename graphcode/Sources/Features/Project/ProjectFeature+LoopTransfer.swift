import ComposableArchitecture
import Foundation
import GraphcodeKit

/// One folder's half of a loop dragged to another folder. A transfer spans two project
/// scopes, so `AppFeature` coordinates it (`AppFeature+LoopDrop.swift`); each leg here
/// runs in the scope that owns its graph and reports back. Both legs go through the
/// shared `exportBundle`/`importLoops` pipeline, remote folders included.
extension ProjectFeature {
  @CasePathable
  enum LoopTransferStep: Equatable {
    case exportRequested(LoopTransfer)
    case exported(LoopTransfer, succeeded: Bool)
    case importRequested(LoopTransfer)
    case imported(LoopTransfer, succeeded: Bool)
    /// A move's last leg, sent only after `imported` succeeded.
    case sourceRemovalRequested(LoopTransfer)
  }

  func loopTransferReducer(_ state: inout State, _ action: Action) -> Effect<Action> {
    guard case .loopTransfer(let step) = action else { return .none }
    switch step {
    case .exportRequested(let transfer):
      guard state.graph.nodes[id: transfer.rootID] != nil else {
        return .send(.loopTransfer(.exported(transfer, succeeded: false)))
      }
      return exportBundle(
        from: state.graph, projectPath: state.graph.project.path,
        nodeIDs: [transfer.rootID], suggestedName: transfer.title,
        to: .file(transfer.zipURL)
      ) { .loopTransfer(.exported(transfer, succeeded: $0)) }

    case .importRequested(let transfer):
      // A folder drop lands at the top level whatever composite the canvas is in; a
      // loop drop follows its parent into the composite it lives in.
      let compositeID = transfer.parentID.flatMap {
        state.canvasGraph.nodes[id: $0] != nil ? state.openCompositeID : nil
      }
      return importLoops(
        projectPath: state.graph.project.path, asChildOf: transfer.parentID,
        into: compositeID, from: .file(transfer.zipURL)
      ) { .loopTransfer(.imported(transfer, succeeded: $0)) }

    case .sourceRemovalRequested(let transfer):
      let projectPath = state.graph.project.path
      let present = transfer.nodeIDs.filter { state.graph.nodes[id: $0] != nil }
      return .run { _ in
        for nodeID in present {
          try? await orchestratorClient.send(
            .graphCommand(projectPath: projectPath, command: .deleteNode(nodeID)))
        }
      }

    case .exported, .imported:
      return .none
    }
  }
}
