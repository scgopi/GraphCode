import GraphcodeKit
import SwiftUI

/// What to do about a program the person installs and signs in to themselves. Nod only
/// says the command and looks again: it never handles that sign-in.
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
      if status == .notSignedIn {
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
        } else {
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
    .task {
      await model.checkPrograms(again: false)
      await model.checkPrograms()
    }
  }

  private func words(_ status: NodEngineOffer.Status) -> String {
    let name = engine.displayName
    switch status {
    case .signedIn:
      return "\(name) is installed and signed in. Nod asks you before it changes a file or runs "
        + "a command, whatever \(name)'s own settings allow."
    case .notSignedIn: return "\(name) is not signed in. Run this in a terminal, then check again."
    case .notInstalled: return "\(name) is not installed on this Mac."
    case .unusable(let problem): return problem
    case .tooOld(let version, let oldest):
      return "\(name) \(version) is too old for Nod. Update it to \(oldest) or later."
    case .tooNew(let version, let tested):
      return "\(name) \(version) is newer than \(tested), the last version Nod was tested with. An "
        + "update of GraphCode will bring it."
    case .loading: return "Looking for \(name) on this Mac."
    case .failed: return "Nod could not find out about \(name). Check again."
    }
  }
}
