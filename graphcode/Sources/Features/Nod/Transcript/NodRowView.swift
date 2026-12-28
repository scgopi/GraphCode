import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Every row that is not plain text.
struct NodRowView: View {
  let row: NodRow
  @Bindable var store: StoreOf<NodChatFeature>
  let list: NodListModel
  let projectName: String

  @Environment(\.nodContentActions) private var actions
  @Environment(\.nodMarkdownStyle) private var style

  var body: some View {
    content
      .environment(\.nodMarks, list.marks(for: row.id))
      .overlay {
        if list.keyRow == row.id, !isPrompt {
          RoundedRectangle(cornerRadius: NodTokens.Radius.button)
            .stroke(NodStyle.action, lineWidth: 2)
            .padding(.horizontal, -6)
        }
      }
  }

  private var isPrompt: Bool { if case .prompt = row.content { return true } else { return false } }

  @ViewBuilder
  private var content: some View {
    switch row.content {
    case .prose:
      EmptyView()
    case .code(let code):
      NodCodeBlockView(
        code: code,
        isWrapped: Binding(
          get: { list.wrapped.contains(row.id) },
          set: { if $0 { list.wrapped.insert(row.id) } else { list.wrapped.remove(row.id) } }))
    case .table(let table):
      NodTableView(
        table: table,
        state: Binding(
          get: { list.tables[row.id] ?? NodTableState() }, set: { list.tables[row.id] = $0 }),
        fixed: fixedWidths(table))
    case .images(let images):
      NodImagePlaceholder(images: images)
    case .rule:
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    case .prompt(let message, let origin, let text, let sentAt):
      if let inbound = list.slots.inboundMessage?(message, origin) {
        inbound.padding(.top, 24)
      } else {
        NodPromptBand(
          message: message, origin: origin, text: text, sentAt: sentAt, isOpen: opened(row.id),
          isActive: list.keyRow == row.id,
          showsTools: list.keyRow == row.id || list.hoveredTurn == row.turn)
      }
    case .divider(let text, let isStrong):
      NodWordsDivider(text: text, isStrong: isStrong)
    case .note(let text):
      quiet(text)
    case .activity(let activity, let isOpen):
      NodActivityLine(activity: activity, isOpen: isOpen) {
        store.send(.foldChanged(id: row.id, isOpen: !isOpen))
      }
    case .step(let step, let isOpen):
      NodStepRow(
        step: step, isOpen: isOpen, showsAll: opened(row.id),
        onToggle: { store.send(.foldChanged(id: row.id, isOpen: !isOpen)) },
        onOpenInTerminal: { store.send(.openInShellTabTapped(command: $0)) })
    case .item(let item):
      itemView(item)
    case .answerActions(let answer):
      answerActions(answer)
    case .turnSummary(let ended):
      quiet(
        "\(ended.filesChanged) file\(ended.filesChanged == 1 ? "" : "s") changed, "
          + "+\(ended.added) −\(ended.removed)")
    case .stopped(let text, let canContinue):
      HStack(spacing: 10) {
        RoundedRectangle(cornerRadius: 2).fill(NodStyle.secondary).frame(width: 9, height: 9)
        Text(text)
        if canContinue {
          Button("Continue") { store.send(.continueTapped) }
            .buttonStyle(NodLinkButtonStyle())
            .padding(.leading, 6)
        }
        Spacer(minLength: 0)
      }
      .font(NodTokens.Typography.activity.font)
      .foregroundStyle(NodStyle.secondary)
    case .status(let line, let since):
      NodStatusLine(text: line.isEmpty ? "Working" : line, since: since)
    case .compacted(let shortened):
      NodWordsDivider(
        text: shortened.words,
        action: (
          store.isCompactedExpanded ? "Hide originals" : "Show originals",
          { store.send(.compactedToggled) }
        ))
    case .queued(let message, let turn):
      queuedRow(message, turn)
    case .sideMark(let mark):
      sideMark(mark)
    case .afterTurn(let turn):
      if let view = list.slots.afterTurn?(turn) { view }
    }
  }

  private func opened(_ id: String) -> Binding<Bool> {
    Binding(
      get: { list.opened.contains(id) },
      set: { if $0 { list.opened.insert(id) } else { list.opened.remove(id) } })
  }

  /// Chosen once, from the header and the first row, so no column moves while rows arrive.
  private func fixedWidths(_ table: NodTable) -> [CGFloat]? {
    if let kept = list.tableWidths[row.id], kept.count == table.columns.count { return kept }
    guard table.isOpen, table.rows.count > 1 else { return nil }
    var start = table
    start.rows = Array(table.rows.prefix(1))
    let chosen = NodTableLayout.widths(start, available: NodTokens.Width.block)
    guard !chosen.isWide else { return nil }
    list.tableWidths[row.id] = chosen.columns
    return chosen.columns
  }

  private func quiet(_ text: String) -> some View {
    Text(text)
      .font(NodTokens.Typography.activity.font)
      .foregroundStyle(NodStyle.muted)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  // MARK: Cards

  @ViewBuilder
  private func itemView(_ item: NodTranscript.Item) -> some View {
    switch item {
    case .text:
      EmptyView()
    case .steer(let message):
      steerRow(message)
    case .tool:
      EmptyView()
    case .hunk(let card):
      NodHunkCardView(
        card: card,
        isCommenting: store.commentingHunkID == card.staged.hunkID,
        comment: $store.hunkComment.sending(\.hunkCommentChanged),
        onDecide: { store.send(.hunkDecided(hunkID: card.staged.hunkID, $0)) },
        onSubmitComment: { store.send(.hunkCommentSubmitted) },
        onCancelComment: { store.send(.hunkCommentCancelled) })
    case .permission(let card):
      NodPermissionCardView(card: card, projectName: projectName) {
        store.send(.permissionDecided(askID: card.ask.askID, $0))
      }
    case .autoDecision(let decision):
      NodAutoDecisionRow(decided: decision.decided)
    case .goalCheck(let check):
      VStack(alignment: .leading, spacing: 10) {
        NodGoalCheckLine(check: check) {
          if !store.isGoalExpanded { store.send(.goalHeaderToggled) }
        }
        if let offer = list.slots.afterGoalCheck?(check) { offer }
      }
    case .plan(let plan):
      if let slot = list.slots.plan {
        slot(plan)
      } else {
        NodPlanCardView(plan: plan, canRun: !store.unavailableCommands.contains("runPlan")) {
          store.send(.runPlanTapped(planID: plan.planID, mode: $0))
        }
      }
    case .mailDraft(let draft):
      if let slot = list.slots.mailDraft {
        slot(draft)
      } else {
        NodMailDraftCardView(
          draft: draft, canSend: !store.unavailableCommands.contains("sendDraft")
        ) {
          store.send(.sendDraftTapped(draftID: draft.draftID, text: draft.text))
        }
      }
    }
  }

  // MARK: Lines

  private func answerActions(_ answer: NodAnswer) -> some View {
    NodAnswerActions(
      answer: answer,
      isShown: answer.isNewest || list.hoveredTurn == row.turn || list.keyRow == row.id,
      isSideChat: store.side != nil,
      isForking: Binding(
        get: { store.forkMenuMessageID == answer.message.id },
        set: { isOpen in
          if isOpen != (store.forkMenuMessageID == answer.message.id) {
            store.send(.forkMenuToggled(messageID: answer.message.id))
          }
        }),
      markdown: { NodMarkdown(answer.message.text, style: style) },
      onAddToMain: { store.send(.delegate(.addToMainChat(answer.message.text))) },
      onAskOnSide: { store.send(.delegate(.sideChat(question: ""))) },
      onFork: { store.send(.forkChosen(messageID: answer.message.id, asSibling: true)) })
  }

  private func sideMark(_ mark: NodSideMark) -> some View {
    HStack(spacing: 9) {
      Image(systemName: "bubble.left").font(.system(size: 12))
      Text(
        "Side chat from here"
          + (mark.messages > 0 ? ", \(mark.messages) message\(mark.messages == 1 ? "" : "s")" : ""))
      switch mark.state {
      case .working: Text("Still working").foregroundStyle(NodStyle.muted)
      case .needsYou: NodNeedsYou(text: "Needs your approval")
      case nil: EmptyView()
      }
      Button("Open") { store.send(.delegate(.sideChatReopened(mark.id))) }
        .buttonStyle(NodLinkButtonStyle())
        .padding(.leading, 6)
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.font)
    .foregroundStyle(NodStyle.secondary)
    .frame(height: 24)
  }

  private func steerRow(_ message: NodEvent.UserMessage) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text("Added while Nod worked").foregroundStyle(NodStyle.muted)
      Text(message.text).foregroundStyle(NodStyle.ink)
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.font)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .fill(NodTokens.Palette.surfaceRaised))
  }

  private func queuedRow(_ message: NodEvent.UserMessage, _ turn: Int?) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text("Queued").foregroundStyle(NodStyle.muted)
      Text(message.text).foregroundStyle(NodStyle.secondary).lineLimit(2)
      Spacer(minLength: 8)
      if turn != nil { Text("Sends when Nod is done").foregroundStyle(NodStyle.muted) }
    }
    .font(NodTokens.Typography.activity.font)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
  }
}

/// A person's message: a band as wide as the column, set like the answer under it.
struct NodPromptBand: View {
  static let foldAbove = 12
  static let toolsHeight: CGFloat = 36

  let message: NodEvent.UserMessage
  let origin: NodTurnOrigin
  let text: NodMarkdown
  let sentAt: Date
  @Binding var isOpen: Bool
  var isActive = false
  var showsTools = false

  @State private var height: CGFloat = 0

  @Environment(\.nodMarkdownStyle) private var style

  private var foldedHeight: CGFloat { style.body.lineHeight * CGFloat(Self.foldAbove) }
  private var isLong: Bool { height > foldedHeight + style.body.lineHeight }

  var body: some View {
    VStack(spacing: 0) {
      NodPromptTools(sentAt: sentAt, markdown: text, source: message.text)
        .opacity(showsTools ? 1 : 0)
        .frame(height: Self.toolsHeight)
        .accessibilityHidden(!showsTools)
      band
    }
  }

  private var band: some View {
    VStack(alignment: .leading, spacing: 6) {
      if origin == .handoff || origin == .mail {
        Text(origin == .handoff ? "Handed to this loop" : "Message from another loop")
          .font(NodTokens.Typography.hint.font)
          .foregroundStyle(NodStyle.muted)
      }
      NodMarkdownView(markdown: text)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          height = $0
        }
        .frame(maxHeight: isLong && !isOpen ? foldedHeight : nil, alignment: .top)
        .clipped()
      if isLong {
        Button(isOpen ? "Show less" : "Show all") { isOpen.toggle() }
          .buttonStyle(NodLinkButtonStyle())
      }
      if !message.attachments.isEmpty {
        NodFlowRow(spacing: 6) {
          ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, attachment in
            NodChip { Label(attachment.name, systemImage: attachment.symbol) }
          }
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .fill(NodTokens.Palette.surfaceRaised)
    )
    .overlay {
      if isActive {
        RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
          .stroke(NodStyle.action, lineWidth: 2)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("You said")
  }
}

/// While Nod works: what it is doing, and for how long.
struct NodStatusLine: View {
  let text: String
  let since: Date

  var body: some View {
    HStack(spacing: 9) {
      NodWorkingDot()
      Text(text).foregroundStyle(NodStyle.secondary).lineLimit(1)
      TimelineView(.periodic(from: since, by: 1)) { context in
        let seconds = Int(context.date.timeIntervalSince(since))
        if since > .distantPast, (0..<86_400).contains(seconds) {
          Text(NodChatPresentation.elapsed(seconds: seconds))
            .monospacedDigit()
            .foregroundStyle(NodStyle.muted)
        }
      }
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.font)
    .frame(height: 22)
  }
}

/// Dips like a nod while Nod works, and stays still for those who asked for less motion.
struct NodWorkingDot: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
      Circle()
        .fill(NodStyle.ink)
        .frame(width: 6, height: 6)
        .offset(y: reduceMotion ? 0 : Self.dip(context.date))
    }
    .frame(width: 6, height: 10)
    .accessibilityHidden(true)
  }

  static func dip(_ date: Date) -> CGFloat {
    let period = NodTokens.Motion.nodPeriod
    let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
    guard phase < 0.4 else { return 0 }
    return 3 * sin(phase / 0.4 * .pi)
  }
}

/// The question a long answer belongs to, held at the top while the answer is read.
struct NodPinnedQuestion: View {
  let store: StoreOf<NodChatFeature>
  let list: NodListModel
  let style: NodMarkdownStyle
  let paneWidth: CGFloat

  var body: some View {
    if let turn = list.pinnedTurn,
      let prompt = store.transcript.turns.last(where: { $0.number == turn })?.prompt,
      list.slots.inboundMessage?(prompt, .user) == nil
    {
      Button {
        list.scrollToRow("\(turn).prompt", 0)
      } label: {
        Text(NodPromptText.shown(prompt.text, read: { _ in nil }))
          .font(style.body.font)
          .lineSpacing(style.body.lineSpacing)
          .foregroundStyle(NodStyle.ink)
          .lineLimit(2)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.vertical, 11)
          .background(
            RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
              .fill(NodTokens.Palette.surfaceRaised))
      }
      .buttonStyle(.plain)
      .help("Go to the start of this answer")
      .frame(width: NodTokens.Width.column(forPane: paneWidth))
      .padding(.top, 14)
      .padding(.bottom, 10)
      .frame(maxWidth: .infinity)
      .background(NodStyle.paneBackground)
    }
  }
}

struct NodJumpToLatest: View {
  let store: StoreOf<NodChatFeature>
  let list: NodListModel

  var body: some View {
    if !list.isAtBottom {
      Button {
        list.scrollToBottom()
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "chevron.down").font(.system(size: 11, weight: .medium))
          Text(store.transcript.isRunning ? "Nod is still writing" : "Go to the latest")
        }
        .font(.system(size: 13))
        .foregroundStyle(NodStyle.ink)
        .padding(.horizontal, 14)
        .frame(height: 32)
        .background(Capsule().fill(NodTokens.Palette.surfaceMenu))
        .overlay(Capsule().stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
      }
      .buttonStyle(.plain)
      .padding(.bottom, 10)
    }
  }
}

/// The design's empty space at each side, which depends on how wide the pane is.
private struct NodSidePadding: ViewModifier {
  @State private var width: CGFloat = 900

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, NodTokens.Width.side(forPane: width))
      .frame(maxWidth: .infinity)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        width = $0
      }
  }
}

extension View {
  func nodSidePadding() -> some View { modifier(NodSidePadding()) }
}
