import ComposableArchitecture
import Foundation
import GraphcodeKit

/// What a machine that runs its own loops does to the app while it is away: the last known
/// loops stay on screen, messages and posts still go, and whatever needs the machine is
/// held here, before any other reducer sees it. Around the whole reducer rather than in it,
/// because the requests start in many places and one that slips through is an error the
/// daemon sends back.
struct HostGuard<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    if let path = state.pathNeedingItsHost(for: action),
      state.projects[id: path]?.isHostAway == true
    {
      state.projects[id: path]?.heldRequests += 1
      if case .openLoop(.primarySurfaceExited) = action {
        // Its own daemon knows whether the loop is over. Here only the dead terminal goes.
        @Dependency(\.terminalSurfaceClient) var terminalSurfaceClient
        let surfaces = state.openLoop?.layout.terminals ?? []
        terminalSurfaceClient.retire(surfaces.filter(\.launchesClaudeCode).map(\.id))
      }
      return dismissal(for: action).map { base.reduce(into: &state, action: $0) } ?? .none
    }
    let effect = base.reduce(into: &state, action: action)
    switch action {
    case .daemonEvent(.hostsChanged(let hosts)):
      state.hosts = hosts
      for path in state.projects.ids { state.updateHost(of: path) }
    case .daemonEvent(.graphChanged(let graph)):
      state.updateHost(of: graph.project.path)
    default:
      break
    }
    return effect
  }

  /// A dialog answers by closing, also when what it asked for is held. The forms with
  /// something typed into them stay open instead and say why they wait.
  private func dismissal(for action: AppFeature.Action) -> AppFeature.Action? {
    guard case .projects(.element(let path, let inner)) = action else { return nil }
    let closing: ProjectFeature.Action
    switch inner {
    case .deleteNodeConfirmed: closing = .deleteNodeCancelled
    case .renameNodeConfirmed: closing = .renameNodeCancelled
    case .createEdgeConfirmed: closing = .cancelEdgeForm
    default: return nil
    }
    return .projects(.element(id: path, action: closing))
  }
}

extension AppFeature.State {
  /// Projects a machine still runs for this Mac that have no row in the sidebar: closed or
  /// removed here, and still working there. Empty until the global graph arrives, which the
  /// app asks for last, so that a launch does not list everything for a moment.
  var projectsWithoutRow: [HostStatus.Project] {
    guard projects.contains(where: \.graph.isGlobal) else { return [] }
    return hosts.flatMap(\.projects).filter { projects[id: $0.path] == nil }
  }

  /// Whether the daemon that runs this project can be asked for something now.
  func isHostAway(_ path: String) -> Bool { projects[id: path]?.isHostAway == true }

  fileprivate mutating func updateHost(of path: String) {
    guard let project = projects[id: path] else { return }
    let host = hosts.first { $0.project(path) != nil }
    guard project.host != host else { return }
    projects[id: path]?.host = host
    if projects[id: path]?.isHostAway == false { projects[id: path]?.heldRequests = 0 }
  }

  /// The project whose own daemon has to carry `action` out, or `nil` when none has to.
  fileprivate func pathNeedingItsHost(for action: AppFeature.Action) -> String? {
    switch action {
    case .projects(.element(let path, .loopDropped(let payload, _, _))):
      return isHostAway(path) ? path : payload.projectPath
    case .projects(.element(let path, let inner)):
      return inner.needsHost ? path : nil
    case .stopNodeTapped(let path, _), .projectDeleteLoopsConfirmed(let path),
      .worktrees(.sweepRequested(let path)):
      return path
    case .openLoop(let inner):
      return inner.needsHost ? openLoop?.projectPath : nil
    case .sessionRestart(.openLoopTapped):
      return openLoop?.projectPath
    default:
      return nil
    }
  }
}

extension ProjectFeature.State {
  var isHostAway: Bool { host.map { !$0.isLive(graph.project.path) } ?? false }

  /// What a control that is off says about it.
  var hostAwayReason: String? {
    guard isHostAway, let host else { return nil }
    switch host.state {
    case .connecting: return "Waiting for \(host.displayName) to answer"
    case .connected: return "\(host.displayName) does not open this project"
    case .away: return "Needs \(host.displayName), which is away"
    case .refused: return "Needs \(host.displayName), which cannot be used as it is"
    }
  }
}

extension ProjectFeature.Action {
  /// Whether the project's own daemon has to carry this out. Spelled out case by case, so
  /// that a new action has to answer it.
  fileprivate var needsHost: Bool {
    switch self {
    case .addNodeButtonTapped, .addEntryLoopTapped, .addChildNodeTapped, .newChildLoopTapped,
      .createNodeConfirmed, .markAsEntryTapped, .doneCheckTestTapped, .edgeDrawn,
      .createEdgeConfirmed, .deleteNodeRequested, .deleteNodeConfirmed, .renameNodeRequested,
      .renameNodeConfirmed, .promoteNodeRequested, .promotionConfirmed, .deleteEdgeTapped,
      .stopNodeTapped, .pilotCompositeTapped, .armCompositeTapped, .refreshUsageTapped,
      .reclaimWorktreeTapped, .worktreeSweepTapped, .exportNodeRequested, .exportGraphRequested,
      .importLoopsRequested, .projectExportRequested, .projectImportRequested,
      .copyNodeRequested, .pasteLoopsRequested, .projectPasteRequested, .reparentRequested,
      .loopDropped, .startFromTemplateTapped, .templateLaunched, .detachTemplateTapped:
      return true
    case .rewire(let inner):
      switch inner {
      case .edgeDropped, .cutNodeRequested, .cutEdgeRequested, .pasteResolved: return true
      case .cancelCutTapped, .moveImportSent, .noticeDismissed: return false
      }
    case .binding, .daemonEvent, .cancelNewNodeForm, .newNodeFormPutAside, .draftTypeChosen,
      .draftArrived, .draftAttachment, .nodeTapped,
      .compositeOpened, .compositeClosed, .reviewAttentionTapped, .doneCheckTested,
      .cancelEdgeForm, .deleteNodeCancelled, .renameTitleChanged, .renameNodeCancelled,
      .promotionCancelled, .sidebarNodesReordered, .worktreesLoaded, .worktreeCreationFailed,
      .worktreeReclaimOffered, .keepWorktreeTapped, .projectSettingsTapped, .transfer,
      .templatesButtonTapped, .templatePickerClosed, .templateQueryChanged,
      .templateSelectionMoved, .templateTokenJumpRequested, .templateLibraryRequested,
      .templateFocusConsumed, .templateChosen, .templateChipRemoved, .templateShapeUndone,
      .saveTemplateTapped, .saveLoopTemplateTapped, .saveTemplateConfirmed,
      .saveTemplateCancelled, .templateSaved, .templateSaveNoticeDismissed,
      .templateRelocationTapped, .templateLibraryChanged:
      return false
    }
  }
}

extension LoopWorkspaceFeature.Action {
  fileprivate var needsHost: Bool {
    switch self {
    case .newTabButtonTapped, .newChatTabTapped, .newTerminalTabTapped, .splitButtonTapped,
      .lastTabClosed, .primarySurfaceExited, .primaryExitAcknowledged, .stopLoopTapped,
      .restartLoopTapped, .nodHandoffTapped, .nodGoalSaved:
      return true
    default:
      return false
    }
  }
}
