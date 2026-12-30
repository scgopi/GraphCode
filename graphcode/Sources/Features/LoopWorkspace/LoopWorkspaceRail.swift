import GraphcodeKit
import SwiftUI

/// The workspace's 212pt right rail — where this loop sits in the graph, what it hands
/// off to, and how its metric has moved. ⌥G hides it.
///
/// Inside a terminal the graph disappears: the one surface that says a loop has a
/// downstream at all is the canvas, and getting back to it means leaving the work.
/// This is the graph made reachable without going anywhere — deliberately read-only,
/// because rewiring belongs on the canvas where you can see what you're rewiring.
struct LoopWorkspaceRail: View {
  let node: LoopNode
  let graph: LoopGraph
  let now: Date
  /// What the rail is this window, after any drag. The section inside it is the reason
  /// this is a variable at all — a beat is a sentence, and 188 points of content is where
  /// a sentence starts wrapping to four lines.
  var width: CGFloat = LoopWorkspaceRail.defaultWidth
  /// Whether the summary section is collapsed to its one truncated line. Per window and
  /// persisted, beside the rail's own visibility.
  let isSummaryFolded: Bool
  /// The newest beat this window had on screen when it was last left — see
  /// `LoopWorkspaceFeature.seenBeatID`.
  let seenBeatID: String?
  /// Whether the board section is collapsed to its header. Per window and persisted,
  /// beside the summary's own fold.
  let isBoardFolded: Bool
  /// Whether this project's Mailroom is switched on, passed in as a plain value the
  /// way `AppSidebarView` takes `offersCodespaces`: the settings model is `@Observable`
  /// and the render path should not be reading a file.
  let mailroomEnabled: Bool
  /// Whether the board section is collapsed to its one line, beside the summary's and
  /// the diagram's own folds.
  let isMailroomFolded: Bool
  /// See `LoopWorkspaceFeature.seenMailroomPostID`.
  let seenMailroomPostID: Int?
  let onSummaryFoldToggled: () -> Void
  let onSummaryAnswerTapped: () -> Void
  let onBoardFoldToggled: () -> Void
  let onBoardExpanded: () -> Void
  let onMailroomFoldToggled: () -> Void
  /// Body and optional topic. Posts as "a human": a click in the app carries no loop
  /// identity, which is exactly what a person addressing the whole graph is.
  let onMailroomPost: (String, String?) -> Void
  let onTargetTapped: (UUID) -> Void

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

  static let mailroomFoldedDefaultsKey = "loopMailroomSectionFolded"

  static func loadMailroomFolded() -> Bool {
    UserDefaults.standard.bool(forKey: mailroomFoldedDefaultsKey)
  }

  static func saveMailroomFolded(_ folded: Bool) {
    UserDefaults.standard.set(folded, forKey: mailroomFoldedDefaultsKey)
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

  private var outbound: [(edge: LoopEdge, target: LoopNode)] {
    graph.edges
      .filter { $0.from == node.id }
      .compactMap { edge in
        guard let target = graph.nodes[id: edge.to] else { return nil }
        return (edge, target)
      }
  }

  private var inbound: [LoopNode] {
    graph.edges.filter { $0.to == node.id }.compactMap { graph.nodes[id: $0.from] }
  }

  /// The most of the rail the board may take before it scrolls, as a share of the
  /// rail's own height. The other flexible sections — the summary, the diagram — are
  /// greedy and yield; the board hugs its posts with `fixedSize` and does not. On a
  /// short window a fixed 600pt cap was enough, with THIS LOOP's 118 and the summary's
  /// 120 floor, to overflow the stack and push the foot of the rail off the bottom.
  /// A share cannot overflow on its own.
  ///
  /// Half, not the original 40%: the room now carries a graph's correspondence as well
  /// as its notices, and four visible posts on a laptop rail made a section you had to
  /// scroll to learn anything from. The invariant is unchanged and still pinned by
  /// `MailroomRailShareTests` — the share plus everything rigid above it fits the
  /// shortest rail a 1280×800 window produces.
  static let railShare: CGFloat = 0.5
  /// Two posts, so a very short rail shows a conversation and not a sliver.
  static let minMailroomHeight: CGFloat = 200

  static func mailroomHeightCap(railHeight: CGFloat) -> CGFloat {
    min(MailroomSection.maxScrollHeight, max(minMailroomHeight, railHeight * railShare))
  }

  var body: some View {
    // Measured at the outside, where a `GeometryReader` is the container and not a
    // guess from within a scroll view — the rail's height is what the board's share
    // is a share *of*.
    GeometryReader { proxy in
      stack(mailroomCap: Self.mailroomHeightCap(railHeight: proxy.size.height))
    }
    .frame(width: width)
    .frame(maxHeight: .infinity)
    .background(Theme.workspaceRail)
    .overlay(alignment: .leading) {
      Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
    }
  }

  private func stack(mailroomCap: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      // Above `THIS LOOP` rather than below it: what the loop is doing this second
      // outranks where it sits in the graph, and a section you have to scroll to is a
      // section that answers nothing at a glance.
      if LoopSummaryPresentation.hasContent(node: node) {
        LoopSummarySection(
          node: node, now: now, isFolded: isSummaryFolded, seenBeatID: seenBeatID,
          onToggleFold: onSummaryFoldToggled, onAnswer: onSummaryAnswerTapped)
      }
      // Under the sentence and above the graph. The order is the order of the questions:
      // what is it doing, what shape did that have, where does it sit. A diagram above the
      // beat would put the account of a finished pass over the thing happening now.
      if SummaryBoardPresentation.hasContent(node: node) {
        SummaryBoardSection(
          node: node, isFolded: isBoardFolded, onToggleFold: onBoardFoldToggled,
          onExpand: onBoardExpanded)
      }
      section("THIS LOOP") {
        RailMinimap(node: node, upstream: inbound, downstream: outbound.map(\.target))
      }
      if !outbound.isEmpty {
        section("HANDS OFF TO") {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(outbound, id: \.edge.id) { handoff in
              handoffRow(handoff.edge, handoff.target)
            }
          }
        }
      }
      if node.metricHistory.count >= 2 {
        section("RECENT PASSES") { RailSparkline(node: node) }
      }
      Spacer(minLength: 0)
      // The board sits at the foot, under the spacer, so the rail's slack collects
      // *above* it rather than inside it. It went in above `THIS LOOP` first, on the
      // reasoning that what other loops said to you outranks where you sit in the
      // graph — but the sections above it are fixed-height and the board is not, so a
      // quiet rail left it stranded at the top with everything it says a long way from
      // the button that answers it. Low and against the footer is also where a message
      // board belongs: newest at the bottom, composer under it, the way every other
      // thing you read messages in is arranged.
      if MailroomPresentation.hasContent(graph: graph, enabled: mailroomEnabled) {
        MailroomSection(
          graph: graph, seenPostID: seenMailroomPostID, isFolded: isMailroomFolded,
          maxHeight: mailroomCap,
          onToggleFold: onMailroomFoldToggled, onPost: onMailroomPost)
      }
      footer
    }
    .padding(12)
    .frame(width: width, alignment: .leading)
    .frame(maxHeight: .infinity)
  }

  private func section<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.system(size: 10.5, weight: .bold))
        .tracking(0.6)
        .foregroundStyle(.white.opacity(0.4))
      content()
    }
  }

  private func handoffRow(_ edge: LoopEdge, _ target: LoopNode) -> some View {
    HStack(spacing: 7) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(target.loopType.accent)
        .frame(width: 3, height: 20)
      VStack(alignment: .leading, spacing: 1) {
        Text(target.title).font(.system(size: 12)).lineLimit(1)
        Text(condition(edge))
          .font(.system(size: 10))
          .foregroundStyle(.white.opacity(0.45))
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      StateIndicator(state: target.state, diameter: 5)
    }
    .padding(.vertical, 3)
    .padding(.horizontal, 5)
    .background(
      target.state.wantsHuman ? Color.orange.opacity(0.1) : .clear,
      in: RoundedRectangle(cornerRadius: 5)
    )
    .contentShape(Rectangle())
    .onTapGesture { onTargetTapped(target.id) }
  }

  /// What has to be true for the handoff to happen, plus whether it already has — a row
  /// that only said "On success" would leave you wondering every time whether it went.
  private func condition(_ edge: LoopEdge) -> String {
    if edge.spawnRefusal != nil {
      return "\(edge.condition.displayName.lowercased()) · not started"
    }
    return edge.fired
      ? "\(edge.condition.displayName.lowercased()) · fired" : edge.condition.displayName
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 2) {
      if let branch = node.worktreeBinding?.branch {
        Text(branch).lineLimit(1).truncationMode(.middle)
      }
      Text(started)
    }
    .font(.system(size: 9.5, design: .monospaced))
    .foregroundStyle(.white.opacity(0.4))
  }

  private var started: String {
    var parts = ["started \(node.createdAt.formatted(date: .omitted, time: .shortened))"]
    if let tokens = node.usage?.totalTokens { parts.append(LoopCardPresentation.tokens(tokens)) }
    return parts.joined(separator: " · ")
  }
}

/// The loop's own one-hop neighbourhood — what feeds it, itself, what it feeds. One hop
/// and no further: a rail that drew the whole graph would be a second canvas, badly, in
/// 212 points.
private struct RailMinimap: View {
  let node: LoopNode
  let upstream: [LoopNode]
  let downstream: [LoopNode]

  var body: some View {
    VStack(spacing: 10) {
      row(upstream)
      chip(node, width: 36, height: 16, isSelf: true)
      row(downstream)
    }
    .frame(maxWidth: .infinity)
    .frame(height: 118)
    .background(Self.surface, in: RoundedRectangle(cornerRadius: 8))
    .overlay {
      RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.06), lineWidth: 1)
    }
  }

  @ViewBuilder
  private func row(_ nodes: [LoopNode]) -> some View {
    if nodes.isEmpty {
      Text("—").font(.system(size: 10)).foregroundStyle(.white.opacity(0.25))
    } else {
      HStack(spacing: 5) {
        ForEach(nodes.prefix(4)) { chip($0, width: 26, height: 12, isSelf: false) }
      }
    }
  }

  private func chip(
    _ node: LoopNode, width: CGFloat, height: CGFloat, isSelf: Bool
  ) -> some View {
    RoundedRectangle(cornerRadius: 3)
      .fill(node.loopType.accent.opacity(isSelf ? 0.9 : 0.5))
      .frame(width: width, height: height)
      .overlay {
        if isSelf {
          RoundedRectangle(cornerRadius: 3)
            .stroke(Theme.paneFocusTint.opacity(0.7), lineWidth: 1.5)
        }
      }
      .overlay(alignment: .topTrailing) {
        if node.state.wantsHuman {
          Circle().fill(.orange).frame(width: 3, height: 3).offset(x: 1, y: -1)
        }
      }
      .help(node.title)
  }

  private static let surface = Color(red: 0.086, green: 0.086, blue: 0.102)  // #16161a
}

/// The metric's last few passes as bars, newest at full strength.
private struct RailSparkline: View {
  let node: LoopNode

  private var samples: [MetricSample] { Array(node.metricHistory.suffix(7)) }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .bottom, spacing: 3) {
        ForEach(Array(samples.enumerated()), id: \.offset) { index, sample in
          RoundedRectangle(cornerRadius: 1)
            .fill(node.loopType.accent.opacity(index == samples.count - 1 ? 1 : 0.45))
            .frame(height: max(3, 34 * height(of: sample.value)))
        }
      }
      .frame(height: 34)
      Text(caption)
        .font(.system(size: 9.5, design: .monospaced))
        .foregroundStyle(.white.opacity(0.45))
        .lineLimit(1)
    }
  }

  /// Scaled across the window shown, not from zero: seven readings of 0.71, 0.72, 0.70
  /// drawn from a zero baseline are seven identical bars, which is the one thing this is
  /// meant to tell apart.
  private func height(of value: Double) -> Double {
    let values = samples.map(\.value)
    guard let low = values.min(), let high = values.max(), high > low else { return 0.5 }
    let fraction = (value - low) / (high - low)
    // Direction-aware: with a metric being minimised, lower is a taller bar, so "the bars
    // are growing" means the same thing either way.
    return node.goal?.metricDirection == .minimize ? 1 - fraction : fraction
  }

  private var caption: String {
    guard let last = samples.last?.value else { return "" }
    guard samples.count >= 2 else { return LoopCardPresentation.number(last) }
    let previous = samples[samples.count - 2].value
    let delta = last - previous
    let sign = delta > 0 ? "+" : (delta < 0 ? "−" : "±")
    return
      "\(LoopCardPresentation.number(last)) · \(sign)\(LoopCardPresentation.number(abs(delta))) this pass"
  }
}
