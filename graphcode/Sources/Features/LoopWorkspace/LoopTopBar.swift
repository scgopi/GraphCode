import GraphcodeKit
import SwiftUI

/// What the bar over a loop says, apart from the view so that it can be tested as values.
struct LoopTopBarContent: Equatable {
  enum Tone: Equatable { case working, good, attention, bad, quiet }

  struct Progress: Equatable {
    var pass: String
    var fraction: Double
    var change: String
  }

  struct Fact: Equatable, Identifiable {
    var name: String
    var value: String
    var id: String { name }
  }

  var folder: String
  var isRemote: Bool
  var title: String
  var state: String
  var tone: Tone
  /// The loop's own line about what it does. Nothing once it is over.
  var doing: String?
  /// Where a Nod chat stands with its goal.
  var goal: String?
  var progress: Progress?
  /// How long and how much. A Nod chat says it with its state.
  var spend: String?
  /// All of it, for the details under the name.
  var facts: [Fact]

  init(
    node: LoopNode, projectName: String, projectPath: String, now: Date,
    chat: NodChatFeature.State? = nil
  ) {
    let card = LoopCardPresentation(node: node, now: now)
    let age = LoopCardPresentation.duration(now.timeIntervalSince(node.createdAt))
    // Only what the provider reported: see `UsageSample`, which does not estimate.
    let used = node.usage?.totalTokens.map {
      LoopCardPresentation.tokens($0).replacingOccurrences(of: " tok", with: " tokens")
    }

    folder = projectName
    isRemote = RemoteProjectLocation.parse(projectPath: projectPath) != nil
    title = node.title
    if let chat {
      let phase = NodChatPhase(chat)
      let asks = phase.needsPerson || chat.transcript.openCard != nil
      state = asks && !phase.needsPerson ? "Needs you" : phase.words(now: now)
      tone = asks ? .attention : Self.tone(of: phase)
      goal = Self.goalWords(chat)
    } else {
      state = Self.word(for: node)
      tone = Self.tone(of: node.displayState)
      doing = node.isResolved ? nil : card.liveLine
      spend = [age, used].compactMap { $0 }.joined(separator: ", ")
      if case .progress(let bar) = card.detail {
        let passes = node.metricHistory.count
        progress = Progress(
          pass: passes == 0 ? "No passes yet" : "Pass \(passes)", fraction: bar.fraction,
          change: bar.change)
      }
    }

    var facts = [Fact(name: "State", value: state)]
    if let line = card.liveLine { facts.append(Fact(name: "Last words", value: line)) }
    if let summary = node.goal?.summary, !summary.isEmpty, summary != card.liveLine {
      facts.append(Fact(name: "Goal", value: summary))
    }
    let began = node.createdAt.formatted(date: .abbreviated, time: .shortened)
    facts.append(Fact(name: "Started", value: "\(age) ago, \(began)"))
    if let used { facts.append(Fact(name: "Used", value: used)) }
    facts.append(Fact(name: "Runs with", value: node.backend.displayName))
    facts.append(
      Fact(
        name: "Folder",
        value: isRemote ? projectName : (projectPath as NSString).abbreviatingWithTildeInPath))
    if let branch = node.worktreeBinding?.branch {
      facts.append(Fact(name: "Branch", value: branch))
    }
    self.facts = facts
  }

  /// The pill's word, as a word of a sentence: "NEEDS YOU" is "Needs you" here.
  static func word(for node: LoopNode) -> String {
    let word = node.displayState.displayWord(for: node.loopType)
    return String(word.prefix(1)) + word.dropFirst().lowercased()
  }

  static func tone(of state: LoopState) -> Tone {
    switch state {
    case .running, .waiting: .working
    case .awaitingInput, .blocked: .attention
    case .succeeded: .good
    case .failed, .stalled: .bad
    case .idle, .stopped: .quiet
    }
  }

  private static func tone(of phase: NodChatPhase) -> Tone {
    switch phase {
    case .running, .starting: .working
    case .goalMet: .good
    case .waiting: .attention
    case .notSignedIn, .new, .stopped, .ready: .quiet
    }
  }

  private static func goalWords(_ chat: NodChatFeature.State) -> String? {
    guard chat.goal != nil else { return nil }
    guard let check = chat.transcript.lastGoalCheck, !check.clauses.isEmpty else {
      return "Goal set"
    }
    if check.met { return "Goal met" }
    return "Goal \(check.clauses.count(where: \.met)) of \(check.clauses.count)"
  }
}

/// The controls at the end of the bar. What a narrow pane leaves out is in the details or in
/// the menus.
enum LoopBarButton: String, CaseIterable, Identifiable {
  case restart, graph, sideChat, splitRight, splitDown, newTab, loopPanel, sidePanel

  var id: String { rawValue }

  struct Situation: Equatable {
    var isResolved = false
    /// A Nod loop on this Mac, which has the panel of `SidePanelView`.
    var hasSidePanel = false
    /// A chat is in front, and not a shell.
    var showsChat = false
    var hasLoopPanel = false
  }

  static func shown(in situation: Situation, pane: CGFloat) -> [LoopBarButton] {
    allCases.filter { button in
      switch button {
      case .restart: !situation.isResolved && !situation.hasSidePanel && pane >= 900
      case .graph: !situation.hasSidePanel && pane >= 760
      case .sideChat: situation.hasSidePanel && situation.showsChat && pane >= 520
      case .splitRight: !(situation.hasSidePanel && situation.showsChat) && pane >= 520
      case .splitDown: !(situation.hasSidePanel && situation.showsChat) && pane >= 620
      case .newTab: true
      case .loopPanel: situation.hasLoopPanel && !situation.hasSidePanel
      case .sidePanel: situation.hasSidePanel
      }
    }
  }

  /// With the sidebar hidden its tabs are in this row too. Where the name would get too short for
  /// them, up to two buttons go, about as wide as the tabs. They are in the menus.
  static func shown(
    in situation: Situation, pane: CGFloat, leading: CGFloat, waiting: Int
  ) -> [LoopBarButton] {
    var buttons = shown(in: situation, pane: pane)
    guard LoopTopBarRoom.sharesRow(leading: leading) else { return buttons }
    var spare = 2
    for button in [restart, graph, splitDown, splitRight, sideChat] where spare > 0 {
      guard
        LoopTopBarRoom.left(
          pane: pane, leading: leading, buttons: buttons.count, waiting: waiting)
          < LoopTopBarRoom.least
      else { break }
      guard let place = buttons.firstIndex(of: button) else { continue }
      buttons.remove(at: place)
      spare -= 1
    }
    return buttons
  }
}

/// How wide the bar's words may be. A title-row item that does not fit is not made smaller:
/// macOS moves it into the » menu, so this leaves room for everything beside it.
enum LoopTopBarRoom {
  /// At 640 points macOS 26 has 103 left beside a chip of two digits and two buttons.
  static let least: CGFloat = if #available(macOS 27.0, *) { 110 } else { 96 }
  /// The window's three buttons, the sidebar's tabs and its button, when no sidebar is under them.
  /// Measured on macOS 27 only, with 10 to spare. Before it this is a careful guess.
  private static let windowButtons: CGFloat = if #available(macOS 27.0, *) { 216 } else { 306 }
  /// Before the bar's first word. macOS puts the bar right beside the sidebar or its button.
  static func inset(leading: CGFloat, width: CGFloat) -> CGFloat {
    sharesRow(leading: leading) ? (width >= 300 ? 25 : 8) : (width >= 200 ? 13 : 0)
  }
  /// Beside the hidden sidebar's tabs macOS 27 wants more free room than it uses, about 50. A
  /// state may reach into it: only a wider item would put a button into the » menu.
  static func overhang(leading: CGFloat) -> CGFloat {
    if #available(macOS 27.0, *) { sharesRow(leading: leading) ? 36 : 0 } else { 0 }
  }
  /// The ends of the row with the gaps between its parts, one button, and the chip without its
  /// digits. macOS 27 sets all of them closer together than macOS 26.
  private static let (edges, button, chip): (CGFloat, CGFloat, CGFloat) = {
    if #available(macOS 27.0, *) { (76, 40, 90) } else { (128, 46, 112) }
  }()

  /// The sidebar is hidden, or on its way.
  static func sharesRow(leading: CGFloat) -> Bool { leading < LeftSidebarStyle.least }

  static func width(pane: CGFloat, leading: CGFloat, buttons: Int, waiting: Int) -> CGFloat {
    max(left(pane: pane, leading: leading, buttons: buttons, waiting: waiting), least)
  }

  static func left(pane: CGFloat, leading: CGFloat, buttons: Int, waiting: Int) -> CGFloat {
    var taken = edges + CGFloat(buttons) * button
    if sharesRow(leading: leading) { taken += max(windowButtons - leading, 0) }
    if waiting > 0 { taken += chip + CGFloat(String(waiting).count) * 8 }
    return pane - taken
  }
}

/// The one bar over a loop, in the window's title row: its folder, its name, where it stands
/// and what it does. It took the place of the folder's own row, the loop bar and the line that
/// named a lone terminal.
///
/// The name opens the rest, so that nothing a narrow window leaves out is lost.
struct LoopTopBar: View {
  let content: LoopTopBarContent
  let width: CGFloat
  /// Of `width`, what stays free before the first word.
  var inset: CGFloat = 0
  /// How far the last words may reach past `width`.
  var overhang: CGFloat = 0
  /// Whether what the name opens is on screen.
  let isOpen: Bool
  let onName: () -> Void

  private enum Part { case folderName, stateWord, doing, progress, spend }

  var body: some View {
    // What goes first, in this order.
    ViewThatFits(in: .horizontal) {
      row([.folderName, .stateWord, .doing, .progress, .spend])
      row([.folderName, .stateWord, .progress, .spend])
      row([.folderName, .stateWord, .progress])
      row([.folderName, .stateWord])
      row([.stateWord])
      row([.stateWord], shortensName: true)
      row([])
    }
    .padding(.leading, inset)
    .frame(width: width + overhang, alignment: .leading)
    .frame(width: width, alignment: .leading)
  }

  private func row(_ parts: Set<Part>, shortensName: Bool = false) -> some View {
    HStack(spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: content.isRemote ? "network" : "folder")
          .font(.system(size: 12))
        if parts.contains(.folderName) { Text(content.folder).font(.system(size: 13)) }
      }
      .foregroundStyle(NodStyle.secondary)
      .fixedSize()
      .accessibilityElement()
      .accessibilityLabel("Project \(content.folder)")
      Image(systemName: "chevron.right")
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(NodStyle.muted)
        .accessibilityHidden(true)
      // Its ground, seen while it is open, reaches into the gaps.
      name(isShort: shortensName).padding(.horizontal, -4)
      state(showsWord: parts.contains(.stateWord)).fixedSize()
      if let goal = content.goal, parts.contains(.stateWord) { Text(goal).fixedSize() }
      if parts.contains(.doing), let doing = content.doing {
        Text(doing)
          .truncationMode(.tail)
          .frame(minWidth: 60, idealWidth: 140, alignment: .leading)
          .help(doing)
      }
      if parts.contains(.progress), let progress = content.progress {
        HStack(spacing: 7) {
          Text(progress.pass)
          ProgressTrack(fraction: progress.fraction, accent: NodStyle.secondary)
            .frame(width: 56)
          Text(progress.change)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
      }
      if parts.contains(.spend), let spend = content.spend { Text(spend).fixedSize() }
    }
    .font(.system(size: 12))
    .foregroundStyle(NodStyle.secondary)
    .lineLimit(1)
  }

  private func name(isShort: Bool) -> some View {
    Button(action: onName) {
      HStack(spacing: 5) {
        Text(content.title)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .truncationMode(.tail)
          .frame(minWidth: isShort ? 60 : nil, idealWidth: isShort ? 60 : nil, alignment: .leading)
        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
          .font(.system(size: 8, weight: .semibold))
          .foregroundStyle(NodStyle.secondary)
      }
      .padding(.horizontal, 6)
      .frame(height: 26)
      .background(
        RoundedRectangle(cornerRadius: 7).fill(
          isOpen ? NodTokens.Palette.surfaceControl : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(content.title)
    .accessibilityLabel("\(content.title), details")
  }

  private func state(showsWord: Bool) -> some View {
    HStack(spacing: 6) {
      Circle().fill(content.tone.dot).frame(width: 7, height: 7)
      if showsWord { Text(content.state).foregroundStyle(content.tone.ink) }
    }
    .help(content.state)
    .accessibilityElement()
    .accessibilityLabel(content.state)
  }
}

extension LoopTopBarContent.Tone {
  /// The sidebar's green is a loop that is done, so one at work is the chat's light dot.
  var dot: Color {
    switch self {
    case .working: NodStyle.ink
    case .good: LoopState.succeeded.indicatorTint
    case .attention: NodStyle.attention
    case .bad: LoopState.failed.indicatorTint
    case .quiet: NodStyle.muted
    }
  }

  var ink: Color {
    switch self {
    case .attention: NodStyle.attentionInk
    case .bad: NodStyle.failed
    case .working, .good, .quiet: NodStyle.body
    }
  }
}

/// All the bar knows, under the loop's name.
struct LoopTopBarDetails: View {
  let facts: [LoopTopBarContent.Fact]
  /// Nothing for a loop that is over.
  let onRestart: (() -> Void)?
  let onShowInGraph: () -> Void
  /// Only while the loop's one tab has no strip with a close button.
  let onClose: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
        ForEach(facts) { fact in
          GridRow {
            Text(fact.name).foregroundStyle(NodStyle.secondary)
            Text(fact.value)
              .foregroundStyle(NodStyle.body)
              .lineLimit(4)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .font(.system(size: 12.5))
      .padding(EdgeInsets(top: 8, leading: 10, bottom: 10, trailing: 10))
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
      NodSideChatMenuRow(
        symbol: "point.3.connected.trianglepath.dotted", title: "Show in graph", detail: "",
        action: onShowInGraph)
      if let onRestart {
        NodSideChatMenuRow(
          symbol: "arrow.clockwise", title: "Restart session", detail: "", action: onRestart)
      }
      if let onClose {
        NodSideChatMenuRow(
          symbol: "xmark", title: "Close this loop", detail: "⌘W", action: onClose)
      }
    }
    .padding(6)
    .frame(width: 340)
    .background(NodTokens.Palette.surfaceMenu)
  }
}
