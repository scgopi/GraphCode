import GraphcodeKit
import SwiftUI

/// What to do about a program the person installs. To Codex they sign in here, with ChatGPT.
/// For another one Nod only says the command and looks again.
struct NodProgramSignIn<Other: View>: View {
  @Bindable var model: NodSetupModel
  let engine: NodEngine
  var onUse: (() -> Void)?
  @ViewBuilder let other: Other

  @Environment(\.openURL) private var openURL

  var body: some View {
    let status = model.programs[engine] ?? .loading
    VStack(alignment: .leading, spacing: 12) {
      Text(words(status))
        .font(.nod(size: 14))
        .foregroundStyle(NodStyle.body)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      if engine == .codex { chatGPT(status) }
      if status == .notSignedIn, engine != .codex {
        HStack(spacing: 14) {
          Text(engine.signInCommand)
            .font(.nod(size: 16, design: .monospaced))
            .foregroundStyle(NodStyle.ink)
            .textSelection(.enabled)
          Button("Copy") { model.copyToPasteboard(engine.signInCommand) }
            .buttonStyle(NodButtonStyle(weight: .secondary))
        }
      }
      HStack(spacing: 8) {
        if status == .signedIn {
          if let onUse {
            Button("Use \(engine.displayName)", action: onUse)
              .buttonStyle(NodButtonStyle(weight: .primary))
          }
        } else if engine != .codex || status != .notSignedIn {
          Button(model.isCheckingPrograms ? "Checking" : "Check again") {
            Task { await model.checkPrograms() }
          }
          .buttonStyle(NodButtonStyle(weight: .primary))
          .disabled(model.isCheckingPrograms)
          if status == .notInstalled, let page = engine.installPage {
            Button("How to install it") { openURL(page) }
              .buttonStyle(NodButtonStyle(weight: .secondary))
          }
        }
        other
      }
    }
    .sheet(isPresented: $model.showsPlanNote) {
      NodPlanNote {
        model.closePlanNote()
        onUse?()
      }
    }
    .task {
      await model.checkPrograms(again: false)
      await model.checkPrograms()
    }
  }

  @ViewBuilder
  private func chatGPT(_ status: NodEngineOffer.Status) -> some View {
    switch model.chatGPTPhase {
    case .opening:
      Text("Opening ChatGPT in your browser").font(.nod(size: 13))
        .foregroundStyle(NodStyle.secondary)
    case .waiting(let page):
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(
          "Go on in your browser. This screen changes when you are done. "
            + "If ChatGPT refuses the account, press Cancel and choose “Use another account”."
        )
        .font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 8) {
        Button("Open the page again") { model.openAgain(page) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
        Button("Cancel") { model.cancelChatGPTSignIn() }
          .buttonStyle(NodButtonStyle(weight: .plain))
      }
    case .idle, .failed:
      if case .failed(let words) = model.chatGPTPhase {
        Text(words).font(.nod(size: 13)).foregroundStyle(NodStyle.failed)
          .fixedSize(horizontal: false, vertical: true)
      }
      if status == .notSignedIn {
        Button("Continue with ChatGPT") { model.startChatGPTSignIn() }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
      if model.offersAnotherChatGPT {
        HStack(spacing: 8) {
          Button("Use another account") { model.startChatGPTSignIn(asNew: true) }
          if model.chatGPTAccount != nil {
            Button("Sign out") { Task { await model.signOutOfChatGPT() } }
          }
        }
        .buttonStyle(NodButtonStyle(weight: .plain))
        .padding(.leading, -12)
      }
    }
  }

  private var chatGPTWords: String {
    let account = model.chatGPTAccount
    let name = account?.email.map { " as \($0)" } ?? ""
    if account?.canUsePlan == false {
      return "You are signed in to ChatGPT\(name), but did not allow GraphCode to use your plan. "
        + "Go on with ChatGPT again and allow it."
    }
    return "Codex runs on your ChatGPT plan. You sign in with ChatGPT in your browser, "
      + "and GraphCode keeps the sign-in in your Keychain."
  }

  private func words(_ status: NodEngineOffer.Status) -> String {
    let name = engine.displayName
    switch status {
    case .notSignedIn where engine == .codex: return chatGPTWords
    case .signedIn where engine == .codex:
      let account = model.chatGPTAccount?.email.map { " as \($0)" } ?? ""
      return "You are signed in to ChatGPT\(account), and Codex uses your plan. Your "
        + "permissions in Nod decide what it may change and run."
    case .signedIn:
      return "\(name) is installed and signed in. Your permissions in Nod decide what it may "
        + "change and run, whatever \(name)'s own settings allow."
    case .notSignedIn: return "\(name) is not signed in. Run this in a terminal, then check again."
    case .notInstalled: return "\(name) is not installed on this Mac."
    case .unusable(let problem): return problem
    case .tooOld(let version, let oldest):
      return "\(name) \(version) is too old for Nod. Update it to \(oldest) or later."
    case .tooNew(let version, let tested):
      return "Nod was not tested with \(name) \(version) yet. It works with \(tested). GraphCode "
        + "looks for newly tested versions each time it starts."
    case .loading: return "Looking for \(name) on this Mac."
    case .failed: return "Nod could not find out about \(name). Check again."
    }
  }
}

/// Shown once, after the first sign-in.
struct NodPlanNote: View {
  let onDone: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("You're using your ChatGPT plan")
        .font(.nod(size: 18, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
      Text(
        "What Codex does in Nod counts toward the usage of your plan, like Codex elsewhere. "
          + "You can see your usage in ChatGPT's settings and sign out in GraphCode at any time."
      )
      .font(.nod(size: 14))
      .lineSpacing(4)
      .foregroundStyle(NodStyle.body)
      .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 8) {
        Button("Got it", action: onDone)
          .buttonStyle(NodButtonStyle(weight: .primary))
          .keyboardShortcut(.defaultAction)
        Link("Manage usage", destination: NodPlan.usagePage)
          .buttonStyle(NodButtonStyle(weight: .plain))
      }
      .padding(.top, 4)
    }
    .padding(22)
    .frame(width: 420, alignment: .leading)
    .background(NodStyle.paneBackground)
    .interactiveDismissDisabled()
  }
}

enum NodPlan {
  static let usagePage = URL(string: "https://chatgpt.com/settings/usage")!
}
