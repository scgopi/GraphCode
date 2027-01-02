import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import UniformTypeIdentifiers

// This reducer is split across focused extensions; its core declaration remains the
// integration point for their shared state and actions.
// swiftlint:disable file_length
/// One open project's graph canvas — one of possibly several the sidebar shows at once
/// (multi-project sidebar follow-up to Phase 4, docs/07-roadmap.md#phase-4--projects).
///
/// Selection (which node's terminal is showing, if any) used to live here, back when
/// only one project could be open at a time — now that the sidebar can show several
/// projects sharing one detail pane, "what's selected" is inherently cross-project, so
/// it moved up to `AppFeature.State.detail`/`.selectedProjectPath`. `.nodeTapped`
/// is still declared here (both the sidebar's node rows and the canvas's node cards are
/// rendered off a project-scoped store), but this feature's own reducer does nothing
/// with it — it's purely a signal `AppFeature`'s parent `Reduce` intercepts.
///
/// Still mirrors whatever `graphcoded` broadcasts for this project rather than owning
/// graph state directly — node/edge-creation actions send a `GraphCommand` (wrapped in
/// `.graphCommand(projectPath:, command:)`) and wait for the resulting `.graphChanged`
/// broadcast; automatic `.handoff` firing happens in the daemon (see
/// `graphcoded/Sources/GraphStore.swift`). `nodePositions` stays local — canvas layout
/// is a UI concern the daemon has no reason to know about. `AppFeature` owns the one
/// daemon subscription for the app's whole lifetime and forwards this project's
/// `DaemonEvent`s in via `.daemonEvent`.
@Reducer
// swiftlint:disable:next type_body_length
struct ProjectFeature {
  @ObservableState
  struct State: Equatable, Identifiable {
    var graph: LoopGraph
    var nodePositions: [UUID: CGPoint] = [:]
    /// The composite the canvas is currently *inside*, if any — see `canvasGraph`.
    ///
    /// A composite is "a graph inside a graph" (docs/01-loop-taxonomy.md), and until this
    /// existed there was no way to get in: the new-loop dialog promised "Add loops inside"
    /// and offered a **Create & open** button, and nothing anywhere could open one or put
    /// a loop in one, so every composite ever created stayed empty for good.
    var openCompositeID: UUID?
    var showingNewNodeForm = false
    /// The form is open and something else is on screen.
    var isFormAside = false
    /// `.goalBased`: what done looks like, when the task itself does not say it.
    var draftDoneWhen = ""
    /// The id the node being drafted will be created under, fixed when the form opens.
    /// Stored rather than letting `NodeDraft.init` default one, because `draft` is
    /// *computed* — a fresh id per access would mean the id sent in `.createNode` and
    /// the id a later `.renameNode` targets were never the same node.
    var draftID = UUID()
    var draftLoopType: LoopType = .goalBased
    var draftTitle = ""
    var draftCheck = ""
    var draftPrompt = ""
    var draftGoal = ""
    var draftPredicate = ""
    /// The goal's optional score — `GoalSpec.metricCommand`, sampled once per cycle
    /// pass. Distinct from the predicate on purpose: one answers "done?", the other
    /// "how is it going?".
    var draftMetric = ""
    var draftMetricDirection: MetricDirection = .maximize
    /// Collapsed by default — a metric is off the path for the common goal loop, and a
    /// command field sitting open invites people to fill it in because it is there.
    var isMetricExpanded = false
    /// The goal's optional token budget (`GoalSpec.tokenBudget`), kept as typed so a
    /// half-edited number never round-trips into a different one. Parsed at draft
    /// assembly (`parsedBudget`); anything that isn't a positive integer travels as
    /// "no budget". Its row collapses for the same reason the metric's does.
    var draftBudget = ""
    var isBudgetExpanded = false
    /// What pressing **Test** on the done check found, and whether one is in flight.
    var doneCheckOutcome: DoneCheckOutcome?
    var isTestingDoneCheck = false
    /// `.turnBased`: what the session is asked to do, and where it pauses.
    var draftFirstInstruction = ""
    var draftPausesBeforeWritesOnly = false
    /// `.sketch`: the optional starting note.
    var draftSketchNote = ""
    /// `.timeBased`: how often, and what to do each time. GraphCode composes the `/loop`
    /// directive from the two — see `ProjectFeature.State.composedTriggerPrompt`.
    var draftInterval: IntervalChoice = .hourly
    /// `.timeBased`, experimental: the daemon holds the timer instead of the prompt
    /// carrying /loop. Offered by the form only while the Settings toggle is on;
    /// always defaults off, per loop — enabling the experiment converts nothing.
    var draftUsesHeartbeat = false
    var draftCustomInterval = ""
    var draftTimedTask = ""
    var draftStopAfter = ""
    /// `.composite`: the schedule this composite is *meant* for. Nothing runs at
    /// creation, so it is a statement of intent until the thing is piloted and armed.
    var draftSchedule: CompositeSchedule = .daily
    var draftScheduleTime = "09:00"
    /// Images pasted or dropped onto the brief field — see `DraftAttachments`.
    var draftAttachments = DraftAttachments()
    var draftBackend: CLISessionBackendKind = .claudeCode
    var draftModelTier: ModelTier?
    /// Picked in Nod's model menu for this loop alone.
    var draftNodPick: NodPick?
    var draftWorktree: WorktreeSelection = .none
    var draftBranch = ""
    /// A composite draft's carried sub-graph — empty for a hand-made composite,
    /// populated when a template brought its children along (see
    /// `TemplateSettings.graphJSON`). The same field `.createNode`'s cross-graph
    /// spawn path fills.
    var draftSubGraph: LoopGraph?
    /// Set when the form was opened from a node card's + handle: the node the new loop
    /// hangs off. Creation then also draws a hand-off edge from it — see
    /// `createNodeConfirmed`.
    var draftParentNodeID: UUID?
    /// Whether the open form makes a custody child (`.newChildLoopTapped`) rather
    /// than a handed-off one (`.addChildNodeTapped`).
    var draftParentIsCustodial = false
    /// Worktrees already present in this project's repository, loaded when the form
    /// opens. Empty for a folder that isn't a git repo — the picker then only offers
    /// "None" and "New branch", and creating one simply fails and reports why.
    var availableWorktrees: [WorktreeRef] = []
    var connectionError: String?

    /// Set when an edge has been dragged but not yet confirmed — dropping onto a node
    /// opens the editor (docs/06-ux-terminals.md#creating-edges) instead of committing
    /// a default `.handoff` straight away.
    var pendingEdge: PendingEdge?

    /// Set while the "delete this loop?" confirmation is up. Deleting a node also kills
    /// its detached session, so it gets a confirmation where deleting an edge — which
    /// only removes a relationship — doesn't.
    var nodePendingDeletion: UUID?

    /// Set while the rename prompt is up, with `draftRenameTitle` holding what has been
    /// typed so far. Two fields rather than one optional draft struct, to match how
    /// `nodePendingDeletion` and the creation form's `draft*` fields already work here.
    var nodePendingRename: UUID?
    var draftRenameTitle = ""

    /// Set while a promotion form is up — a sketch taking a shape, or a goal or time loop
    /// swapping to the other: which loop, which shape it is taking, and the one field
    /// that shape asks for. Flat fields to match how the rename prompt and the creation
    /// form's `draft*` fields already work here.
    var nodePendingPromotion: UUID?
    var promotionTarget: LoopType = .goalBased
    var promotionGoal = ""
    var promotionPausesBeforeWritesOnly = false
    var promotionInterval: IntervalChoice = .hourly
    var promotionCustomInterval = ""
    /// What each pass does when a goal loop turns time-based. A sketch repeats its note;
    /// a goal loop has none, and repeating its withdrawn goal would be the wrong task.
    var promotionTask = ""

    /// Loops a human said really are a beginning, despite having no edges — the answer
    /// to a card's "Mark as entry". View state, not graph state: the graph's own answer
    /// to "does this start something" is its edges, and a stored flag would be a second
    /// answer free to disagree with them. See `CardEntryRole`.
    var declaredEntryIDs: Set<UUID> = []
    /// Whether the open form was started from a lane's entry handle, so the loop it
    /// creates joins `declaredEntryIDs` instead of reading as a loose one.
    var draftDeclaresEntry = false

    /// The sidebar's display order for this project's loops, node ids first-to-last.
    /// Local UI state like `nodePositions`: the daemon's graph carries no ordering a
    /// human chose, so a `graphChanged` broadcast must not clobber a rearrangement —
    /// new nodes append, deleted nodes drop out, and the rest keep their places.
    var sidebarNodeOrder: [UUID] = []

    /// A loop just created from this app's own form, waiting for the daemon's
    /// `graphChanged` broadcast to deliver it — at which point its workspace opens via
    /// `.nodeTapped`. The node can't be opened at creation time because it doesn't
    /// exist locally until the broadcast lands. Only ever set on the form path: a loop
    /// created from the CLI arrives as a bare broadcast with nothing pending, so it
    /// never steals focus.
    var pendingCreatedNodeID: UUID?

    /// Loops whose worktree can be reclaimed right now — set at the resolve moment when
    /// the folder's policy is "Ask me" (see `AppWorktreesReducer`), read by the card's
    /// inline Reclaim/Keep. Keyed by node id; an offer outlives nothing: it drops the
    /// moment its loop is deleted or answered.
    var worktreeReclaimOffers: [UUID: WorktreeAssessment] = [:]

    /// The template feature's own state — New Designs v4 (PROMPT_TEMPLATES.md):
    /// the library, the ⌘T picker, the applied template and the save flow, all on
    /// the store the dialog already runs on. See `TemplateFormState`.
    var templates = TemplateFormState()

    /// This folder's worktree stats, mirrored in by `AppWorktreesReducer` when it loads
    /// them — so the canvas, which only holds a project-scoped store, can put the count
    /// on its own `Worktrees…` menu item.
    var worktreeStats: WorktreeFolderStats?

    /// Pastes and imports in flight into this project, keyed by transfer id — each one a
    /// placeholder card until its loops arrive. See `ProjectFeature+TransferTray.swift`.
    var transferLandings: IdentifiedArrayOf<TransferLandingState> = []
    /// Loops a tray row's click asked to see, ringed on the canvas for a moment.
    var revealedNodeIDs: Set<UUID> = []

    /// Cut, paste-to-move and the edge drag's refusals — see `ProjectFeature+Rewire`.
    var rewire = RewireState()

    /// The machine whose daemon runs this project, `nil` when that is this Mac.
    var host: HostStatus?
    /// Counts what was asked for and held while the host is away, so the notice can answer.
    var heldRequests = 0

    var id: String { graph.project.path }

    init(graph: LoopGraph) {
      self.graph = graph
      self.nodePositions = LaneLayout.positions(forCanvas: graph)
      self.sidebarNodeOrder = graph.nodes.map(\.id)
    }
  }

  // `TransformMode` and `PendingEdge` — the edge editor's draft types — live in
  // `ProjectFeatureState.swift` with the form's other small types.

  enum Action: BindableAction {
    case binding(BindingAction<State>)
    case daemonEvent(DaemonEvent)
    case addNodeButtonTapped(parentBackend: CLISessionBackendKind?)
    /// The lane's origin `+` on the Graph view: a top-level loop, declared an entry
    /// because someone asked for a beginning rather than left one lying around.
    case addEntryLoopTapped
    /// The + handle on a node card: opens the same form, and the created loop gets a
    /// hand-off edge from this node.
    case addChildNodeTapped(UUID)
    /// The context menus' "New Child Node…": a *custody* child — `createdBy` set, the
    /// daemon draws the already-fired link, the loop starts now. Distinct from
    /// `.addChildNodeTapped` (the + handle), which wires an unfired hand-off that
    /// sequences the new loop *after* the parent — under a long-running parent that
    /// meant a loop blocked indefinitely while its session already ran.
    case newChildLoopTapped(UUID)
    case createNodeConfirmed
    case cancelNewNodeForm
    /// Esc, or anything else opened: what was typed stays.
    case newNodeFormPutAside
    case draftTypeChosen(LoopType)
    /// What was typed for a new loop in another folder.
    indirect case draftArrived(State)
    /// What the brief field's images did — see `DraftAttachmentAction`.
    case draftAttachment(DraftAttachmentAction)
    case nodeTapped(UUID)
    /// Drill into a composite — the canvas starts drawing its sub-graph instead.
    case compositeOpened(UUID)
    /// The breadcrumb's way back out to the project's own graph.
    case compositeClosed
    /// This canvas's attention rail. Scoped to this project on purpose: the rail sits on
    /// *this folder's* canvas, so the loop it opens should be one you can see. ⌘⇧R from
    /// the window is the cross-project door — see `AppFeature.reviewAttentionTapped`.
    case reviewAttentionTapped
    /// "Mark as entry" on a loop wired to nothing — see `CardEntryRole`.
    case markAsEntryTapped(UUID)
    /// The **Test** button beside a goal's done check: runs the command exactly the way
    /// `graphcoded` will and reports what happened.
    case doneCheckTestTapped
    case doneCheckTested(passed: Bool, duration: TimeInterval)
    case edgeDrawn(from: UUID, to: UUID)
    case createEdgeConfirmed
    case cancelEdgeForm
    case deleteNodeRequested(UUID)
    case deleteNodeConfirmed
    case deleteNodeCancelled
    case renameNodeRequested(UUID)
    /// The prompt's text field, one keystroke at a time. Not a `binding` because the
    /// field is hosted by `AppView` — see `AppFeature.State.pendingLoopRename` — which
    /// holds the app store rather than any one project's, so it has no `@Bindable`
    /// project store to bind through.
    case renameTitleChanged(String)
    case renameNodeConfirmed
    case renameNodeCancelled
    /// "Promote to…" on a sketch card: opens the one-field form for the chosen target.
    case promoteNodeRequested(UUID, to: LoopType)
    case promotionConfirmed
    case promotionCancelled
    case deleteEdgeTapped(UUID)
    /// The sidebar dropped a drag-to-reorder: the moved ids in their new order, which
    /// take the front of `sidebarNodeOrder`; ids not in the list keep their relative
    /// order behind them.
    case sidebarNodesReordered([UUID])
    case stopNodeTapped(UUID)
    case pilotCompositeTapped(UUID)
    case armCompositeTapped(UUID)
    case refreshUsageTapped
    case worktreesLoaded([WorktreeRef])
    case worktreeCreationFailed(String)
    /// The resolve moment, when this folder's policy is "Ask me" — the card offers
    /// Reclaim/Keep while the human still remembers what the worktree was.
    case worktreeReclaimOffered(nodeID: UUID, assessment: WorktreeAssessment)
    /// Clearing the offer is this scope's job; the removal itself needs `GitClient`
    /// and happens in `AppWorktreesReducer`, which intercepts the same action. The
    /// offer's submodule fact rides along because the offer does not survive it —
    /// git refuses submodule worktrees even clean, so the removal needs its force
    /// flag.
    case reclaimWorktreeTapped(id: UUID, hasSubmodules: Bool)
    case keepWorktreeTapped(UUID)
    /// The canvas background's folder menu. Pure signals like `.nodeTapped`: the sheets
    /// they open are hosted by `AppView`, so `AppWorktreesReducer` intercepts both.
    case worktreeSweepTapped
    case projectSettingsTapped
    /// Export Loop… on a card: the loop and everything descended from it — child
    /// loops, sub-loops, session memory — packaged into a zip the save panel names.
    case exportNodeRequested(UUID)
    /// Export All Loops… on the canvas background: the whole graph as one bundle.
    case exportGraphRequested
    /// Import Loops… — from a card the bundle arrives as that loop's children; from
    /// the canvas background (`nil`) it arrives beside everything else.
    case importLoopsRequested(asChildOf: UUID?)
    /// The sidebar folder row's Export All Loops…: always the *whole project's* graph,
    /// unlike `exportGraphRequested`, which exports whatever canvas is showing — a
    /// folder row means the folder, whether or not its canvas is parked inside a
    /// composite.
    case projectExportRequested
    /// The sidebar folder row's Import Loops…: lands at the project's top level for
    /// the same reason — the folder was named, not the composite its canvas happens
    /// to be drilled into.
    case projectImportRequested
    /// Copy Loop: the same bundle Export Loop… writes, as a temporary zip on the
    /// pasteboard (`NodeClipboard`), so it pastes into Finder, a chat, or any canvas.
    case copyNodeRequested(UUID)
    /// Paste Loops: Import from the pasteboard's zip — under a card when one is named,
    /// beside everything on the canvas otherwise.
    case pasteLoopsRequested(asChildOf: UUID?)
    /// The sidebar folder row's Paste Loops: the project's top level, as
    /// `projectImportRequested`.
    case projectPasteRequested
    /// Move a loop, with its subtree, under `newParent` in this folder: its parent edge is
    /// re-wired to come from `newParent` (`GraphCommand.retargetEdge`), sessions keep
    /// running. `nil` is the folder's top level: the parent edge is removed. Refused with
    /// a notice for self-parenting and cycles. The sidebar's same-folder drop sends this.
    case reparentRequested(nodeID: UUID, newParent: UUID?)
    /// The canvas's edge drag, Cut Loop and cut-aware paste — `ProjectFeature+Rewire`.
    case rewire(RewireAction)
    /// A loop row let go on this folder's row, one of its loop rows, or its canvas.
    /// `AppFeature` decides what it means (`LoopDropPlanner`) — it may involve two folders.
    case loopDropped(LoopDragPayload, onto: LoopDropTarget, move: Bool)
    /// The transfer tray's traffic with this canvas — see `ProjectFeature+TransferTray.swift`.
    case transfer(TransferAction)

    // Templates — New Designs v4 (PROMPT_TEMPLATES.md). See `TemplateFormState`
    // for the state these drive; the verb-by-verb detail lives beside it in
    // `ProjectFeature+Templates.swift`.
    case templatesButtonTapped
    case templatePickerClosed
    case templateQueryChanged(String)
    case templateSelectionMoved(Int)
    case templateTokenJumpRequested
    case templateLibraryRequested
    case startFromTemplateTapped(UUID)
    case templateFocusConsumed
    case templateChosen(UUID)
    case templateLaunched(UUID)
    case templateChipRemoved
    case templateShapeUndone
    case saveTemplateTapped
    case saveLoopTemplateTapped(UUID)
    case saveTemplateConfirmed
    case saveTemplateCancelled
    case templateSaved(PromptTemplate)
    case templateSaveNoticeDismissed
    case templateRelocationTapped
    case templateLibraryChanged([PromptTemplate])
    case detachTemplateTapped(UUID)
  }

  @Dependency(\.gitClient) var gitClient
  /// Names an untitled loop after creation — see `createNodeConfirmed`.
  @Dependency(\.titleSuggestionClient) var titleSuggestionClient
  /// Where every project's node names are registered, so a suggested name can be
  /// checked against all of them — not just this project's.
  @Dependency(\.loopTitleDirectory) var loopTitleDirectory

  @Dependency(\.orchestratorClient) var orchestratorClient
  @Dependency(\.nodeClipboard) var nodeClipboard
  @Dependency(\.templateLibrary) var templateLibrary
  @Dependency(\.remoteAttachmentClient) var remoteAttachmentClient

  /// The one long-lived effect the template feature owns: the directory watch that
  /// keeps `templateLibrary` current while the form is open. Cancelled when the
  /// form closes.
  enum CancelID {
    case templateWatch
    case draftUpload
  }

  var body: some ReducerOf<Self> {
    BindingReducer()
    // Templates live in their own switches — the ⌘T picker, the applied state and
    // Save-as-template — kept beside their state (`TemplateFormState`) and helpers so
    // the main switch below stays about the graph. Three rather than one because each
    // is a switch about one thing; see `ProjectFeature+Templates.swift`.
    Reduce { state, action in templatePickerReducer(&state, action) }
    Reduce { state, action in templateApplyReducer(&state, action) }
    Reduce { state, action in templateSaveReducer(&state, action) }
    Reduce { state, action in transferTrayReducer(&state, action) }
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .daemonEvent(let event):
        switch event {
        case .graphChanged(let broadcast):
          state.connectionError = nil
          let (newGraph, boardChanged) = Self.carryingRoom(broadcast, over: state.graph)
          loopTitleDirectory.register(newGraph.project.path, newGraph)
          Self.absorb(newGraph, into: &state)
          Self.settleLandings(&state)
          // The broadcast that delivers a form-created loop is what makes it openable —
          // switch to it now, the way tapping it would. Matched by id so an unrelated
          // broadcast (another loop finishing, a CLI edit) leaves the pending id waiting.
          let fetch: Effect<Action> = .merge(
            boardChanged
              ? Self.fetchBoard(newGraph.project.path, via: orchestratorClient) : .none,
            completeMoveIfLanded(&state))
          if let pending = state.pendingCreatedNodeID, newGraph.nodes[id: pending] != nil {
            state.pendingCreatedNodeID = nil
            return .merge(fetch, .send(.nodeTapped(pending)))
          }
          return fetch
        case .mailbox(_, let mailbox):
          state.graph.mailroom = mailbox.posts
          state.graph.mailroomDigest = mailbox.digest
        case .errorOccurred(let message):
          state.connectionError = message
        case .recentProjectsListed, .nodesChanged:
          // Not this feature's concern: AppFeature routes the listing to `welcome`
          // and folds a delta into the snapshot it holds before routing it here.
          break
        case .quickChatsListed, .quickChatChanged, .quickChatDeleted, .quickChatActivity,
          .handover, .hostsChanged, .reply, .nod, .nodModels:
          break  // Quick chats belong to no project — AppFeature owns them.
        }
        return .none

      case .addNodeButtonTapped(let parentBackend):
        if parentBackend == nil, state.hasDraftAside {
          state.isFormAside = false
          return .none
        }
        return openNodeForm(&state, backend: parentBackend, parentNodeID: nil)

      case .addEntryLoopTapped:
        return openNodeForm(&state, backend: nil, parentNodeID: nil, declaresEntry: true)

      case .addChildNodeTapped(let parentID):
        // The child inherits its parent's backend, same rule as creating from within an
        // open loop's workspace.
        return openNodeForm(
          &state, backend: state.graph.nodes[id: parentID]?.backend, parentNodeID: parentID)

      case .newChildLoopTapped(let parentID):
        return openNodeForm(
          &state, backend: state.graph.nodes[id: parentID]?.backend, parentNodeID: parentID,
          custodial: true)

      case .cancelNewNodeForm: return cancelNodeForm(&state)

      case .newNodeFormPutAside:
        if state.isDraftBlank { return cancelNodeForm(&state) }
        state.isFormAside = true
        return .none

      case .draftArrived(let other):
        let opening = openNodeForm(&state, backend: nil, parentNodeID: nil)
        state.takeDraft(from: other)
        return opening

      case .draftTypeChosen(let type):
        state.chooseType(type)
        return .none

      case .draftAttachment(let action): return draftAttachment(&state, action)

      case .createNodeConfirmed:
        return confirmCreateNodeAfterUploads(&state)

      // Template actions were handled by the switch above; they land here as
      // no-ops so this switch stays exhaustive, and nothing runs twice.
      case .templatesButtonTapped, .templatePickerClosed, .templateQueryChanged,
        .templateSelectionMoved, .templateTokenJumpRequested, .templateFocusConsumed,
        .templateLibraryRequested, .startFromTemplateTapped, .templateChosen, .templateLaunched,
        .templateChipRemoved,
        .templateShapeUndone, .saveTemplateTapped, .saveLoopTemplateTapped,
        .saveTemplateConfirmed, .saveTemplateCancelled, .templateSaved,
        .templateSaveNoticeDismissed, .templateRelocationTapped, .templateLibraryChanged,
        .detachTemplateTapped, .transfer:
        return .none

      case .worktreeCreationFailed(let message):
        state.connectionError = "Couldn't create worktree: \(message)"
        return .none

      case .worktreesLoaded(let worktrees):
        state.availableWorktrees = worktrees
        return .none

      case .worktreeReclaimOffered(let nodeID, let assessment):
        // Only for a loop that still exists and is still resolved — the assessment ran
        // against a snapshot, and the graph may have moved since.
        guard state.graph.nodes[id: nodeID]?.isResolved == true else { return .none }
        state.worktreeReclaimOffers[nodeID] = assessment
        return .none

      case .reclaimWorktreeTapped(let id, _), .keepWorktreeTapped(let id):
        state.worktreeReclaimOffers[id] = nil
        return .none

      case .worktreeSweepTapped, .projectSettingsTapped:
        // Handled by `AppWorktreesReducer` — the sheets are hosted app-level.
        return .none

      case .nodeTapped:
        // Handled by `AppFeature`'s parent `Reduce`, which owns cross-project
        // selection — nothing to do here.
        return .none

      case .compositeOpened(let nodeID):
        guard state.graph.nodes[id: nodeID]?.loopType == .composite else { return .none }
        state.openCompositeID = nodeID
        return .none

      case .compositeClosed:
        state.openCompositeID = nil
        return .none

      case .doneCheckTestTapped:
        return runDoneCheckTest(&state)

      case .doneCheckTested(let passed, let duration):
        state.isTestingDoneCheck = false
        state.doneCheckOutcome = DoneCheckOutcome(passed: passed, duration: duration)
        return .none

      case .markAsEntryTapped(let nodeID):
        state.declaredEntryIDs.insert(nodeID)
        return .none

      case .exportNodeRequested(let nodeID):
        // Whichever graph actually holds the loop: a canvas card drilled into a
        // composite lives in the sub-graph, while the sidebar names top-level loops
        // regardless of where the canvas is parked — resolving against the canvas
        // alone made the sidebar's Export a silent no-op whenever a composite was
        // open. Memory paths are keyed by the *project*, the same at any depth.
        let graph =
          state.canvasGraph.nodes[id: nodeID] != nil ? state.canvasGraph : state.graph
        guard let node = graph.nodes[id: nodeID] else { return .none }
        return exportBundle(
          from: graph, projectPath: state.graph.project.path,
          nodeIDs: [nodeID], suggestedName: node.title, to: .savePanel)

      case .copyNodeRequested(let nodeID):
        let graph =
          state.canvasGraph.nodes[id: nodeID] != nil ? state.canvasGraph : state.graph
        guard let node = graph.nodes[id: nodeID] else { return .none }
        return exportBundle(
          from: graph, projectPath: state.graph.project.path,
          nodeIDs: [nodeID], suggestedName: node.title, to: .clipboard)

      case .exportGraphRequested:
        return exportBundle(
          from: state.canvasGraph, projectPath: state.graph.project.path,
          nodeIDs: nil, suggestedName: state.graph.project.name, to: .savePanel)

      case .importLoopsRequested(let parentID):
        return importLoops(state, asChildOf: parentID, from: .openPanel)

      case .pasteLoopsRequested(let parentID):
        return resolvePaste(asChildOf: parentID, folderLevel: false)

      case .reparentRequested(let nodeID, let newParent):
        return reparent(&state, nodeID: nodeID, under: newParent)

      case .rewire(let action):
        return reduceRewire(&state, action)

      case .projectExportRequested:
        return exportBundle(
          from: state.graph, projectPath: state.graph.project.path,
          nodeIDs: nil, suggestedName: state.graph.project.name, to: .savePanel)

      case .projectImportRequested:
        return importLoops(
          projectPath: state.graph.project.path, asChildOf: nil, into: nil, from: .openPanel)

      case .projectPasteRequested:
        return resolvePaste(asChildOf: nil, folderLevel: true)

      case .loopDropped:
        return .none

      case .reviewAttentionTapped:
        // Oldest first: the loop that has been waiting longest is the one to answer,
        // and it is the same rule the window's ⌘⇧R follows.
        guard let oldest = state.attentionItems.oldestFirst.first else { return .none }
        return .send(.nodeTapped(oldest.nodeID))

      case .edgeDrawn(let from, let to):
        guard from != to else { return .none }
        state.pendingEdge = PendingEdge(from: from, to: to)
        return .none

      case .cancelEdgeForm:
        state.pendingEdge = nil
        return .none

      case .deleteNodeRequested(let nodeID):
        state.nodePendingDeletion = nodeID
        return .none

      case .deleteNodeCancelled:
        state.nodePendingDeletion = nil
        return .none

      case .deleteNodeConfirmed:
        guard let nodeID = state.nodePendingDeletion else { return .none }
        state.nodePendingDeletion = nil
        // The card keeps its place until the broadcast lands, at which point the whole
        // canvas is laid out again without it. Dropping the position here instead would
        // teleport a card that is still on screen to the canvas origin for a frame.
        let projectPath = state.graph.project.path
        return .run { _ in
          try? await orchestratorClient.send(
            .graphCommand(projectPath: projectPath, command: .deleteNode(nodeID)))
        }

      case .promoteNodeRequested(let nodeID, let target):
        return openPromotionForm(&state, nodeID: nodeID, target: target)

      case .promotionCancelled:
        state.nodePendingPromotion = nil
        return .none

      case .promotionConfirmed:
        return confirmPromotion(&state)

      case .renameNodeRequested(let nodeID):
        guard let node = state.graph.nodes[id: nodeID] else { return .none }
        state.nodePendingRename = nodeID
        // Prefilled with the title it already has: renaming a loop is almost always
        // amending a name, not writing a new one from nothing.
        state.draftRenameTitle = node.title
        return .none

      case .renameTitleChanged(let title):
        state.draftRenameTitle = title
        return .none

      case .renameNodeCancelled:
        state.nodePendingRename = nil
        state.draftRenameTitle = ""
        return .none

      case .renameNodeConfirmed:
        guard let nodeID = state.nodePendingRename else { return .none }
        let title = state.draftRenameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = state.graph.nodes[id: nodeID]?.title
        state.nodePendingRename = nil
        state.draftRenameTitle = ""
        // Nothing typed, or nothing changed: close the prompt and say nothing. The
        // daemon refuses a blank title anyway (see `GraphStore.renameNode`); this is so
        // an empty field reads as "never mind" rather than as a command that quietly
        // did nothing.
        guard !title.isEmpty, title != current else { return .none }
        return send(state, .renameNode(nodeID, title: title))

      case .sidebarNodesReordered(let orderedIDs):
        let rest = state.sidebarNodeOrder.filter { !orderedIDs.contains($0) }
        state.sidebarNodeOrder = orderedIDs + rest
        // Dragging a row in the sidebar reorders the canvas with it.
        Self.relayOut(&state)
        return .none

      case .stopNodeTapped(let nodeID):
        return send(state, .stopNode(nodeID))

      case .pilotCompositeTapped(let nodeID):
        return send(state, .pilotComposite(nodeID))

      case .armCompositeTapped(let nodeID):
        return send(state, .armComposite(nodeID))

      case .refreshUsageTapped:
        return send(state, .refreshUsage)

      case .deleteEdgeTapped(let edgeID):
        let projectPath = state.graph.project.path
        return .run { _ in
          try? await orchestratorClient.send(
            .graphCommand(projectPath: projectPath, command: .deleteEdge(edgeID)))
        }

      case .createEdgeConfirmed:
        guard let pending = state.pendingEdge else { return .none }
        state.pendingEdge = nil
        let projectPath = state.graph.project.path
        let spec = pending.resolvedSpec
        return .run { _ in
          try? await orchestratorClient.send(
            .graphCommand(
              projectPath: projectPath,
              command: .createEdge(from: pending.from, to: pending.to, spec: spec)))
        }
      }
    }
  }
}

/// The template feature's own state — the library this project is offered, the
/// ⌘T picker, the applied template and the save flow. Nested rather than flat so
/// the dialog's fields stay where they were and everything ⌘T owns reads as one
/// block (`store.templates.…`).
@ObservableState
struct TemplateFormState: Equatable {
  /// What this project is offered: the project's own `.graphcode/templates`
  /// first, then home. Refreshed on every change to either directory, so an
  /// external edit or a `git pull` shows up without a relaunch.
  var library: [PromptTemplate] = []
  var isPickerOpen = false
  var query = ""
  /// The highlighted row, as an index into the *flattened* picker list — one
  /// selection walking two scope groups, which is what ↑↓ means there.
  var selectionIndex: Int?
  /// The template currently shaping the form, with everything needed to
  /// un-apply it: what it set, and the fields as they were before it landed.
  var applied: ProjectFeature.AppliedTemplate?
  /// Which field is being asked to take focus: the brief right after ⏎ fills the
  /// dialog, and then whichever field `⇥` walks to next while tokens are unfilled
  /// (PROMPT_TEMPLATES.md § What a template carries). The consuming field clears it.
  var focusRequest: ProjectFeature.TemplateTokenField?
  /// The save-as-template sheet's context — from the dialog
  /// (`saveTemplateTapped`) or a card's context menu (`saveLoopTemplateTapped`).
  /// One sheet, one field of state, two places it can open.
  var pendingSave: ProjectFeature.TemplateSaveContext?
  /// The quiet line after a save — path plus the offer of the other location,
  /// never a modal. Cleared by the next action the form takes.
  var saveNotice: ProjectFeature.TemplateSaveNotice?
}

extension ProjectFeature {
  /// The loop type the form opens on: the last one a loop was actually created with.
  ///
  /// Set at creation rather than at selection — browsing the chooser is not a
  /// preference, pressing Create is. App-side `UserDefaults` like the other UI
  /// memories (`hasSeenOnboarding`, the rail width): which type someone reaches for
  /// is not a setting the daemon or another machine has any use for.
  static let lastLoopTypeKey = "lastCreatedLoopType"

  static var rememberedLoopType: LoopType {
    loopType(remembered: UserDefaults.standard.string(forKey: lastLoopTypeKey))
  }

  /// No remembered choice lands on Sketch — the type that demands nothing decided
  /// yet, which is the honest opening for someone who hasn't expressed a preference.
  /// Landing on any committed type puts a whole form in front of a person who never
  /// picked it. A stored value nothing can decode (an old build's spelling, a
  /// hand-edited defaults write) gets the same treatment as none.
  ///
  /// Composite is filtered on read as well as never written: the key is app-wide and
  /// only form-creates update it, so one composite made months ago in another project
  /// owned every project's form until the next form-create — the "why does this keep
  /// opening on Composite" report. Values written by older builds are exactly why the
  /// write-side skip alone isn't enough.
  static func loopType(remembered raw: String?) -> LoopType {
    let remembered = raw.flatMap(LoopType.init(rawValue:))
    return remembered == .composite ? .sketch : (remembered ?? .sketch)
  }

  /// Resets the promotion form's fields and opens it for the chosen target — for a sketch
  /// taking any shape, or a goal or time loop taking the other one. The daemon refuses a
  /// stopped loop, so the form never opens on one.
  private func openPromotionForm(
    _ state: inout State, nodeID: UUID, target: LoopType
  ) -> Effect<Action> {
    guard let node = state.graph.nodes[id: nodeID],
      node.loopType == .sketch
        || (node.loopType.retypeTarget == target && node.state != .stopped)
    else { return .none }
    state.nodePendingPromotion = nodeID
    state.promotionTarget = target
    state.promotionGoal = ""
    state.promotionPausesBeforeWritesOnly = false
    state.promotionInterval = .hourly
    state.promotionCustomInterval = ""
    state.promotionTask = ""
    return .none
  }

  /// Sends the promotion the form currently means; a nil `promotion` (empty required
  /// field) leaves the form up, matching the disabled Promote button beside it.
  private func confirmPromotion(_ state: inout State) -> Effect<Action> {
    guard let nodeID = state.nodePendingPromotion, let promotion = state.promotion
    else { return .none }
    state.nodePendingPromotion = nil
    // `promotedBy: nil` — a human in the app, the same attribution the form's other
    // commands carry.
    return send(state, .promoteNode(nodeID, promotion: promotion, promotedBy: nil))
  }

  /// Resets the draft fields and opens the node form — the shared half of
  /// `.addNodeButtonTapped` and `.addChildNodeTapped`.
  ///
  /// The type defaults to whatever was chosen last (`rememberedLoopType`): someone who
  /// always makes goal loops shouldn't re-pick Goal every time. Goal-based before
  /// anything has been created, because a loop that starts itself and knows when it is
  /// finished is what most work wants, where the old turn-based default made a loop
  /// that sits idle until a human opens it — surprising as the *default* outcome of
  /// Create.
  /// Runs the form's done check exactly the way `graphcoded` will — same evaluator,
  /// same shell, same directory (`GoalDraftFields.testButton`).
  private func runDoneCheckTest(_ state: inout State) -> Effect<Action> {
    let command = state.draftPredicate.trimmingCharacters(in: .whitespaces)
    guard !command.isEmpty, !state.isTestingDoneCheck else { return .none }
    state.isTestingDoneCheck = true
    state.doneCheckOutcome = nil
    let directory = state.graph.project.path
    return .run { send in
      let result = await ShellPredicateEvaluator.probe(
        ShellPredicate(command: command, workingDirectory: directory))
      await send(
        .doneCheckTested(
          passed: result?.passed ?? false, duration: result?.duration ?? 0))
    }
  }

  /// One-liner for the several actions that are just "route this straight to the
  /// daemon and wait for the broadcast".
  private func send(_ state: State, _ command: GraphCommand) -> Effect<Action> {
    let projectPath = state.graph.project.path
    return .run { _ in
      try? await orchestratorClient.send(
        .graphCommand(projectPath: projectPath, command: command))
    }
  }
}
