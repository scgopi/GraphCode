import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// One loop's terminal workspace — header, this loop's own tab bar (not shared with
/// other loops), and the selected tab's pane(s). Replaces Phase 4's
/// `LoopNodeDetailView`. There's no manual approve/reject bar: a loop resolves itself
/// the moment its Claude Code session exits (see `LoopWorkspaceFeature.primarySurfaceExited`).
struct LoopWorkspaceView: View {
  @Bindable var store: StoreOf<LoopWorkspaceFeature>
  var host: HostStatus?
  var strictReason: String?
  var heldRequests = 0
  /// How many loops the chip in the middle of the title row names. The bar leaves room for it.
  var waitingLoops = 0
  /// Opens the loop that waits longest.
  var onReview: () -> Void = {}

  /// What the loop bar's elapsed label is measured against — the window's one 30s tick,
  /// the same one the canvases' cards use. See `CanvasClock`.
  @State private var now = Date()
  /// Updated when a blank-titled Claude launch hold expires locally so the pane never
  /// stays blocked if a daemon broadcast is delayed.
  @State private var titleHoldNow = Date()
  /// Followed live rather than captured once, like `AppView`'s activity strip: a board
  /// switched on in Settings should appear without a relaunch, and `SettingsModel` is
  /// `@Observable`, so reading it here re-renders on the same pass the toggle does.
  private var mailroomEnabled: Bool { SettingsModel.shared.settings.mailroomEnabled }
  var body: some View { withBar(everything) }

  private var everything: some View {
    HStack(spacing: 0) {
      if !sideCoversChat { workspace }
      if showsSidePanel {
        if !sideCoversChat { sideDivider }
        SidePanelView(store: store, coversChat: sideCoversChat) { ref in
          terminal(
            ref: ref, isActive: store.isSideFocused, isVisible: true, isDimmable: false,
            onFocus: { store.send(.side(.focused)) },
            onExit: { store.send(.side(.tabClosed(ref.id))) })
        } loop: {
          loopTab
        }
        .frame(width: sideCoversChat ? nil : sideWidth)
        .frame(maxWidth: sideCoversChat ? .infinity : nil)
      }
      // Never drawn empty, whatever the toggle says — see `LoopWorkspaceRail.hasContent`.
      if showsRail {
        rail(width: railWidth)
          .overlay(alignment: .leading) { railResizeHandle }
      } else if !store.hasSidePanel, LoopSummaryPresentation.hasContent(node: store.node) {
        // Hidden is not gone: 26 points keeps the loop's state dot and the word, and the
        // ask still gets through. See `SummaryGutter`.
        SummaryGutter(node: store.node, now: now) { store.send(.railToggled) }
      }
    }
    .paneFloor(width: NodTokens.Width.minimumPane, height: 320)
    .onGeometryChange(for: CGFloat.self, of: \.size.width) { totalWidth = $0 }
    .onGeometryChange(for: CGFloat.self) {
      $0.frame(in: .global).minX
    } action: {
      leadingEdge = $0
    }
    .overlay { expandedBoard }
    .onReceive(CanvasClock.tick) { now = $0 }
    .onChange(of: mailroomHasContent, initial: true) { _, hasContent in
      store.send(.mailroomContentChanged(hasContent: hasContent))
    }
    .onChange(of: store.id) { _, _ in
      store.send(.mailroomContentChanged(hasContent: mailroomHasContent))
    }
    .onChange(of: store.node.goal?.summary) { _, _ in
      if store.nodChat != nil { store.send(.chatSurfaceAppeared) }
    }
    .onDisappear { store.send(.workspaceLeft) }
    // The bar over the loop goes in the toolbar, not in the `VStack` above, and the pane
    // does *not* claim the titlebar inset. Both were tried: `.ignoresSafeArea(.top)`
    // does slide content up into the band, but whatever lands there is drawn under the
    // window's titlebar layer and is simply never seen — a plain red rectangle put
    // there is as invisible as this header was. A toolbar item is the supported way
    // into that band, and it puts the loop's name level with the window controls.
  }

  private func rail(width: CGFloat) -> some View {
    LoopWorkspaceRail(
      node: store.node, graph: store.graph, now: now,
      width: width,
      isSummaryFolded: store.isSummaryFolded,
      isBoardFolded: store.isBoardFolded,
      mailroomEnabled: mailroomEnabled,
      seenMailroomPostID: store.seenMailroomPostID,
      sidebar: store.sidebar,
      keyboardRequest: store.chatFocusRequests,
      onSummaryFoldToggled: { store.send(.summaryFoldToggled) },
      onSummaryAnswerTapped: { store.send(.summaryAnswerTapped) },
      onBoardFoldToggled: { store.send(.boardFoldToggled) },
      onBoardExpanded: { store.send(.boardExpandToggled) },
      onTargetTapped: { store.send(.railTargetTapped($0)) },
      onSidebar: { store.send(.sidebar($0)) }
    )
  }

  /// The rail's width mid-drag, before it is committed to the reducer on release.
  @State private var dragWidth: CGFloat?

  /// Whether the resize cursor is currently pushed — see `railResizeHandle`.
  @State private var isOverRailEdge = false

  /// The rail's width this frame.
  ///
  /// Three answers in priority order, and the middle one is the whole of the board's claim
  /// on the window: a drag in progress wins; failing that, a loop carrying a diagram opens
  /// the rail at `boardWidth` **only while nobody has ever set a width themselves**; failing
  /// that, the stored width. A diagram needs room a sentence does not, and 280 points is
  /// four boxes across — but a default is all this is, and one drag retires it for good.
  private var railWidth: CGFloat {
    if let dragWidth { return dragWidth }
    guard !store.hasCustomRailWidth, boardIsShowing else { return store.railWidth }
    return LoopWorkspaceRail.boardWidth
  }

  private var boardIsShowing: Bool {
    !store.isBoardFolded && SummaryBoardPresentation.hasContent(node: store.node)
  }

  /// The board over the panes — see `ExpandedBoardView`. Only ever over a board that is
  /// actually drawable, so the cover cannot open onto nothing if the diagram is cleared
  /// while it is up.
  @ViewBuilder
  private var expandedBoard: some View {
    if store.isBoardExpanded, let board = store.node.board, board.isDrawable {
      ExpandedBoardView(node: store.node, board: board) {
        store.send(.boardExpandToggled)
      }
      .transition(.opacity)
    }
  }

  /// The rail's leading edge, as a grab handle.
  ///
  /// Six points of transparent hit area over the hairline the rail already draws, rather
  /// than a visible splitter: the seam is the affordance, and a second line beside the
  /// first would read as a border that had been drawn twice. Dragging left widens, which
  /// is what the sign flip is for — a right-hand panel grows as the pointer moves away
  /// from its edge.
  private var railResizeHandle: some View {
    Rectangle()
      .fill(.clear)
      .frame(width: 6)
      .contentShape(Rectangle())
      // `push`/`pop` is a stack, and the pop only arrives if the pointer leaves the way it
      // came. Hiding the rail with ⌥G mid-hover, or switching to the canvas, takes the
      // handle out from under the cursor with no exit — and the resize arrows then follow
      // the pointer around the whole app until something else pushes over them.
      .onHover { inside in
        guard inside != isOverRailEdge else { return }
        isOverRailEdge = inside
        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
      }
      .onDisappear {
        guard isOverRailEdge else { return }
        isOverRailEdge = false
        NSCursor.pop()
      }
      .gesture(
        DragGesture(minimumDistance: 1)
          .onChanged { value in
            dragWidth = LoopWorkspaceRail.clamped(store.railWidth - value.translation.width)
          }
          .onEnded { value in
            let settled = LoopWorkspaceRail.clamped(store.railWidth - value.translation.width)
            dragWidth = nil
            store.send(.railWidthChanged(settled))
          }
      )
  }

  @State private var totalWidth: CGFloat = 0
  /// Where the workspace begins in the window: past the sidebar, or at its edge.
  @State private var leadingEdge: CGFloat = 0
  @State private var showsDetails = false
  @State private var sideDragWidth: CGFloat?

  @State private var sideDragStart: CGFloat?

  /// Whether this loop gives the rail anything to say — see `LoopWorkspaceRail`.
  var railHasContent: Bool {
    LoopWorkspaceRail.hasContent(node: store.node, graph: store.graph)
  }

  private var mailroomHasContent: Bool {
    MailroomPresentation.hasContent(graph: store.graph, enabled: mailroomEnabled)
  }

  /// Beside a Nod chat it is a tab of the panel, so that there are never three columns.
  private var showsRail: Bool { store.isRailVisible && railHasContent && !store.hasSidePanel }

  @ViewBuilder
  private var loopTab: some View {
    if railHasContent {
      GeometryReader { pane in rail(width: pane.size.width) }
    } else {
      Text("This loop is not wired to another one, and has nothing on its board.")
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 260)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private var railShortcut: some View {
    Button("") { store.send(.railToggled) }
      .keyboardShortcut("g", modifiers: .option)
      .frame(width: 0, height: 0)
      .opacity(0)
  }

  private var workspace: some View {
    VStack(spacing: 0) {
      // One tab is no choice. Its name is in the details of the bar.
      if store.layout.tabs.count > 1 { tabStrip }
      HostNotice(
        status: host, path: store.projectPath, heldRequests: heldRequests,
        hasOpenTerminal: hasOpenTerminal)
      if !isHostAway, let strictReason { StrictNotice(reason: strictReason) }
      // Every tab's surface(s) stay mounted, all the time — only the selected tab's
      // is visible/hittable. Rendering just the selected tab (as this used to) tears
      // the terminal down and rebuilds it on every switch: `GhosttyTerminalView`
      // doesn't (and can't cheaply) reconnect a live surface to a new session in
      // `updateNSView`, so the *view* only ever reflects whichever tab happened to
      // create it first — switching tabs looked like nothing happened. Keeping every
      // tab's `NSView` alive underneath means switching is instant and shows exactly
      // what that tab's shell was doing, not a fresh reattach.
      ZStack {
        ForEach(store.layout.tabs) { tab in
          let isSelected = tab.id == store.layout.selectedTabID
          paneContent(for: tab)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(workspaceKeyboardShortcuts)
  }

  /// The loop's bar, in the titlebar band.
  ///
  /// `.navigation` rather than `.principal` so it sits left, next to the sidebar's own
  /// controls, instead of floating in the middle of the window.
  ///
  /// macOS 26 gives every toolbar item a glass capsule behind it, which around words reads as
  /// one large button. `sharedBackgroundVisibility(.hidden)` takes the capsule away and leaves
  /// the words; it doesn't exist before macOS 26, and the deployment target is 15, hence the
  /// branch. On 15 the item simply renders without a capsule anyway.
  @ToolbarContentBuilder
  private var barToolbar: some ToolbarContent {
    if #available(macOS 26.0, *) {
      ToolbarItem(placement: .navigation) { topBar }
        .sharedBackgroundVisibility(.hidden)
      ToolbarSpacer(.flexible, placement: .primaryAction)
      if waitingLoops > 0 {
        ToolbarItem(placement: .primaryAction) { needsYou }
          .sharedBackgroundVisibility(.hidden)
        // A small gap: close to the buttons, and not one of them.
        ToolbarSpacer(.fixed, placement: .primaryAction)
      }
    } else {
      ToolbarItem(placement: .navigation) { topBar }
      if waitingLoops > 0 { ToolbarItem(placement: .primaryAction) { needsYou } }
    }
    ToolbarItemGroup(placement: .primaryAction) {
      ForEach(barButtons) { barButton($0) }
    }
  }
}

enum TitleRowProbe { nonisolated(unsafe) static var variant = "asIs" }

extension LoopWorkspaceView {
  @ViewBuilder
  private func withBar(_ view: some View) -> some View {
    if #available(macOS 26.0, *) {
      switch TitleRowProbe.variant {
      case "noBar": view
      case "noSpacer":
        view.toolbar {
          ToolbarItem(placement: .navigation) { topBar }.sharedBackgroundVisibility(.hidden)
          ToolbarItemGroup(placement: .primaryAction) { ForEach(barButtons) { barButton($0) } }
        }
      case "buttonsOnly":
        view.toolbar {
          ToolbarItemGroup(placement: .primaryAction) { ForEach(barButtons) { barButton($0) } }
        }
      case "oneItem":
        view.toolbar {
          ToolbarItem(placement: .navigation) { topBar }.sharedBackgroundVisibility(.hidden)
          ToolbarSpacer(.flexible, placement: .primaryAction)
          ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 0) { ForEach(barButtons) { barButton($0) } }
          }
        }
      case "nameOnly":
        view.toolbar {
          ToolbarItem(placement: .navigation) { topBar }.sharedBackgroundVisibility(.hidden)
        }
      case "plainName":
        view.toolbar {
          ToolbarItem(placement: .navigation) { Text("Name") }.sharedBackgroundVisibility(.hidden)
        }
      case "withIDs":
        view.toolbar(id: "loop") {
          ToolbarItem(id: "name", placement: .navigation) { topBar }
            .sharedBackgroundVisibility(.hidden)
          ToolbarItem(id: "buttons", placement: .primaryAction) {
            HStack(spacing: 0) { ForEach(barButtons) { barButton($0) } }
          }
        }
      default: view.toolbar { barToolbar }
      }
    } else {
      view.toolbar { barToolbar }
    }
  }

  private var needsYou: some View { NeedsYouChip(count: waitingLoops, action: onReview) }

  private var topBar: some View {
    let width = LoopTopBarRoom.width(
      pane: totalWidth, leading: leadingEdge, buttons: barButtons.count, waiting: waitingLoops)
    return LoopTopBar(
      content: LoopTopBarContent(
        node: store.node, projectName: store.projectName, projectPath: store.projectPath,
        now: now, chat: store.nodRefusal == nil ? store.nodChat : nil),
      width: width,
      inset: LoopTopBarRoom.inset(leading: leadingEdge, width: width),
      overhang: LoopTopBarRoom.overhang(leading: leadingEdge),
      isOpen: opensGoal ? store.nodChat?.isGoalExpanded == true : showsDetails
    ) {
      if opensGoal { store.send(.nodChat(.goalHeaderToggled)) } else { showsDetails.toggle() }
    }
    .popover(
      isPresented: $showsDetails, attachmentAnchor: .rect(.rect(detailsAnchor)),
      arrowEdge: .bottom
    ) { details }
  }

  /// Under the name, which comes after the folder's icon.
  private var detailsAnchor: CGRect { CGRect(x: 60, y: 0, width: 120, height: 28) }

  /// The main chat says it in its own pane, with each part of its goal.
  private var opensGoal: Bool {
    store.nodRefusal == nil && store.nodChat != nil && store.isChatTabSelected
  }

  private var details: some View {
    LoopTopBarDetails(
      facts: LoopTopBarContent(
        node: store.node, projectName: store.projectName, projectPath: store.projectPath,
        now: now, chat: store.nodRefusal == nil ? store.nodChat : nil
      ).facts,
      onRestart: store.node.isResolved
        ? nil
        : {
          showsDetails = false
          store.send(.restartLoopTapped)
        },
      onShowInGraph: {
        showsDetails = false
        store.send(.showInGraphTapped)
      },
      onClose: store.layout.tabs.count > 1
        ? nil
        : {
          showsDetails = false
          store.send(.tabClosed(store.layout.selectedTabID))
        })
  }

  private var barButtons: [LoopBarButton] {
    LoopBarButton.shown(
      in: .init(
        isResolved: store.node.isResolved, hasSidePanel: store.hasSidePanel,
        showsChat: store.isChatTabSelected || store.selectedChatTab != nil,
        hasLoopPanel: railHasContent),
      pane: totalWidth, leading: leadingEdge, waiting: waitingLoops)
  }

  @ViewBuilder
  private func barButton(_ button: LoopBarButton) -> some View {
    switch button {
    case .restart:
      barIcon("arrow.clockwise", help: "Restart session") { store.send(.restartLoopTapped) }
    case .graph:
      barIcon("point.3.connected.trianglepath.dotted", help: "Show in graph") {
        store.send(.showInGraphTapped)
      }
    case .sideChat:
      barIcon(
        "rectangle.split.2x1",
        help: store.splitChat == nil ? "Open a side chat (⌘D)" : "Close the side chat (⌘W)",
        isOn: store.splitChat != nil
      ) {
        if let chat = store.splitChat {
          store.send(.side(.tabClosed(chat.id)))
        } else {
          store.send(.side(.latestChatOpened))
        }
      }
    case .splitRight:
      barIcon("rectangle.split.2x1", help: "Split right") {
        store.send(.splitButtonTapped(direction: .horizontal))
      }
    case .splitDown:
      barIcon("rectangle.split.1x2", help: "Split down") {
        store.send(.splitButtonTapped(direction: .vertical))
      }
    case .newTab:
      if store.hasSidePanel {
        NodNewTabButton(
          opensChat: store.newTabIsChat,
          onChat: { store.send(.newChatTabTapped) },
          onTerminal: { store.send(.newTerminalTabTapped) })
      } else {
        barIcon("plus", help: "New tab (plain shell)") { store.send(.newTabButtonTapped) }
      }
    case .loopPanel:
      barIcon("sidebar.trailing", help: panelHelp, isOn: store.showsLoopPanel) {
        store.send(.railToggled)
      }
    case .sidePanel:
      barIcon(
        "sidebar.trailing", help: "Browser, terminal, diff and side chat (⌥⌘B)",
        isOn: store.layout.side.isVisible
      ) { store.send(.side(.toggled)) }
    }
  }

  private func barIcon(
    _ symbol: String, help: String, isOn: Bool = false, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    }
    .help(help)
    .accessibilityLabel(help)
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }

  private var panelHelp: String {
    let count = LoopWorkspaceRail.downstreamCount(node: store.node, graph: store.graph)
    return store.showsLoopPanel
      ? "Hide this loop's panel (⌥G)"
      : "Show what this loop feeds — \(count == 1 ? "1 hand-off" : "\(count) hand-offs") (⌥G)"
  }

  /// Only the tabs, and only when there are several: what acts on them is in the bar.
  private var tabStrip: some View {
    HStack(spacing: 4) {
      ForEach(Array(store.layout.tabs.enumerated()), id: \.element.id) { index, tab in
        TabPillView(
          title: tab.chat.map(store.state.chatTabTitle)
            ?? Self.agentTabTitle(
              loopType: store.node.loopType,
              backend: store.node.backend,
              launchesAgent: tab.primary.launchesClaudeCode),
          // Only a tab with an agent has a state to report — a plain shell is a shell.
          // This is the fix for "a background tab asked a question and nothing said so".
          state: tab.chat.map(store.state.chatTabState)
            ?? (tab.surfaces.contains(where: \.launchesClaudeCode) ? store.node.tabState : nil),
          isSelected: tab.id == store.layout.selectedTabID,
          shortcutHint: index < 9 ? "⌘\(index + 1)" : nil,
          onSelect: { store.send(.tabSelected(tab.id)) },
          onClose: { store.send(.tabClosed(tab.id)) }
        )
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(Theme.tabBarGloss)
    .overlay(alignment: .top) { Rectangle().fill(Theme.tabBarHighlight).frame(height: 1) }
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.tabBarShadowLine).frame(height: 1) }
  }

  /// ⌘1…⌘9, the one set of shortcuts a static menu can't express: which tab each number
  /// selects depends on the tabs this workspace happens to have. Everything else moved
  /// to the Loop and Terminal menus, where it is visible — see `GraphcodeCommands`.
  private var workspaceKeyboardShortcuts: some View {
    ForEach(Array(store.layout.tabs.prefix(9).enumerated()), id: \.element.id) { index, tab in
      hiddenShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command) {
        store.send(.tabSelected(tab.id))
      }
    }
  }

  /// An unattended loop's agent tab is labelled for what it's actually doing rather than
  /// for the CLI doing it — a time-based session is running its own `/loop`, a goal-based
  /// one is working toward a stop condition, and that distinction is the one thing a
  /// glance at the tab strip should tell you apart from an attended loop's session. Every
  /// other type names its backend, which is only Claude Code when the loop chose it (#255).
  static func agentTabTitle(loopType: LoopType, backend: CLISessionBackendKind, launchesAgent: Bool)
    -> String
  {
    guard launchesAgent else { return "Shell" }
    switch loopType {
    case .timeBased: return "Loop"
    case .goalBased: return "Goal"
    case .sketch, .turnBased, .composite: return backend.displayName
    }
  }

  private func hiddenShortcut(
    _ key: KeyEquivalent, modifiers: EventModifiers, action: @escaping () -> Void
  ) -> some View {
    Button("", action: action)
      .keyboardShortcut(key, modifiers: modifiers)
      .frame(width: 0, height: 0)
      .opacity(0)
  }

  /// An open terminal has a connection of its own, which often outlives the one between the
  /// daemons. Only a pane that would have to dial gives way.
  static func showsHostAwayPane(isHostAway: Bool, isRetained: Bool) -> Bool {
    isHostAway && !isRetained
  }

  private var isHostAway: Bool { host.map { !$0.isLive(store.projectPath) } ?? false }

  private var hasOpenTerminal: Bool {
    isHostAway
      && store.layout.tabs.flatMap(\.surfaces).contains {
        TerminalSurfaceStore.shared.isRetained($0.id)
      }
  }

  /// One tab's panes, however many splits deep they go.
  @ViewBuilder
  private func paneContent(for tab: TabLayout) -> some View {
    if let chat = tab.chat {
      chatTab(chat)
    } else if isChat, store.nodRefusal == nil, tab.surfaces.contains(where: \.launchesClaudeCode) {
      NodSplitView(store: store) {
        SplitTreeView(node: tab.root) { ref in surfaceView(tab: tab, ref: ref) }
      }
    } else {
      SplitTreeView(node: tab.root) { ref in surfaceView(tab: tab, ref: ref) }
    }
  }

  @ViewBuilder
  private func surfaceView(tab: TabLayout, ref: SurfaceRef) -> some View {
    let isFocused = ref.id == tab.focusedSurface.id
    VStack(spacing: 0) {
      // Which pane is this, and does it have the keyboard. A lone one is named in the bar.
      if tab.isSplit {
        PaneHeaderView(
          title: ref.launchesClaudeCode
            ? (isChat ? "Nod" : store.node.backend.displayName) : "Shell",
          isFocused: isFocused && tab.id == store.layout.selectedTabID && !store.isSideFocused,
          onClose: { store.send(.paneClosed(tabID: tab.id, surfaceID: ref.id)) })
      }
      if ref.launchesClaudeCode, let refusal = store.nodRefusal {
        NodUnavailablePane(refusal: refusal, projectPath: store.projectPath)
      } else if let host,
        Self.showsHostAwayPane(
          isHostAway: isHostAway, isRetained: TerminalSurfaceStore.shared.isRetained(ref.id))
      {
        HostAwayPane(status: host, path: store.projectPath)
      } else if ref.launchesClaudeCode && isChat {
        chat(tab: tab, ref: ref)
      } else if holdsTerminalForInitialTitle(ref) {
        initialTitleWaitPane
      } else {
        terminal(tab: tab, ref: ref)
      }
    }
    // `ref.id` (not just this slot's structural position) is a surface's real
    // identity — without this, collapsing a split (which reassigns `tab.primary` to
    // what used to be `tab.secondary`, see `.paneClosed`) would keep reusing the old
    // primary's `NSView`/session instead of picking up the surviving one.
    .id(PaneID(surface: ref.id, generation: store.terminalGeneration))
  }

  private struct PaneID: Hashable {
    let surface: UUID
    let generation: Int
  }

  /// Pure gate deciding whether a pane should wait for a blank-titled Claude loop's
  /// suggested title before spawning its terminal process.
  static func shouldHoldTerminalForInitialTitle(
    node: LoopNode, launchesClaudeCode: Bool, isRetained: Bool, hasBankedSessionID: Bool,
    now: Date = Date()
  ) -> Bool {
    launchesClaudeCode && SessionNaming.isRampedOn && node.isAwaitingInitialTitle(at: now)
      && !isRetained && !hasBankedSessionID
  }

  private func holdsTerminalForInitialTitle(_ ref: SurfaceRef) -> Bool {
    Self.shouldHoldTerminalForInitialTitle(
      node: store.node,
      launchesClaudeCode: ref.launchesClaudeCode,
      isRetained: TerminalSurfaceStore.shared.isRetained(ref.id),
      hasBankedSessionID: SessionIDStore.load(forNodeID: store.node.id) != nil,
      now: titleHoldNow)
  }

  private var initialTitleWaitPane: some View {
    Theme.canvasTone
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: store.node.awaitingTitleUntil) {
        guard let until = store.node.awaitingTitleUntil else { return }
        let remaining = until.timeIntervalSinceNow
        if remaining > 0 {
          try? await Task.sleep(for: .seconds(remaining))
        }
        titleHoldNow = Date()
      }
  }

  /// Nod's loops open in a chat where a CLI's terminal would be — the same tab strip and
  /// splits around it, so a zsh tab is still one ⌘-number away.
  private var isChat: Bool { store.node.backend.surface == .chat }

  private func isInFront(_ tab: TabLayout, _ ref: SurfaceRef) -> Bool {
    tab.id == store.layout.selectedTabID && ref.id == tab.focusedSurface.id && !store.isSideFocused
  }

  /// Its runtime starts with the pane, so one that nobody has looked at yet has none.
  @ViewBuilder
  private func chatTab(_ tab: SidePanelTab) -> some View {
    let isSelected = tab.id == store.layout.selectedTabID
    if !store.hasSidePanel {
      Text("This chat is kept. It goes on when the project runs on this Mac again.")
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NodStyle.paneBackground)
    } else if isSelected || store.sideChats[id: tab.id] != nil {
      NodSideChatPane(
        store: store, tab: tab,
        ownFocus: NodPaneFocus(
          isActive: isSelected && !store.isSideFocused, request: store.chatFocusRequests,
          onFocused: {
            if store.isSideFocused { store.send(.paneFocused(tabID: tab.id, surfaceID: tab.id)) }
          }))
    } else {
      NodStyle.paneBackground
    }
  }

  @ViewBuilder
  private func chat(tab: TabLayout, ref: SurfaceRef) -> some View {
    if let chatStore = store.scope(state: \.nodChat, action: \.nodChat) {
      NodChatPaneView(store: chatStore, projectName: store.projectName)
        .environment(\.nodGraphSlots, .workspace(store, chat: chatStore))
        .nodGoalEditSheet(store)
        .environment(
          \.nodPaneFocus,
          NodPaneFocus(
            isActive: isInFront(tab, ref), isSplit: store.splitChat != nil,
            request: store.chatFocusRequests,
            onFocused: {
              if !isInFront(tab, ref) {
                store.send(.paneFocused(tabID: tab.id, surfaceID: ref.id))
              }
            }))
    } else {
      NodStyle.paneBackground
        .onAppear { store.send(.chatSurfaceAppeared) }
    }
  }
}

extension LoopWorkspaceView {
  private func terminal(tab: TabLayout, ref: SurfaceRef) -> some View {
    terminal(
      ref: ref,
      // Only *one* surface in the whole workspace is the live one: the showing tab's
      // focused pane. Every other surface stays mounted and must not hold the keyboard —
      // including the other half of this tab's own split, which is what stops both panes
      // drawing a filled cursor as though each of them had it.
      isActive: tab.id == store.layout.selectedTabID && ref.id == tab.focusedSurface.id
        && !store.isSideFocused,
      // Visible is the weaker claim, and the one libghostty renders on: this tab is
      // showing, whether or not this pane of it has the keyboard. A hidden tab's surfaces
      // are told so and stop drawing entirely — without that they render frames nobody
      // can see, at the same thread priority as the pane you're actually looking at.
      isVisible: tab.id == store.layout.selectedTabID,
      isDimmable: tab.isSplit,
      isFocusedInSplit: ref.id == tab.focusedSurface.id,
      onFocus: { store.send(.paneFocused(tabID: tab.id, surfaceID: ref.id)) },
      // A plain shell has no success/failure of its own to report — whatever the
      // process did, the pane's job is done once it exits (including the "process
      // exited, press any key" screen: closing on ANY exit means that keypress
      // reaches here and actually dismisses it, instead of only firing when the
      // surface was force-closed mid-run).
      onExit: { store.send(.paneClosed(tabID: tab.id, surfaceID: ref.id)) })
  }

  private func terminal(
    ref: SurfaceRef, isActive: Bool, isVisible: Bool, isDimmable: Bool,
    isFocusedInSplit: Bool = false, onFocus: @escaping () -> Void,
    onExit: @escaping () -> Void
  ) -> some View {
    GhosttyTerminalView(
      // The pane's own id, which is also the key its live surface is held under while
      // some other loop is on screen — see `TerminalSurfaceStore`.
      surfaceID: ref.id,
      sessionName: ref.zmxSessionName,
      launchesClaudeCode: ref.launchesClaudeCode,
      // The loop's own backend and tier, so an attached session matches what
      // `graphcoded` would have launched detached. The tier is passed unresolved — see
      // `GhosttyTerminalView.pinnedModelTier`.
      backend: store.node.backend,
      pinnedModelTier: store.node.modelTier,
      loopType: store.node.loopType,
      lineage: store.node.lineage,
      waitsForDaemon: store.waitsForDaemon,
      nodLoop: store.node.backend == .nod ? store.node : nil,
      // Only the agent surface of an unattended node starts from a prompt (a time-based
      // loop's `/loop`, a goal-based loop's goal); a turn-based loop's session opens
      // bare, and extra tabs/splits are plain shells either way. A succeeded loop's goal is
      // met: opening it resumes the conversation, and never starts that goal again.
      initialPrompt: ref.launchesClaudeCode && store.node.state != .succeeded
        ? store.node.sessionPrompt(forProjectPath: store.projectPath) : nil,
      loopTitle: store.node.title,
      // A node without its own worktree yet still belongs to a project — its shells
      // should open there, not wherever the app process happened to launch from. A
      // global-graph loop belongs to no folder at all: home, the same answer the
      // daemon's `ZmxSessionLauncher.workingDirectory` gives its unattended launches.
      workingDirectory: store.state.workingDirectory,
      // The graph's own project, for the session briefing — deliberately not the
      // worktree, whose path names a graph that doesn't exist. Every surface gets it,
      // not just the agent's: a remote project's plain-shell tabs open on the remote
      // host, and which host that is lives in this path.
      projectPath: store.projectPath,
      isActive: isActive,
      isVisible: isVisible,
      onFocusRequested: onFocus,
      // Only the agent pane lingers after its process exits (it holds the loop's
      // resolution, so `.primarySurfaceExited` leaves it mounted) — which left the
      // "Press any key to close" screen with no key that did anything. The keypress is
      // the human agreeing the loop is over: the workspace closes and the node goes
      // with it. A plain shell's exit already closes its pane, so it has no screen to
      // acknowledge.
      onExitAcknowledged: ref.launchesClaudeCode
        ? { store.send(.primaryExitAcknowledged) } : nil
    ) { succeeded in
      if ref.launchesClaudeCode {
        store.send(.primarySurfaceExited(succeeded: succeeded))
      } else {
        onExit()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // The unfocused half of a split reads as the one you aren't in. Only in a split —
    // a lone pane has nothing to be dimmer *than*, and veiling it would just make every
    // terminal look faded. `allowsHitTesting(false)` so the veil never swallows the very
    // click that would focus the pane underneath it.
    .overlay {
      if isDimmable && !isFocusedInSplit {
        Theme.unfocusedPaneVeil.allowsHitTesting(false)
      }
    }
    // The focused pane of a split carries an inset ring as well as the header's tint —
    // at a glance across a four-way split the ring is what you actually see.
    .overlay {
      if isDimmable && isFocusedInSplit {
        Rectangle()
          .stroke(NodTokens.Palette.lineBoxTyping, lineWidth: 1)
          .allowsHitTesting(false)
      }
    }
  }

  private var showsSidePanel: Bool { store.hasSidePanel && store.layout.side.isVisible }

  /// Too narrow for both: the panel has the whole width, with a way back to the chat.
  private var sideCoversChat: Bool {
    let rail = showsRail ? railWidth : 0
    return showsSidePanel && Self.sideCoversChat(available: totalWidth - rail)
  }

  static func sideCoversChat(available: CGFloat) -> Bool {
    available > 0 && available < 2 * NodTokens.Width.minimumPane
  }

  /// The chat keeps enough room to read; the panel gets what is left of a narrow window.
  private var sideWidth: CGFloat {
    let rail = showsRail ? railWidth : 0
    return Self.sideWidth(
      wanted: sideDragWidth ?? store.layout.side.width.map { CGFloat($0) },
      available: totalWidth - rail)
  }

  static func sideWidth(wanted: CGFloat?, available: CGFloat) -> CGFloat {
    let least = NodTokens.Width.minimumPane
    let usual = min(NodTokens.Width.rightPanel, available / 2)
    return min(max(wanted ?? usual, least), max(available - least, 280))
  }

  private var sideDivider: some View {
    NodDivider(
      help: "Drag, or use ⌃⌘← and ⌃⌘→.\nDouble-click for the usual width.",
      onDrag: { translation, isDone in
        if sideDragWidth == nil { sideDragStart = sideWidth }
        sideDragWidth = (sideDragStart ?? sideWidth) - translation
        guard isDone else { return }
        store.send(.side(.widthChanged(Double(sideWidth))))
        sideDragWidth = nil
        sideDragStart = nil
      },
      onReset: { store.send(.side(.widthChanged(nil))) }
    )
    .background {
      Group {
        Button("") { moveSide(40) }.keyboardShortcut(.leftArrow, modifiers: [.command, .control])
        Button("") { moveSide(-40) }.keyboardShortcut(.rightArrow, modifiers: [.command, .control])
      }
      .frame(width: 0, height: 0)
      .opacity(0)
    }
  }

  private func moveSide(_ points: CGFloat) {
    let rail = showsRail ? railWidth : 0
    let width = Self.sideWidth(wanted: sideWidth + points, available: totalWidth - rail)
    store.send(.side(.widthChanged(Double(width))))
  }
}
