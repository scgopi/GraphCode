import AppKit
import ComposableArchitecture
import SwiftUI

/// A card with one question or one problem, over the message box.
struct NodCard<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) { content }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .fill(NodTokens.Palette.surfaceRaised)
      )
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
  }
}

struct NodNoticeCard: View {
  let notice: NodNotice
  let store: StoreOf<NodChatFeature>

  @State private var showsDetail = false
  @Environment(\.openURL) private var openURL

  var body: some View {
    NodCard {
      Text(notice.title)
        .font(.nod(size: 13, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
      Text(notice.message)
        .font(NodTokens.Typography.cardNote.scaledFont)
        .lineSpacing(NodTokens.Typography.cardNote.scaledLineSpacing)
        .foregroundStyle(NodStyle.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 2)
      NodFlowRow(spacing: 8) { buttons }
        .padding(.top, 11)
      if let detail = notice.detail { whatWentWrong(detail) }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private var buttons: some View {
    switch notice {
    case .signInRejected(.codex):
      Button("Continue with ChatGPT") { store.send(.signInTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      copilotInstead
      Button("Try again") { store.send(.continueTapped) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .planUsedUp:
      Button("Manage usage") { openURL(NodPlan.usagePage) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      copilotInstead
      Button("Try again") { store.send(.continueTapped) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .signInRejected(let engine) where engine.isInstalledProgram:
      Button("Try again") { store.send(.continueTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      Button("Copy the command") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(engine.signInCommand, forType: .string)
      }
      .buttonStyle(NodButtonStyle(weight: .secondary))
      copilotInstead
    case .unavailable:
      Button("Try again") { store.send(.continueTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      copilotInstead
    case .signInRejected(let engine):
      Button(engine == .claudeAgentSDK ? "Enter a new key" : "Sign in again") {
        store.send(.signInTapped)
      }
      .buttonStyle(NodButtonStyle(weight: .primary))
      Button(engine == .claudeAgentSDK ? "Use GitHub Copilot" : "Use an Anthropic API key") {
        store.send(.message(.engineChosen(engine.other)))
      }
      .buttonStyle(NodButtonStyle(weight: .secondary))
      Button("Check again") { store.send(.signedIn) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .signInThere:
      Button("Check again") { store.send(.signedIn) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      Button("Not now") { store.send(.noticeDismissed) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .nearlyFull:
      Button("Shorten and continue") { store.send(.compactNowTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      if store.state.offers("startFresh") {
        Button("Start fresh with a summary") { store.send(.message(.startFreshTapped)) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
      }
      Button("Not now") { store.send(.noticeDismissed) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .spendCap(let limit):
      Button(allowMore(limit)) {
        store.send(.continueTapped)
      }
      .buttonStyle(NodButtonStyle(weight: .primary))
      Button("Change the limit") { store.send(.raiseCapTapped) }
        .buttonStyle(NodButtonStyle(weight: .secondary))
      Button("End the run") { store.send(.noticeDismissed) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .earlierNod(_, let canRestart):
      if canRestart {
        Button("Restart this chat") { store.send(.program(.restartTapped)) }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
      Button("Not now") { store.send(.program(.putAway)) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    case .lostConnection, .failed:
      Button("Try again") { store.send(.continueTapped) }
        .buttonStyle(NodButtonStyle(weight: .primary))
      Button("Copy details") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(notice.detail ?? "", forType: .string)
      }
      .buttonStyle(NodButtonStyle(weight: .secondary))
      Button("Not now") { store.send(.noticeDismissed) }
        .buttonStyle(NodButtonStyle(weight: .plain))
    }
  }

  private func allowMore(_ limit: String?) -> String {
    guard let limit else { return "Allow as much again" }
    return limit.hasSuffix(" tokens")
      ? "Allow \(limit.dropLast(" tokens".count)) more tokens" : "Allow \(limit) more"
  }

  @ViewBuilder
  private var copilotInstead: some View {
    if store.side == nil {
      Button("Use GitHub Copilot") { store.send(.message(.engineChosen(.copilotSDK))) }
        .buttonStyle(NodButtonStyle(weight: .secondary))
    }
  }

  private func whatWentWrong(_ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        showsDetail.toggle()
      } label: {
        HStack(spacing: 8) {
          NodChevron(isOpen: showsDetail)
          Text("What went wrong")
        }
        .font(NodTokens.Typography.activity.scaledFont)
        .foregroundStyle(NodStyle.secondary)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if showsDetail {
        Text(detail)
          .font(.nod(size: 12, design: .monospaced))
          .foregroundStyle(NodStyle.body)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 18)
      }
    }
    .padding(.top, 10)
  }
}

/// What a chat says before its first message.
struct NodNewChat: View {
  let store: StoreOf<NodChatFeature>
  let projectName: String

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("What should this loop do?")
        .font(NodTokens.Typography.heading2.scaledFont)
        .foregroundStyle(NodStyle.ink)
      place
        .font(NodTokens.Typography.body.scaledFont)
        .lineSpacing(NodTokens.Typography.body.scaledLineSpacing)
        .foregroundStyle(NodStyle.body)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 470, alignment: .leading)
        .padding(.top, 8)
      instructions
      HStack(spacing: 4) {
        NodToolButton(
          title: store.goal == nil ? "Set a goal" : "Edit the goal", symbol: "checkmark"
        ) { store.send(.editGoalTapped) }
        if store.state.offers("setMode") {
          NodToolButton(
            title: store.state.mode == .plan ? "Starts with a plan" : "Start with a plan",
            symbol: "pencil"
          ) { store.send(.card(.modeChosen(.plan))) }
        }
        NodToolButton(title: "Continue another loop", symbol: "bubble.left") {
          store.send(.draftChanged("Continue the work of @"))
        }
      }
      .padding(.leading, -6)
      .padding(.top, 12)
    }
    .frame(maxWidth: NodTokens.Width.block, alignment: .leading)
    .padding(.bottom, 20)
    .nodSidePadding()
    .task { store.send(.mentionsWanted) }
  }

  @ViewBuilder
  private var instructions: some View {
    let lines = NodInstructionWords.lines(store.transcript.session?.instructions ?? [])
    if !lines.isEmpty {
      Text(lines.joined(separator: "\n"))
        .font(NodTokens.Typography.cardNote.scaledFont)
        .lineSpacing(NodTokens.Typography.cardNote.scaledLineSpacing)
        .foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 470, alignment: .leading)
        .padding(.top, 8)
    }
  }

  private var place: Text {
    var text = Text("Nod works in ") + Text(projectName).bold().foregroundStyle(NodStyle.ink)
    if let branch = store.branch {
      text =
        text + Text(", on the branch ")
        + Text(branch).font(.nod(size: 13, design: .monospaced)).foregroundStyle(NodStyle.ink)
    }
    let others = store.mentionCandidates.count
    guard others > 0 else { return text + Text(".") }
    return text + Text(". It can also see \(others) other loop\(others == 1 ? "" : "s") here.")
  }
}
