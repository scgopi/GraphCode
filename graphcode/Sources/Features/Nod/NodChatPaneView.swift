import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Nod's chat, in the slot a CLI loop's terminal takes (design 1a, with 1b's folded Work
/// block and queued row): the goal pinned on top, one reading column, failure banners and
/// the composer at the bottom. The graph layer draws into `NodGraphSlots`.
struct NodChatPaneView: View {
  @Bindable var store: StoreOf<NodChatFeature>
  /// For the permission card's "Always in <project>".
  var projectName: String

  @Environment(\.nodGraphSlots) private var slots
  @Environment(\.nodPaneFocus) private var focus
  @State private var list = NodListModel()
  @State private var wideTable: NodTable?

  var body: some View {
    VStack(spacing: 0) {
      if store.goal != nil {
        goalHeader
      }
      slots.contextStrip?()
      messages
      bottom
    }
    .background(NodStyle.paneBackground)
    .background { NodPaneClicks(onClick: focus.onFocused) }
    .task { await store.send(.task).finish() }
  }

  // MARK: Goal header

  private var goalTint: Color { store.loopType.accent }

  private var goalHeader: some View {
    let verdict = NodChatPresentation.goalVerdict(for: store.transcript)
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        store.send(.goalHeaderToggled)
      } label: {
        HStack(spacing: 10) {
          RoundedRectangle(cornerRadius: 2).fill(goalTint).frame(width: 8, height: 8)
          Text(store.goal ?? "")
            .font(.system(size: 12))
            .foregroundStyle(Color.white.opacity(0.85))
            .lineLimit(store.isGoalExpanded ? nil : 1)
            .multilineTextAlignment(.leading)
          Spacer(minLength: 8)
          Text(NodChatPresentation.verdictLabel(verdict))
            .font(.system(size: 11))
            .foregroundStyle(Self.verdictColor(verdict))
          Text(store.isGoalExpanded ? "▴" : "▾")
            .font(.system(size: 11))
            .foregroundStyle(NodStyle.muted)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if store.isGoalExpanded, let check = store.transcript.lastGoalCheck {
        NodGoalClauseList(clauses: check.clauses)
          .padding(.horizontal, 36)
          .padding(.bottom, 10)
      }
    }
    .background(goalTint.opacity(0.08))
    .overlay(alignment: .bottom) { Rectangle().fill(goalTint.opacity(0.25)).frame(height: 1) }
  }

  static func verdictColor(_ verdict: NodChatPresentation.GoalVerdict) -> Color {
    switch verdict {
    case .unchecked: return NodStyle.muted
    case .notYet: return NodStyle.attentionInk.opacity(0.9)
    case .holds: return NodStyle.met
    }
  }

  // MARK: Messages

  private var messages: some View {
    GeometryReader { pane in
      let style = NodMarkdownStyle(isNarrow: pane.size.width < NodTokens.Width.narrowPaneBelow)
      NodMessageList(
        input: NodRowInput(
          transcript: store.transcript, showsCompacted: store.isCompactedExpanded,
          hasAfterTurn: slots.afterTurn != nil, style: style, sideMarks: slots.sideMarks,
          notice: store.side.map { side in
            side.moment().map { "Knows the main chat up to \($0)" } ?? "Side chat"
          }),
        slots: slots, model: list, width: pane.size.width, onLink: actions.openLink
      ) { row in
        NodRowView(row: row, store: store, list: list, projectName: projectName)
          .environment(\.nodContentActions, actions)
          .environment(\.nodMarkdownStyle, style)
      }
      .overlay(alignment: .top) {
        NodPinnedQuestion(store: store, list: list, style: style, paneWidth: pane.size.width)
      }
      .overlay(alignment: .bottom) {
        if let side = store.side, !store.transcript.hasTurns { NodSideIntro(side: side) }
      }
      .overlay(alignment: .bottom) {
        NodJumpToLatest(store: store, list: list)
      }
    }
    .overlay {
      if let wideTable {
        NodWideTableView(table: wideTable, title: "Table") { self.wideTable = nil }
      }
    }
  }

  private var actions: NodContentActions {
    NodContentActions(
      openLink: { address in
        guard let link = NodLink(address) else { return }
        switch link {
        case .web(let url), .mail(let url), .app(let url): NSWorkspace.shared.open(url)
        case .file, .heading: break
        }
      },
      openWide: { wideTable = $0 },
      addToMessage: { text in
        let draft = store.draft
        store.send(.draftChanged(draft.isEmpty ? text : "\(draft)\n\n\(text)"))
      })
  }

  /// A running tool card already says what the activity line would.
  nonisolated static func isRunningTool(_ item: NodTranscript.Item) -> Bool {
    if case .tool(let card) = item { return card.status == .running }
    return false
  }

  // MARK: Bottom

  private var bottom: some View {
    VStack(spacing: 8) {
      slots.aboveComposer?()
      if let banner = NodChatPresentation.banner(for: store.transcript) {
        NodBannerView(
          banner: banner,
          onSignIn: { store.send(.signInTapped) },
          onCompact: { store.send(.compactNowTapped) },
          onRaiseCap: { store.send(.raiseCapTapped) })
      }
      if store.isStartingRuntime {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Starting Nod…").font(.system(size: 11.5)).foregroundStyle(.secondary)
          Spacer()
        }
      }
      if let error = store.sendError {
        HStack(spacing: 8) {
          Text(error).font(.system(size: 11.5)).foregroundStyle(NodStyle.failed)
          Spacer()
          Button("Dismiss") { store.send(.errorDismissed) }.buttonStyle(NodLinkButtonStyle())
        }
      }
      NodComposerView(store: store)
    }
    .frame(maxWidth: NodStyle.columnWidth)
    .padding(.top, 4)
    .padding(.bottom, 16)
    .nodSidePadding()
    .frame(maxWidth: .infinity)
  }
}

/// Design section 8: what a CLI hides in its scrollback, as one line above the composer.
struct NodBannerView: View {
  let banner: NodChatPresentation.Banner
  let onSignIn: () -> Void
  let onCompact: () -> Void
  let onRaiseCap: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Circle().fill(tint).frame(width: 7, height: 7)
      Text(message)
        .font(.system(size: 12))
        .foregroundStyle(NodStyle.ink)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      action
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.09)))
    .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.4), lineWidth: 1))
  }

  private var tint: Color {
    switch banner {
    case .contextNearlyFull: return NodStyle.actionInk
    case .signInExpired, .spendCap: return NodStyle.attention
    case .other: return NodStyle.failed
    }
  }

  private var message: String {
    switch banner {
    case .signInExpired(let text), .spendCap(let text), .other(let text): return text
    case .contextNearlyFull(let percent): return "\(percent)% of context used"
    }
  }

  @ViewBuilder
  private var action: some View {
    switch banner {
    case .signInExpired:
      Button("Sign in", action: onSignIn).buttonStyle(NodButtonStyle(weight: .primary))
    case .contextNearlyFull:
      Button("Compact now", action: onCompact).buttonStyle(NodButtonStyle(weight: .secondary))
    case .spendCap:
      Button("Raise cap", action: onRaiseCap).buttonStyle(NodButtonStyle(weight: .primary))
    case .other:
      EmptyView()
    }
  }
}

/// What a side chat says before its first question.
struct NodSideIntro: View {
  let side: NodSideContext

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Ask something on the side")
        .font(NodTokens.Typography.heading2.font)
        .foregroundStyle(NodStyle.ink)
      Text(
        (side.moment().map { "This chat knows the main chat up to \($0). " } ?? "")
          + "The main chat is not told what you say here."
      )
      .padding(.top, 8)
      Text(
        "It works in the same folder and can do everything the main chat can. "
          + "Close it with ⌘W and it is kept."
      )
      .font(.system(size: 13))
      .lineSpacing(4)
      .foregroundStyle(NodStyle.secondary)
      .padding(.top, 10)
    }
    .font(NodTokens.Typography.bodyNarrow.font)
    .lineSpacing(NodTokens.Typography.bodyNarrow.lineSpacing)
    .foregroundStyle(NodStyle.body)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: 460, alignment: .leading)
    .frame(maxWidth: NodTokens.Width.block, alignment: .leading)
    .padding(.bottom, 26)
    .nodSidePadding()
  }
}
