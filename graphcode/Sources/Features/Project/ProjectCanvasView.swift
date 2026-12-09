import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// One project's pan/zoom graph canvas — the detail-pane content `AppView` shows when
/// a project is selected and no node's terminal is open. Renamed from Phase 4's
/// `ProjectView` in the multi-project sidebar follow-up (docs/07-roadmap.md#phase-4
/// --projects): the `NavigationSplitView` shell, the "‹ Projects" button, and the
/// detail-vs-canvas branching all moved up to `AppView`/`AppFeature`, since a shared
/// sidebar and detail pane across several open projects isn't this view's concern
/// anymore — this is now just the canvas itself, still scoped to one project's store.
///
/// The "New Node" toolbar button and its sheet stay together here rather than moving to
/// the sidebar: this view only renders while its project's canvas is the visible detail
/// content, so the button is naturally unavailable while a node's terminal is showing
/// instead — no separate enablement logic needed.
struct ProjectCanvasView: View {
  @Bindable var store: StoreOf<ProjectFeature>

  /// Where this canvas is looking. Shared with the Graph overview — see
  /// `CanvasTransform` for why the scale and offset are one value with arithmetic on it
  /// rather than two numbers the gestures nudge.
  @State private var transform = CanvasTransform()
  @State private var dragOffset: CGSize = .zero
  /// The scale the current pinch started from. `MagnifyGesture.magnification` is
  /// relative to the start of *that* gesture, so without a captured baseline every new
  /// pinch would snap the canvas back to 1× before it moved anywhere.
  @State private var pinchBaseScale: CGFloat?
  @State private var viewport: CGSize = .zero
  /// What the cards' elapsed labels are measured against, advanced by the window's one
  /// 30-second tick — see `CanvasClock`.
  @State private var now = Date()
  /// The in-flight edge drag. Not `private` because `connectorHandle` — which sets
  /// them — lives in `ProjectCanvasForms.swift`, and Swift scopes `private` to a file.
  /// The edge a click has lit, if any — see `EdgeFocus`. Internal because the card layer
  /// lives in `ProjectCanvasCards.swift`.
  @State var edgeFocus: EdgeFocus?
  @State var dragSourceID: UUID?
  @State var dragLocation: CGPoint?
  /// An edge's arrowhead being carried to a new parent — see `EdgeRewirePreview`.
  @State var rewireDrag: RewireDrag?

  struct RewireDrag: Equatable {
    let edgeID: UUID
    let childID: UUID
    var location: CGPoint
  }
  /// A sidebar loop row hovering over this canvas or one of its cards.
  @State var loopDropHover: LoopDropHover?

  /// The canvas's derived values, computed once per body pass — see `body`.
  struct Derived {
    let subGraph: SubGraphLayout
    /// The queue, for the rail. The cards' tints come off the same list — one rollup,
    /// read twice, so the rail can never name a loop the cards don't mark.
    let attentionItems: [AttentionItem]
    let attentionReasons: [UUID: AttentionReason]
    /// Where each loop sits in "where does the graph begin" — one walk of the edge list
    /// for the whole canvas rather than one per card.
    let entryRoles: [UUID: CardEntryRole]

    init(
      subGraph: SubGraphLayout, attentionItems: [AttentionItem],
      entryRoles: [UUID: CardEntryRole]
    ) {
      self.subGraph = subGraph
      self.attentionItems = attentionItems
      self.entryRoles = entryRoles
      attentionReasons = Dictionary(
        attentionItems.map { ($0.nodeID, $0.reason) }, uniquingKeysWith: { first, _ in first })
    }
  }

  /// Everything the canvas draws that is *derived* from the store rather than stored in
  /// it, built exactly once per body pass and handed down to the layers.
  ///
  /// This is a performance contract, not a style choice. `SubGraphLayout` walks every
  /// composite's sub-graph recursively and `attentionReasons` rolls the whole graph up,
  /// and both used to be computed properties the layers read directly — so one body pass
  /// built the sub-graph layout five times over, and `attentionReason(for:)` re-rolled the
  /// entire graph three times *per card*, which is quadratic in the number of loops. A pan
  /// re-evaluates this body on every pointer event, so all of that landed on the main
  /// thread at gesture rate. Read each derived value once, here, and pass it along.
  var body: some View {
    let derived = Derived(
      subGraph: SubGraphLayout(nodes: store.canvasGraph.nodes, positions: store.nodePositions),
      attentionItems: store.attentionItems,
      entryRoles: CardEntryRole.roles(
        in: store.canvasGraph, declaredEntries: store.declaredEntryIDs))

    return VStack(spacing: 0) {
      TemplateSaveNoticeBar(store: store)
      if let connectionError = store.connectionError {
        Text("Not connected to graphcoded: \(connectionError)")
          .font(.caption)
          .foregroundStyle(.white)
          .frame(maxWidth: .infinity)
          .padding(6)
          .background(Color.red)
      }
      if let composite = store.openComposite {
        compositeBreadcrumb(composite)
      }
      CanvasRewireBar(
        cutTitle: store.rewire.cut?.title,
        notice: store.rewire.notice,
        onCancelCut: { store.send(.rewire(.cancelCutTapped)) },
        onDismissNotice: { store.send(.rewire(.noticeDismissed)) })
      canvas(derived)
        .overlay { emptyState }
        .overlay(alignment: .bottomTrailing) {
          CanvasZoomControls(
            transform: $transform, viewport: viewport, content: contentSize(derived.subGraph))
        }
        // On the canvas itself, top-right, rather than in the window toolbar: up there
        // it fused into one grey pill with the system chrome and read as furniture.
        // A quiet + in system materials, not a filled accent pill — HIG-style: the
        // affordance should be findable, not the loudest thing on the canvas.
        .overlay(alignment: .topTrailing) {
          CanvasAddButton(help: "New Node") {
            store.send(.addNodeButtonTapped(parentBackend: nil))
          }
          .padding(.trailing, 20)
          .padding(.top, 18)
        }
        // In screen space, so the queue stays put while the graph pans under it. Fed the
        // rollup this body already derived — never its own; see `body`.
        .overlay(alignment: .topLeading) {
          CanvasAttentionRail(items: derived.attentionItems, now: now) {
            store.send(.reviewAttentionTapped)
          }
        }
    }
    .background(Theme.windowBackground)
    .onReceive(CanvasClock.tick) { now = $0 }
    // No folder header in the toolbar on purpose. The canvas is only ever reached by
    // picking a project in the sidebar, which leaves that project's row selected in
    // view. The header belongs on a loop's workspace, where the terminal fills the
    // pane and the project is no longer on screen; see `LoopWorkspaceView.folderHeader`.
    .sheet(isPresented: $store.showingNewNodeForm) {
      NodeDraftForm(store: store)
    }
    // A save started from a card's context menu has no dialog to live in; this is
    // where it presents (PROMPT_TEMPLATES.md § Save as template).
    .modifier(TemplateSaveSheetHost(store: store))
    .sheet(item: $store.pendingEdge) { _ in
      edgeForm
    }
    .sheet(
      isPresented: Binding(
        get: { store.nodePendingPromotion != nil },
        set: { if !$0 { store.send(.promotionCancelled) } })
    ) {
      SketchPromotionForm(store: store)
    }
    // The delete confirmation is deliberately *not* here — it's hosted by `AppView`, so
    // it can also present for a deletion started from the sidebar while this canvas
    // isn't the visible detail pane. See `AppFeature.State.pendingLoopDeletion`.
  }

  /// Scale and offset as the canvas is currently drawn — the committed transform plus
  /// whatever the in-flight pan has moved so far.
  private var liveOffset: CGSize {
    CGSize(
      width: transform.offset.width + dragOffset.width,
      height: transform.offset.height + dragOffset.height)
  }

  /// Where you are when the canvas is showing a composite's insides, and the way back.
  ///
  /// A bar rather than a changed title: the cards below look exactly like the project's
  /// own, so without something saying otherwise an empty composite is indistinguishable
  /// from an empty project — which is how you end up adding loops to the wrong graph.
  private func compositeBreadcrumb(_ composite: LoopNode) -> some View {
    HStack(spacing: 6) {
      Button {
        store.send(.compositeClosed)
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "chevron.left")
          Text(store.graph.project.name)
        }
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)

      Image(systemName: "chevron.right").foregroundStyle(.tertiary)
      Text(composite.title).fontWeight(.medium)
      let count = composite.subGraph?.nodes.count ?? 0
      Text(count == 1 ? "1 loop" : "\(count) loops").foregroundStyle(.secondary)
      Spacer()
    }
    .font(.caption)
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .background(.ultraThinMaterial)
  }

  /// How much room the graph takes up, for actual-size and fit. Measured out to the far
  /// edge of the furthest card rather than to its centre, so fitting doesn't crop the
  /// thing it was asked to fit.
  ///
  /// Takes the already-built sub-graph layout rather than reaching for one: see `body`.
  func contentSize(_ subGraph: SubGraphLayout) -> CGSize {
    let positions = store.canvasGraph.nodes.compactMap { store.nodePositions[$0.id] }
    guard let right = positions.map(\.x).max(), let bottom = positions.map(\.y).max() else {
      return .zero
    }
    let chipBottom = subGraph.placements.map(\.position.y).max() ?? 0
    return CGSize(width: right + 160, height: max(bottom, chipBottom) + 120)
  }

  /// Tells the layout how many rows this pane can show, so a folder with more loose
  /// loops than fit spreads them wider instead of running off the bottom. The reducer
  /// ignores a budget it already has, so this costs nothing until the pane crosses a row.
  private func packToPane(_ size: CGSize) {
    guard size.height > 0 else { return }
    store.send(.canvasRowBudgetChanged(LaneLayout.Metrics.rowBudget(forHeight: size.height)))
  }

  /// Centres the graph, but only while the canvas is still where it started: once
  /// someone has panned or zoomed, their view is theirs and nothing here moves it.
  // Floored at `defaultFitFloor` like the Graph view's own opening fit — an automatic
  // centring must not greet anyone with wallpaper-sized cards; ⌘9 still goes deeper.
  private func centreIfUntouched(in viewport: CGSize, content: CGSize) {
    guard transform == CanvasTransform(), viewport != .zero, content != .zero else {
      return
    }
    transform = .fitting(content, in: viewport, floor: CanvasTransform.defaultFitFloor)
  }

  private func canvas(_ derived: Derived) -> some View {
    let content = contentSize(derived.subGraph)
    // A focus on an edge this canvas no longer draws — deleted, or left behind by
    // drilling into a composite — is no focus at all.
    let focus = edgeFocus.flatMap { focus in
      store.canvasGraph.edges.contains { $0.id.uuidString == focus.edgeID } ? focus : nil
    }
    return GeometryReader { proxy in
      ZStack {
        bandLayer(derived).opacity(focus.sceneryOpacity)
        entryHandleLayer(derived).opacity(focus.sceneryOpacity)
        edgesLayer(focus: focus)
        subGraphLinksLayer(derived.subGraph).opacity(focus.sceneryOpacity)
        nodesLayer(derived.attentionReasons, roles: derived.entryRoles, now: now, focus: focus)
        subGraphChipsLayer(derived.subGraph).opacity(focus.sceneryOpacity)
        dragPreview
      }
      .animation(.easeInOut(duration: 0.18), value: focus)
      .coordinateSpace(name: "canvas")
      .scaleEffect(transform.scale)
      .offset(liveOffset)
      .onAppear {
        viewport = proxy.size
        packToPane(proxy.size)
        centreIfUntouched(in: proxy.size, content: content)
      }
      .onChange(of: proxy.size) { _, size in
        viewport = size
        packToPane(size)
        centreIfUntouched(in: size, content: content)
      }
      // The graph arrives from the daemon a beat after this view does, so the first
      // paint often has nothing to centre on. Re-centring when the content first has a
      // size is what puts the start marker — the leftmost thing on the canvas — on
      // screen instead of hard against the pane's left edge.
      .onChange(of: content) { _, size in centreIfUntouched(in: viewport, content: size) }
    }
    .background {
      // Ruled like graph paper, and glued to the graph rather than to the window: the
      // rules pan and zoom with the nodes, so dragging empty space reads as moving the
      // sheet under you instead of nothing happening. See `NotebookGrid`.
      NotebookGrid(
        cellSize: NotebookGrid.defaultCellSize, offset: liveOffset, scale: transform.scale
      )
      .background(Theme.canvasBackground)
    }
    .contentShape(Rectangle())
    // Clicking empty canvas lets go of a focused edge. Cards and edges take their own
    // clicks first, so only a click that landed on nothing reaches this.
    .onTapGesture { edgeFocus = nil }
    // The canvas *is* the folder here, so right-clicking its background offers what
    // right-clicking the folder offers elsewhere. Cards and edges sit deeper in the
    // hierarchy, so their own menus still win over their areas.
    .contextMenu { folderMenu }
    // A sidebar loop dropped on empty canvas lands as the folder row would take it.
    .onDrop(
      of: [.graphcodeLoop],
      delegate: LoopDropDelegate(
        target: .folder(store.graph.project.path), graph: store.graph, hover: $loopDropHover
      ) { store.send(.loopDropped($0, onto: .folder(store.graph.project.path), move: $1)) }
    )
    .overlay {
      if loopDropHover?.target == .folder(store.graph.project.path) {
        CanvasDropBanner(highlight: loopDropHover?.highlight)
      }
    }
    .gesture(
      DragGesture()
        .onChanged { value in dragOffset = value.translation }
        .onEnded { value in
          transform.offset.width += value.translation.width
          transform.offset.height += value.translation.height
          dragOffset = .zero
        }
    )
    // Trackpad pinch, anchored where the fingers are, exactly as on the Graph overview —
    // `magnification` is relative to the start of this gesture, so it multiplies the
    // scale the pinch began at rather than replacing it.
    .simultaneousGesture(
      MagnifyGesture()
        .onChanged { value in
          let base = pinchBaseScale ?? transform.scale
          pinchBaseScale = base
          transform = transform.zoomed(
            to: base * value.magnification, around: value.startLocation, in: viewport)
        }
        .onEnded { _ in pinchBaseScale = nil }
    )
    .background { CanvasScrollHandler(transform: $transform, viewport: viewport) }
  }

  /// The folder verbs, mirroring the sidebar row's and the lane caption's hygiene
  /// items — same sheets, reached through project-scoped signals because this view
  /// holds no app store. The trailing count answers "is there anything to reclaim"
  /// without opening anything; with nothing reclaimable the item stays, without one.
  @ViewBuilder
  private var folderMenu: some View {
    let path = store.graph.project.path
    if AppWorktreesReducer.tracksWorktrees(path) {
      Button(worktreesMenuTitle) { store.send(.worktreeSweepTapped) }
      Button("Project Settings…") { store.send(.projectSettingsTapped) }
      Button("Open in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }
    // The whole-canvas counterparts to a card's Export Loop…/Import Loops Here…:
    // everything on this canvas as one bundle, and an import that lands beside the
    // existing loops rather than under one of them.
    Divider()
    if !store.canvasGraph.nodes.isEmpty {
      Button("Export All Loops…") { store.send(.exportGraphRequested) }
    }
    Button("Import Loops…") { store.send(.importLoopsRequested(asChildOf: nil)) }
    Button("Paste Loops") { store.send(.pasteLoopsRequested(asChildOf: nil)) }
  }

  private var worktreesMenuTitle: String {
    let reclaimable = store.worktreeStats?.reclaimable ?? 0
    return reclaimable > 0 ? "Worktrees… \(reclaimable)" : "Worktrees…"
  }

  /// Drawn as an overlay rather than as a branch on `canvas` so panning and zooming
  /// stay live underneath: `CanvasEmptyState` fills no hit-testable shape, so drags on
  /// the surrounding space still reach the canvas gesture.
  @ViewBuilder
  private var emptyState: some View {
    if store.canvasGraph.nodes.isEmpty {
      CanvasEmptyState(
        projectName: store.openComposite?.title ?? store.graph.project.name,
        starters: store.firstLaunchStarters,
        onStart: { store.send(.startFromTemplateTapped($0.id)) }
      ) {
        store.send(.addNodeButtonTapped(parentBackend: nil))
      }
      // Only an empty canvas reads the library, and only to fill the starter row.
      .onAppear { store.send(.templateLibraryRequested) }
    }
  }

  // `nodesLayer` — the loop cards, their hover-revealed handles, and their context
  // menu — lives in `ProjectCanvasCards.swift`, split out for size the way the Graph
  // view's cards are in `GraphOverviewCards.swift`.

  /// The band the folder's cards sit in — one, unlabelled, since a project's own canvas
  /// is already entirely that project and a caption naming it would be the pane telling
  /// you where you are.
  ///
  /// This replaced the start marker and its tethers. The marker's job was making a
  /// scatter read as a graph; a band does that with the space the cards already occupy,
  /// and it costs no ink in the canvas's most legible column.
  ///
  /// **Emits a sibling — never wrap this in a container.** Every layer here is placed
  /// with `.position()`, which resolves against *its immediate parent's* frame. These
  /// views have to land directly in `canvas`'s `ZStack`, which fills the pane, so canvas
  /// coordinates and screen coordinates agree. An inner `ZStack` re-bases them onto its
  /// own shrink-to-fit frame, and the band lands somewhere the cards are not.
  @ViewBuilder
  private func bandLayer(_ derived: Derived) -> some View {
    if let rect = bandRect(derived) {
      // Still unlabelled — but the worktree chip rides the band when there is anything
      // to count, because this pane is the folder and disk is a fact about the folder.
      CanvasBandView(
        rect: rect,
        entryPorts: entryPorts(derived),
        worktreeChip: worktreeChip,
        onWorktreeChipTapped: { store.send(.worktreeSweepTapped) })
    }
  }

  /// The `+` on this canvas's origin dot — a second beginning in this folder, the twin
  /// of the one the Graph view puts on every lane.
  ///
  /// It sits where the dot does, and only when there is one: `CanvasBandView` draws the
  /// origin exactly when the canvas has entry ports. An empty canvas has no band at all,
  /// and there the top-right New Node is the way in.
  @ViewBuilder
  private func entryHandleLayer(_ derived: Derived) -> some View {
    if let rect = bandRect(derived), !entryPorts(derived).isEmpty {
      CanvasEntryHandle(help: "New Node in \(store.graph.project.name)") {
        store.send(.addEntryLoopTapped)
      }
      .position(x: rect.minX + CanvasBand.originLane / 2, y: rect.midY)
    }
  }

  /// Absent inside a composite: the chip is about the folder, and a drilled-in canvas
  /// is about the group.
  private var worktreeChip: WorktreeChipModel? {
    let path = store.graph.project.path
    guard store.openCompositeID == nil, AppWorktreesReducer.tracksWorktrees(path)
    else { return nil }
    return WorktreeChipModel(
      stats: store.worktreeStats,
      policy: SettingsModel.shared.settings.worktreePolicy(forProjectPath: path))
  }

  /// The leading-edge port of everything nothing hands off to — roots and loose loops
  /// alike, so the lane's origin reaches every card that would otherwise float.
  private func entryPorts(_ derived: Derived) -> [CGPoint] {
    store.canvasGraph.nodes.compactMap { node in
      let role = derived.entryRoles[node.id]
      guard role == .entry || role == .unwired,
        let centre = store.nodePositions[node.id]
      else { return nil }
      return CGPoint(x: centre.x - LoopCardView.Metrics.size.width / 2, y: centre.y)
    }
  }

  /// Around every card, or `nil` for an empty canvas — a band around nothing is a
  /// rectangle on a blank pane, and `CanvasEmptyState` is already explaining that.
  private func bandRect(_ derived: Derived) -> CGRect? {
    CanvasBand.rect(
      around: store.canvasGraph.nodes.compactMap { store.nodePositions[$0.id] },
      cardSize: LoopCardView.Metrics.size,
      // Captioned exactly when the worktree chip rides the band, so the strip it sits
      // in exists — an unlabelled band otherwise keeps its tighter top.
      captioned: worktreeChip != nil,
      // Only when there is a dot to keep clear of the cards.
      originLane: entryPorts(derived).isEmpty ? 0 : CanvasBand.originLane)
  }

  @ViewBuilder
  private func edgesLayer(focus: EdgeFocus?) -> some View {
    ForEach(store.canvasGraph.forkLinks, id: \.to) { link in
      if let from = store.nodePositions[link.from], let to = store.nodePositions[link.to] {
        ForkLineView(from: from, to: to)
      }
    }
    ForEach(store.canvasGraph.edges.filter { $0.id != store.rewire.cut?.edgeID }) { edge in
      if let from = store.nodePositions[edge.from], let to = store.nodePositions[edge.to] {
        EdgeLineView(
          from: from, to: to, kind: edge.kind, fired: edge.fired, label: edge.cycleLabel,
          emphasis: rewireDrag?.edgeID == edge.id
            ? .dimmed : focus.emphasis(forEdge: edge.id.uuidString),
          onTap: {
            edgeFocus = EdgeFocus.toggling(
              edgeFocus, to: EdgeFocus(edgeID: edge.id.uuidString, from: edge.from, to: edge.to))
          },
          onLongPress: { store.send(.rewire(.cutEdgeRequested(edge.id))) },
          onHeadDrag: { location in
            rewireDrag = RewireDrag(edgeID: edge.id, childID: edge.to, location: location)
          },
          onHeadDrop: { location in
            if let target = hitTestNode(at: location, excluding: edge.to) {
              store.send(.rewire(.edgeDropped(edgeID: edge.id, onto: target)))
            }
            rewireDrag = nil
          }
        )
        .contextMenu {
          Text(edge.canvasSummary)
          Button("Cut Loop") { store.send(.rewire(.cutEdgeRequested(edge.id))) }
          Button("Delete Edge", role: .destructive) {
            store.send(.deleteEdgeTapped(edge.id))
          }
        }
      }
    }
  }

  @ViewBuilder
  private var dragPreview: some View {
    if let dragSourceID, let dragLocation, let source = store.nodePositions[dragSourceID] {
      Path { path in
        path.move(to: source)
        path.addLine(to: dragLocation)
      }
      .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [4]))
    }
    if let rewireDrag, let child = store.nodePositions[rewireDrag.childID] {
      rewirePreview(rewireDrag, child: child)
    }
  }

  private func rewirePreview(_ drag: RewireDrag, child: CGPoint) -> some View {
    let childTitle = nodeTitle(drag.childID)
    let target = hitTestNode(at: drag.location, excluding: drag.childID)
    let refusal = target.flatMap {
      store.canvasGraph.rewireRefusal(edgeID: drag.edgeID, newFrom: $0)
    }
    let caption: String =
      if refusal != nil {
        ProjectFeature.dragRefusalCaption(refusal, child: childTitle, parent: target.map(nodeTitle))
      } else if let target {
        "Move “\(childTitle)” under “\(nodeTitle(target))”"
      } else {
        "Drop on a loop to move “\(childTitle)” under it"
      }
    return EdgeRewirePreview(
      child: child, pointer: drag.location, target: target.flatMap(cardFrame),
      caption: caption, isRefused: refusal != nil)
  }

}

#Preview {
  ProjectCanvasView(
    store: Store(
      initialState: ProjectFeature.State(
        graph: LoopGraph(project: ProjectRef(path: "/tmp/preview", name: "preview"))
      )
    ) { ProjectFeature() }
  )
}
