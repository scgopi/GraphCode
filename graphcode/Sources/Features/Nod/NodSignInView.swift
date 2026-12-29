import GraphcodeKit
import SwiftUI

/// The chat's first screen when Nod has nothing to sign in with.
struct NodSignInView: View {
  @State var model: NodSetupModel
  @State var engine: NodEngine
  /// A chat that has begun belongs to the engine it began with.
  let isEngineFixed: Bool
  /// Whether new chats begin with what is chosen here.
  let setsDefault: Bool
  /// Whether the person is there for every turn, which some engines need.
  let isMainChat: Bool
  let onSignedIn: () -> Void
  let onLater: () -> Void

  @State private var width: CGFloat = 680
  @FocusState private var isKeyFocused: Bool

  init(
    model: @autoclosure @escaping () -> NodSetupModel, engine: NodEngine,
    isEngineFixed: Bool = false, setsDefault: Bool = true, isMainChat: Bool = true,
    onSignedIn: @escaping () -> Void, onLater: @escaping () -> Void
  ) {
    _model = State(wrappedValue: model())
    _engine = State(wrappedValue: engine)
    self.isEngineFixed = isEngineFixed
    self.setsDefault = setsDefault
    self.isMainChat = isMainChat
    self.onSignedIn = onSignedIn
    self.onLater = onLater
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(!setsDefault ? "Sign in" : isEngineFixed ? "Sign in again" : "Choose how Nod signs in")
        .font(.nod(size: 24, weight: .semibold))
        .foregroundStyle(NodStyle.ink)
      Text(
        isEngineFixed
          ? "Nod carries on with this chat once it is signed in."
          : "Nod uses models from one of these. You can change it later in Settings."
      )
      .font(.nod(size: 15))
      .foregroundStyle(NodStyle.body)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.top, 8)
      .padding(.bottom, 20)
      Group {
        if width >= 520, offered.count < 3 {
          HStack(alignment: .top, spacing: 14) { choices }
        } else if width >= 520 {
          LazyVGrid(columns: [.init(spacing: 14), .init()], spacing: 14) { choices }
        } else {
          VStack(spacing: 10) { choices }
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      Group {
        switch engine {
        case .copilotSDK: copilot
        case .claudeAgentSDK: anthropic
        case .codex, .openCode, .antigravity: program
        }
      }
      .padding(.top, 20)
    }
    .frame(maxWidth: 680, alignment: .leading)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
    .padding(.horizontal, width < 520 ? 16 : 40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(NodStyle.paneBackground)
    .onChange(of: model.copilotPhase) { _, phase in
      if case .signedIn = phase { finish() }
    }
  }

  private func finish() {
    if setsDefault { model.selectEngine(engine) }
    onSignedIn()
  }

  private var offered: [NodEngine] {
    isEngineFixed
      ? [engine] : NodEngine.offered.filter { isMainChat || !$0.isOnlyForChats }
  }

  @ViewBuilder
  private var choices: some View {
    if offered.contains(.copilotSDK) {
      choice(
        .copilotSDK, "GitHub Copilot",
        "Uses your Copilot plan. You sign in with GitHub in the browser.")
    }
    if offered.contains(.claudeAgentSDK) {
      choice(
        .claudeAgentSDK, "Anthropic API key", "Claude models, billed to your Anthropic account.")
    }
    ForEach(offered.filter(\.isInstalledProgram), id: \.self) { program in
      choice(
        program, program.displayName,
        program == .codex
          ? "Uses your ChatGPT plan. You sign in with ChatGPT in the browser."
          : "Uses the \(program.displayName) on this Mac and the sign-in it keeps.")
    }
  }

  private func choice(_ value: NodEngine, _ title: String, _ detail: String) -> some View {
    Button {
      engine = value
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: engine == value ? "largecircle.fill.circle" : "circle")
          .font(.nod(size: 13))
          .foregroundStyle(engine == value ? NodStyle.action : NodStyle.secondary)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.nod(size: 15, weight: .semibold)).foregroundStyle(NodStyle.ink)
          Text(detail)
            .font(.nod(size: 13))
            .lineSpacing(4)
            .foregroundStyle(NodStyle.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
      }
      .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: 16))
      .frame(maxHeight: .infinity, alignment: .top)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .fill(NodTokens.Palette.surfaceRaised)
      )
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.card)
          .stroke(
            engine == value ? NodStyle.action : NodTokens.Palette.lineStrong,
            lineWidth: engine == value ? 2 : 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(engine == value ? .isSelected : [])
  }

  private var later: some View {
    Button("Do this later", action: onLater).buttonStyle(NodButtonStyle(weight: .plain))
  }

  // MARK: Anthropic

  private var anthropic: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("API key").font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
      HStack(spacing: 8) {
        SecureField("sk-ant-…", text: $model.apiKeyDraft)
          .textFieldStyle(.plain)
          .font(.nod(size: 14, design: .monospaced))
          .foregroundStyle(NodStyle.ink)
          .focused($isKeyFocused)
          .onSubmit(check)
          .padding(.horizontal, 12)
          .frame(minHeight: 36)
          .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceRaised))
          .overlay(
            RoundedRectangle(cornerRadius: 8)
              .stroke(
                isKeyFocused ? NodStyle.action : NodTokens.Palette.lineStrong,
                lineWidth: isKeyFocused ? 2 : 1))
        Button(model.isCheckingKey ? "Checking" : "Check and save", action: check)
          .buttonStyle(NodButtonStyle(weight: .primary))
          .disabled(model.isCheckingKey)
      }
      HStack(spacing: 7) {
        Image(systemName: model.apiKeyError == nil ? "lock" : "exclamationmark.triangle")
          .font(.nod(size: 12))
        Text(
          model.apiKeyError
            ?? "Kept in the Keychain on this Mac. GraphCode never sends it anywhere but Anthropic."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      .font(.nod(size: 13))
      .foregroundStyle(model.apiKeyError == nil ? NodStyle.secondary : NodStyle.failed)
      later.padding(.leading, -12).padding(.top, 4)
    }
    .onAppear { isKeyFocused = true }
  }

  private func check() {
    Task {
      if await model.checkAndSaveAPIKey() { finish() }
    }
  }

  // MARK: Installed programs

  private var program: some View {
    NodProgramSignIn(model: model, engine: engine, onUse: finish) { later }
      .id(engine)
  }

  // MARK: Copilot

  @ViewBuilder
  private var copilot: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(spacing: 8) {
        if model.isSignedIn(.copilotSDK) {
          Button("Use GitHub Copilot", action: finish)
            .buttonStyle(NodButtonStyle(weight: .primary))
        } else {
          Button("Sign in with GitHub") { model.startCopilotSignIn() }
            .buttonStyle(NodButtonStyle(weight: .primary))
            .disabled(!model.canStartDeviceFlow || model.copilotPhase == .requesting)
        }
        later
      }
      switch model.copilotPhase {
      case .waiting(let code): device(code)
      case .failed(let message):
        Text(message).font(.nod(size: 13)).foregroundStyle(NodStyle.failed)
          .fixedSize(horizontal: false, vertical: true)
      case .idle where !model.canStartDeviceFlow && !model.isSignedIn(.copilotSDK):
        Text(
          "This build cannot sign in to GitHub. Run “copilot login” in a terminal, then come back."
        )
        .font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
      default: EmptyView()
      }
    }
  }

  private func device(_ code: CopilotDeviceFlow.DeviceCode) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      Text("GitHub asks for this code").font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
      HStack(spacing: 14) {
        Text(code.userCode)
          .font(.nod(size: 24, design: .monospaced))
          .foregroundStyle(NodStyle.ink)
          .textSelection(.enabled)
        Button("Copy code") { model.copyToPasteboard(code.userCode) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
        Text("Enter it at github.com/login/device. This screen closes when GitHub answers.")
          .font(.nod(size: 13))
          .foregroundStyle(NodStyle.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
