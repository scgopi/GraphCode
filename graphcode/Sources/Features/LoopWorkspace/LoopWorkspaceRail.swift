import GraphcodeKit
import SwiftUI

/// The sidebar on the right of a loop: what it does, the loops around it, and the project's mail.
/// ⌥G hides it. A part with nothing to show is not there.
///
/// Read-only for the graph on purpose: wires are changed on the canvas, where they can be seen.
struct LoopWorkspaceRail: View {
  let node: LoopNode
  let graph: LoopGraph
  let now: Date
  var width: CGFloat = LoopWorkspaceRail.defaultWidth
  let isSummaryFolded: Bool
  let isBoardFolded: Bool
  /// Passed in as a plain value: the settings model is `@Observable` and the render path should
  /// not be reading a file.
  let mailroomEnabled: Bool
  /// See `LoopWorkspaceFeature.seenMailroomPostID`.
  let seenMailroomPostID: Int?
  let sidebar: SidebarState
  /// See `LoopWorkspaceFeature.chatFocusRequests`.
  var keyboardRequest = 0
  var summarising = LoopSummaryPresentation.isProducing
  var drawing = SummaryBoardPresentation.isDrawing
  let onSummaryFoldToggled: () -> Void
  let onSummaryAnswerTapped: () -> Void
  let onBoardFoldToggled: () -> Void
  let onBoardExpanded: () -> Void
  let onTargetTapped: (UUID) -> Void
  let onSidebar: (SidebarAction) -> Void

  @State private var showsAllLoops = false
  @State private var showsEarlier = false

  /// The handoff's number, and now the floor rather than the fixed size. Below this the
  /// receding rows stop being one line each.
  static let minimumWidth: CGFloat = 212
  /// Half a 1280pt window is already more than a summary needs; past this the terminal —
  /// the pane someone is actually working in — is the thing being taken from.
  ///
  /// Raised from 520 when boards arrived. A sentence stops needing width at 520; a diagram
  /// does not, and a person who drags the rail out to read one has said plainly which of
  /// the two panes they want.
  static let maximumWidth: CGFloat = 760
  /// Wider than the 212 the design specified, because the section that arrived after it
  /// carries prose rather than chips and rows of three.
  static let defaultWidth: CGFloat = 280

  /// What the rail opens at when the loop carries a board — and *only* when nobody has ever
  /// dragged the rail themselves (`hasStoredWidth`).
  ///
  /// A diagram is not prose: 280 points is four boxes across before it starts scrolling
  /// sideways, which is the width at which a flowchart stops being worth drawing. 460 fits
  /// a five-box layer at full size and still leaves two thirds of a 1280pt window to the
  /// terminal. It is a default and nothing more — the drag handle is unchanged, and the
  /// moment a width is chosen it wins over this for ever.
  static let boardWidth: CGFloat = 460

  /// Whether a width has ever been committed by a drag. What keeps `boardWidth` from
  /// overruling a choice somebody actually made.
  static func hasStoredWidth() -> Bool {
    UserDefaults.standard.double(forKey: widthDefaultsKey) > 0
  }

  /// The newest board post that was on screen when a human last left a workspace in
  /// this project — what the MAILROOM section's `SINCE YOU LOOKED` rule and its
  /// `N NEW` badge are drawn against. Keyed by project because the board is the
  /// project's: opening a different loop in the same project is not "not having
  /// looked". Persisted, unlike the summary's `seenBeatID`, because a board pointer
  /// that reset on relaunch would mark every post new again each morning.
  static func seenMailroomPostDefaultsKey(forProjectPath path: String) -> String {
    "mailroomSeenPostID." + path
  }

  static func loadSeenMailroomPost(forProjectPath path: String) -> Int? {
    let stored = UserDefaults.standard.integer(
      forKey: seenMailroomPostDefaultsKey(forProjectPath: path))
    return stored > 0 ? stored : nil
  }

  static func saveSeenMailroomPost(_ id: Int, forProjectPath path: String) {
    UserDefaults.standard.set(id, forKey: seenMailroomPostDefaultsKey(forProjectPath: path))
  }

  /// Whether the board's delivery-receipt rollup is open. Read through `@AppStorage`
  /// rather than the reducer, because unlike the section's fold nothing outside the
  /// section ever needs to know.
  static let mailroomReceiptsShownDefaultsKey = "loopMailroomReceiptsShown"

  static let boardFoldedDefaultsKey = "loopBoardSectionFolded"

  static func loadBoardFolded() -> Bool {
    UserDefaults.standard.bool(forKey: boardFoldedDefaultsKey)
  }

  static func saveBoardFolded(_ folded: Bool) {
    UserDefaults.standard.set(folded, forKey: boardFoldedDefaultsKey)
  }

  static let visibleDefaultsKey = "loopWorkspaceRailVisible"

  static let widthDefaultsKey = "loopWorkspaceRailWidth"

  static func loadWidth() -> CGFloat {
    let stored = UserDefaults.standard.double(forKey: widthDefaultsKey)
    guard stored > 0 else { return defaultWidth }
    return clamped(stored)
  }

  static func saveWidth(_ width: CGFloat) {
    UserDefaults.standard.set(Double(clamped(width)), forKey: widthDefaultsKey)
  }

  static func clamped(_ width: CGFloat) -> CGFloat {
    min(max(width, minimumWidth), maximumWidth)
  }

  static let summaryFoldedDefaultsKey = "loopSummarySectionFolded"

  static func loadSummaryFolded() -> Bool {
    UserDefaults.standard.bool(forKey: summaryFoldedDefaultsKey)
  }

  static func saveSummaryFolded(_ folded: Bool) {
    UserDefaults.standard.set(folded, forKey: summaryFoldedDefaultsKey)
  }

  static func hasStoredVisibility() -> Bool {
    UserDefaults.standard.object(forKey: visibleDefaultsKey) as? Bool != nil
  }

  /// Starts hidden; Mailroom content may reveal it until a person chooses otherwise.
  static func loadVisible() -> Bool {
    UserDefaults.standard.object(forKey: visibleDefaultsKey) as? Bool ?? false
  }

  static func saveVisible(_ visible: Bool) {
    UserDefaults.standard.set(visible, forKey: visibleDefaultsKey)
  }

  /// Whether this loop gives the rail anything to say.
  ///
  /// 212 points is 15% of the window, taken from the terminal — the pane someone is
  /// actually working in. A loop wired to nothing with no metric renders as a caption, a
  /// rect between two dashes, and a date; blank chrome is worse than absent chrome, and
  /// a panel that is permanently empty teaches people to stop looking at the panel next
  /// to it (the argument that already keeps the cost rollup out of the sidebar).
  static func hasContent(
    node: LoopNode, graph: LoopGraph,
    summarising: Bool = LoopSummaryPresentation.isProducing,
    drawing: Bool = SummaryBoardPresentation.isDrawing,
    mailroomEnabled: Bool = SettingsModel.shared.settings.mailroomEnabled
  ) -> Bool {
    // A board with anything on it is reason enough to open the rail: it is the one
    // section whose content came from *other* loops, so the loop you are looking at
    // being wired to nothing says nothing about whether there is mail.
    MailroomPresentation.hasContent(graph: graph, enabled: mailroomEnabled)
      || graph.edges.contains { $0.from == node.id || $0.to == node.id }
      || node.metricHistory.count >= 2
      // A loop that is narrating has something to say whether or not it is wired to
      // anything — and that narration is the reason to open the rail at all. With the
      // producer off it is not narrating, whatever a previous switch-on left on the node.
      || LoopSummaryPresentation.hasContent(node: node, producing: summarising)
      // A loop wired to nothing whose run has been drawn has the one thing the rail is
      // widest for. Its own switch, so the board's absence is never inferred from the
      // beats' — see `SummaryBoardPresentation.hasContent`.
      || SummaryBoardPresentation.hasContent(node: node, drawing: drawing)
  }

  /// How many loops this one hands off to — what the loop bar's control counts.
  static func downstreamCount(node: LoopNode, graph: LoopGraph) -> Int {
    graph.edges.count { $0.from == node.id }
  }

  /// Room that the mail keeps before the parts over it begin to scroll.
  private static let leastMail: CGFloat = 130

  var body: some View {
    GeometryReader { proxy in
      VStack(alignment: .leading, spacing: 0) {
        SidebarSearchField(search: sidebar.search, isNarrow: isNarrow) {
          onSidebar(.search($0))
        }
        if sidebar.search.query.isEmpty { lists(most: proxy.size.height / 2) } else { found }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
    }
    .frame(width: width)
    .frame(maxHeight: .infinity)
    .background(NodTokens.Sidebar.ground)
    .background(SidebarKeyboardReturn(request: keyboardRequest))
    .overlay(alignment: .leading) {
      Rectangle().fill(NodTokens.Sidebar.divider).frame(width: 1)
    }
    .onChange(of: node.id) { _, _ in
      showsAllLoops = false
      showsEarlier = false
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Sidebar")
  }

  @ViewBuilder
  private func lists(most: CGFloat) -> some View {
    // In full while it fits, and a scrolling box of its own when it does not.
    ViewThatFits(in: .vertical) {
      parts
      ScrollView { parts }.scrollBounceBehavior(.basedOnSize)
    }
    .layoutPriority(1)
    if hasMail {
      mail
      SidebarNoteBox(
        note: sidebar.note, projectName: graph.project.shownName, most: most, send: onSidebar
      )
      .layoutPriority(2)
    } else {
      Spacer(minLength: 0)
    }
  }

  private var found: some View {
    SidebarFoundView(
      found: SidebarFound(
        sidebar.search.query, graph: graph, loop: node.id, filter: sidebar.filter,
        hasMail: mailroomEnabled),
      query: sidebar.search.query, context: context, state: sidebar,
      projectName: graph.project.shownName, hasMail: hasMail, send: onSidebar)
  }

  private var isNarrow: Bool { width < SidebarStyle.narrowBelow }

  private var context: SidebarMailContext {
    SidebarMailContext(
      loop: node.id, graph: graph, now: now,
      isNew: { sidebar.isNew($0, seen: seenMailroomPostID) },
      onTap: { onSidebar(.messageTapped($0)) }, onOpenLoop: onTargetTapped)
  }

  private var hasMail: Bool {
    MailroomPresentation.hasContent(graph: graph, enabled: mailroomEnabled)
  }

  private var mail: some View {
    SidebarMailView(
      messages: SidebarMessage.all(in: graph),
      context: context, state: sidebar, now: now, isNarrow: isNarrow, send: onSidebar
    )
    .frame(minHeight: Self.leastMail, maxHeight: .infinity)
  }

  /// Everything over the mail, each with the line under it that parts it from the next.
  @ViewBuilder
  private var parts: some View {
    let loops = SidebarLoops(node: node, graph: graph)
    let passes = SidebarPasses(node: node)
    let hasSummary = LoopSummaryPresentation.hasContent(node: node, producing: summarising)
    let hasBoard = SummaryBoardPresentation.hasContent(node: node, drawing: drawing)
    VStack(alignment: .leading, spacing: 0) {
      if hasSummary {
        SidebarDoingNow(
          summary: LoopSummaryPresentation(node: node, now: now), now: now,
          isFolded: isSummaryFolded, showsEarlier: $showsEarlier, onFold: onSummaryFoldToggled,
          onAnswer: onSummaryAnswerTapped)
        if hasBoard || passes != nil || !loops.rows.isEmpty || hasMail { SidebarDivider() }
      }
      if hasBoard {
        SummaryBoardSection(
          node: node, isFolded: isBoardFolded, onToggleFold: onBoardFoldToggled,
          onExpand: onBoardExpanded)
        if passes != nil || !loops.rows.isEmpty || hasMail { SidebarDivider() }
      }
      if let passes {
        SidebarPassesView(passes: passes)
        if !loops.rows.isEmpty || hasMail { SidebarDivider() }
      }
      if !loops.rows.isEmpty {
        SidebarLoopsView(
          loops: loops, isFolded: sidebar.areLoopsFolded,
          onFold: { onSidebar(.loopsFoldToggled) }, onOpen: onTargetTapped,
          onShowInGraph: { onSidebar(.loopShownInGraph($0)) }, showsAll: $showsAllLoops)
        if hasMail { SidebarDivider() }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
