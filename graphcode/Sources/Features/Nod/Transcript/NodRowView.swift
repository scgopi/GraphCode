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
      .environment(\.nodSelected, list.selected(in: row.id))
      .overlay {
        if isTinted {
          Rectangle().fill(NodTokens.Palette.surfaceSelected.opacity(0.55))
            .allowsHitTesting(false)
        }
      }
      .overlay {
        if list.keyRow == row.id, !isPrompt {
          RoundedRectangle(cornerRadius: NodTokens.Radius.button)
            .stroke(NodStyle.focus, lineWidth: 2)
            .padding(.horizontal, -6)
        }
      }
  }

  /// Text and tables show a selection themselves.
  private var isTinted: Bool {
    switch row.content {
    case .images, .rule: list.selected(in: row.id) != nil
    default: false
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
        state: list.tableState(row.id),
        fixed: fixedWidths(table))
    case .images(let images):
      NodPicturesView(pictures: images)
    case .rule:
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    case .prompt(let message, let origin, let text, let sentAt, let version):
      if let inbound = list.slots.inboundMessage?(message, origin) {
        inbound.padding(.top, 12).environment(\.nodIsOpen, opened(message.id))
      } else {
        prompt(message, origin, text, sentAt, version)
      }
    case .divider(let text, let isStrong):
      NodWordsDivider(text: text, isStrong: isStrong)
    case .note(let text):
      quiet(text)
    case .activity(let activity, let isOpen):
      NodActivityLine(
        activity: activity, isOpen: isOpen,
        onToggle: { store.send(.foldChanged(id: row.id, isOpen: !isOpen)) },
        onStop: store.state.offers("stopCommand")
          ? { store.send(.message(.stopCommandTapped(callID: $0))) } : nil)
    case .step(let step, let isOpen, let place):
      NodStepRow(
        step: step, isOpen: isOpen, place: place, store: store, recipient: recipient(step),
        showsAll: opened(row.id),
        onToggle: { store.send(.foldChanged(id: row.id, isOpen: !isOpen)) },
        onUndo: undo(step))
    case .item(let item):
      itemView(item)
    case .checklist(let checklist, let isFinished, let isOpen):
      NodChecklistView(list: checklist, isFinished: isFinished, isOpen: isOpen) {
        store.send(.foldChanged(id: row.id, isOpen: !isOpen))
      }
    case .review(let hunks):
      if let first = hunks.first {
        NodReviewCard(hunks: hunks, store: store, isActive: hasKeys(first.staged.hunkID))
      }
    case .answerActions(let answer):
      Text(list.keyRow == row.id ? answer.when : "")
        .font(.nod(size: 12))
        .foregroundStyle(NodStyle.muted)
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
    case .changedFiles(let changes):
      NodChangedFilesView(changes: changes)
    case .document(let document):
      NodDocumentCard(document: document)
    case .stopped(let text, let canContinue, let canUndo):
      HStack(spacing: 10) {
        RoundedRectangle(cornerRadius: 2).fill(NodStyle.secondary).frame(width: 9, height: 9)
        Text(text)
        if canContinue {
          Button("Continue") { store.send(.continueTapped) }
            .buttonStyle(NodLinkButtonStyle())
            .padding(.leading, 6)
        }
        if canUndo, store.state.offers("undoEdits") {
          Button("Undo edits") { store.send(.message(.undoEditsTapped(turn: row.turn))) }
            .buttonStyle(NodLinkButtonStyle())
            .padding(.leading, 6)
            .help("Puts the files back as they were before this turn")
        }
        Spacer(minLength: 0)
      }
      .font(NodTokens.Typography.activity.scaledFont)
      .foregroundStyle(NodStyle.secondary)
    case .status(let line, let since):
      NodStatusLine(text: line.isEmpty ? "Working" : line, since: since)
    case .sources(let sources, let isOpen):
      NodSourcesView(sources: sources, isOpen: isOpen) {
        store.send(.foldChanged(id: row.id, isOpen: !isOpen))
      }
    case .forked(let fork):
      forked(fork)
    case .compacted(let shortened):
      NodWordsDivider(
        text: shortened.words,
        action: (
          store.isCompactedExpanded ? "Hide originals" : "Show originals",
          { store.send(.compactedToggled) }
        ))
    case .queued(let message, let turn):
      if store.transcript.forPerson.contains(where: { $0.id == message.id }) {
        waitingMail(message)
      } else {
        queuedRow(message, turn)
      }
    case .sent(let message, let text):
      sentRow(message, text)
    case .sideMark(let mark):
      sideMark(mark)
    case .gitNote(let note):
      NodGitNoteLine(note: note) { store.send(.delegate(.show(.page($0)))) }
    case .afterTurn(let turn):
      if let view = list.slots.afterTurn?(turn) { view }
    }
  }

  // MARK: The person's message

  @ViewBuilder
  private func prompt(
    _ message: NodEvent.UserMessage, _ origin: NodTurnOrigin, _ text: NodMarkdown, _ sentAt: Date,
    _ version: NodVersion?
  ) -> some View {
    let turn = row.turn
    if let edit = store.editingMessage, edit.turn == turn {
      VStack(spacing: 0) {
        NodPromptEditor(
          edit: edit, replaces: store.transcript.answers(from: turn),
          others: store.transcript.otherMessages(inTurn: turn),
          onChange: { store.send(.message(.editChanged($0))) },
          onSend: { store.send(.message(.editSent)) },
          onCancel: { store.send(.message(.editCancelled)) })
        Color.clear.frame(height: NodPromptBand.barHeight)
      }
    } else {
      VStack(spacing: 0) {
        NodPromptBand(
          message: message, origin: origin, text: text, isOpen: opened(row.id),
          isActive: list.keyRow == row.id, version: version,
          onVersion: { store.send(.message(.versionStepped(turn: turn, by: $0))) })
        Color.clear.frame(height: NodPromptBand.barHeight)
      }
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

  /// Single keys answer this card now.
  private func hasKeys(_ id: String) -> Bool {
    list.hasKeys && store.state.isBoxEmpty && store.transcript.openCard?.id == id
  }

  private func stopHelpers() { store.send(.card(.stopHelpersTapped)) }

  /// The runtime can take an edit back until the turn that made it is over.
  private func undo(_ step: NodStep) -> (() -> Void)? {
    let edits = step.edits.filter { $0.staged.autoAccepted && $0.resolution == nil }
    guard !edits.isEmpty, store.transcript.currentTurn?.number == row.turn else { return nil }
    let ids = edits.map(\.staged.hunkID)
    return { store.send(.card(.undoTapped(ids))) }
  }

  private func quiet(_ text: String) -> some View {
    Text(text)
      .font(NodTokens.Typography.activity.scaledFont)
      .foregroundStyle(NodStyle.muted)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  // MARK: Cards

  @ViewBuilder
  private func askView(_ item: NodTranscript.Item) -> some View {
    switch item {
    case .permission(let card) where card.isOpen:
      NodPermissionCard(
        ask: card.ask, store: store, isActive: hasKeys(card.ask.askID),
        projectName: projectName)
    case .question(let card) where card.isOpen && !card.asked.questions.isEmpty:
      NodQuestionCardView(asked: card.asked, store: store, isActive: hasKeys(card.asked.askID))
    case .conflict(let card) where card.isOpen:
      NodConflictCardView(ask: card.asked, store: store, isActive: hasKeys(card.asked.askID))
    default:
      NodAnsweredLines(item: item)
    }
  }

  @ViewBuilder
  private func planView(_ card: NodTranscript.PlanCard) -> some View {
    if card.isOpen {
      NodPlanCard(
        proposed: card.plan, store: store, isActive: hasKeys(card.plan.planID),
        canRunAsLoops: list.slots.loops != nil && store.side == nil)
    } else {
      NodPlanLine(
        card: card, loops: card.resolved?.nodeID.flatMap { list.slots.loops?($0) } ?? [],
        onOpen: list.slots.openLoop)
    }
  }

  @ViewBuilder
  private func draftView(_ draft: NodEvent.MailDraft) -> some View {
    if let slot = list.slots.mailDraft {
      slot(draft)
    } else {
      NodMailDraftCardView(
        draft: draft, isSent: store.sentDrafts[draft.draftID] != nil
      ) {
        store.send(.sendDraftTapped(draftID: draft.draftID, text: draft.text))
      }
    }
  }

  @ViewBuilder
  // swiftlint:disable:next cyclomatic_complexity
  private func itemView(_ item: NodTranscript.Item) -> some View {
    switch item {
    case .text, .steer:
      EmptyView()
    case .permission, .question, .conflict:
      askView(item)
    case .helpers(let group):
      NodHelpersView(
        group: group, opened: list.opened,
        onToggle: { id in
          if list.opened.remove(id) == nil { list.opened.insert(id) }
        }, onStop: store.state.offers("stopHelpers") ? stopHelpers : nil,
        onOpenBeside: store.side == nil
          ? { store.send(.delegate(.helperOpened($0.id, title: $0.title))) } : nil)
    case .tool, .hunk, .thought, .checklist, .autoDecision, .mailSent:
      EmptyView()
    case .serverLine(let line):
      NodToolServerLine(line: line) { store.send(.card(.signInServer(id: line.server.id, $0))) }
    case .goalCheck(let check):
      VStack(alignment: .leading, spacing: 10) {
        NodGoalCheckLine(check: check) {
          if !store.isGoalExpanded { store.send(.goalHeaderToggled) }
        }
        if let offer = list.slots.afterGoalCheck?(check) { offer }
      }
    case .plan(let card):
      planView(card)
    case .mailDraft(let draft):
      draftView(draft)
    }
  }
}

extension NodRowView {
  private func recipient(_ step: NodStep) -> String? {
    guard case .sent(let sent) = step.kind else { return nil }
    return list.slots.loopTitle(sent.mail.toNodeID)
  }

  private func sideMark(_ mark: NodSideMark) -> some View {
    HStack(spacing: 9) {
      Image(systemName: "bubble.left").font(.nod(size: 12))
      Text(
        "Side chat from here"
          + (mark.messages > 0 ? ", \(mark.messages) message\(mark.messages == 1 ? "" : "s")" : ""))
      switch mark.state {
      case .working: Text("Still working").foregroundStyle(NodStyle.muted)
      case .needsYou: NodNeedsYou(text: "Needs your approval")
      case .stopped: Text("Stopped before it finished").foregroundStyle(NodStyle.body)
      case nil: EmptyView()
      }
      Button("Open") { store.send(.delegate(.sideChatReopened(mark.id))) }
        .buttonStyle(NodLinkButtonStyle())
        .padding(.leading, 6)
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(NodStyle.secondary)
    .frame(minHeight: 24)
  }

  private func forked(_ fork: NodForkMark) -> some View {
    HStack(spacing: 9) {
      Image(systemName: "arrow.triangle.branch").font(.nod(size: 12))
      Text("Forked into")
      Button(fork.title) { list.slots.openLoop(fork.id) }.buttonStyle(NodLinkButtonStyle())
        .padding(.leading, -5)
      Text(NodMoment.time(fork.at)).foregroundStyle(NodStyle.muted)
      Spacer(minLength: 0)
    }
    .lineLimit(1)
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(NodStyle.secondary)
    .frame(minHeight: 24)
  }

  /// Looks the same whether Nod has taken it yet or not.
  @ViewBuilder
  private func sentRow(_ message: NodEvent.UserMessage, _ text: NodMarkdown) -> some View {
    if let inbound = list.slots.inboundMessage?(message, .mail) {
      inbound.environment(\.nodIsOpen, opened(message.id))
    } else {
      NodPromptBand(
        message: message, origin: message.isFromOthers ? .mail : .user,
        text: text, isOpen: opened(message.id))
    }
  }

  private func waitingMail(_ message: NodEvent.UserMessage) -> some View {
    let sender = list.slots.senderTitle(message) ?? "GraphCode"
    return VStack(alignment: .leading, spacing: NodTokens.Space.s) {
      VStack(alignment: .leading, spacing: 2) {
        NodNeedsYou(text: "A message from \(sender) waits for you")
        Text(store.transcript.whenWaitingMailGoes)
          .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.muted)
      }
      if let inbound = list.slots.inboundMessage?(message, .mail) {
        inbound.environment(\.nodIsOpen, opened(message.id))
      } else {
        Text(message.text).foregroundStyle(NodStyle.secondary)
          .font(NodTokens.Typography.activity.scaledFont)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func queuedRow(_ message: NodEvent.UserMessage, _ turn: Int?) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(turn == nil ? "Queued" : "Queued, sends when Nod is done")
        .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.muted)
      Text(message.text).foregroundStyle(NodStyle.secondary).lineLimit(2)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
    )
    .nodOwnSide(isNarrow: style.isNarrow)
  }
}

/// While Nod works and has done nothing yet: what it is doing, and for how long.
struct NodStatusLine: View {
  /// A command that goes on this long can be stopped by itself.
  static let stopAfter = 30

  let text: String
  let since: Date

  var body: some View {
    HStack(spacing: NodTokens.Space.s) {
      NodWorkingDot().frame(width: 10)
      Text(text).foregroundStyle(NodStyle.secondary).lineLimit(1)
      NodRunningTime(since: since)
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .frame(minHeight: 22)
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
      let prompt = store.state.shownTranscript.turns.last(where: { $0.number == turn })?.prompt,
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
          .padding(.horizontal, 16)
          .padding(.vertical, 11)
          .background(
            RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
              .fill(NodTokens.Palette.surfaceRaised))
      }
      .buttonStyle(.plain)
      .help("Go to the start of this answer")
      .nodOwnSide(isNarrow: style.isNarrow)
      .frame(width: NodTokens.Width.column(forPane: paneWidth))
      .padding(.top, 14)
      .padding(.bottom, 10)
      .frame(maxWidth: .infinity)
      .background(NodStyle.paneBackground)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.height
      } action: {
        list.pinnedHeight = $0
      }
      .onDisappear { list.pinnedHeight = 0 }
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
          Image(systemName: "chevron.down").font(.nod(size: 11, weight: .medium))
          Text(store.transcript.isRunning ? "Nod is still writing" : "Go to the latest")
        }
        .font(.nod(size: 13))
        .foregroundStyle(NodStyle.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 32)
        // The usual style draws a flat line at both ends.
        .background(Capsule(style: .circular).fill(NodTokens.Palette.surfaceMenu))
        .overlay(
          Capsule(style: .circular).strokeBorder(NodTokens.Palette.lineStrong, lineWidth: 1))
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
