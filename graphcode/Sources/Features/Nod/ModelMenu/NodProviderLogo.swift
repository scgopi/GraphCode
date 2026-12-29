import GraphcodeKit
import SwiftUI

/// The provider's own mark. The same model with another mark is another bill, so it is never
/// left out. Every mark in Nod comes from here.
struct NodProviderLogo: View {
  enum Marks { case providers, letters }

  static let marks = Marks.providers

  let engine: NodEngine
  var size: CGFloat = 16
  var marks = Self.marks

  var body: some View {
    mark
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }

  @ViewBuilder
  private var mark: some View {
    if marks == .providers, let logo = engine.logo {
      Image(logo).resizable().scaledToFit().foregroundStyle(NodStyle.ink)
    } else {
      Text(engine.letters)
        .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
        .tracking(engine.letters.count > 1 ? -0.4 : 0)
        .fixedSize()
        .foregroundStyle(NodStyle.ink)
        .frame(width: size, height: size)
        .background(
          RoundedRectangle(cornerRadius: size * 0.27).fill(NodTokens.Palette.surfaceQuietHover))
    }
  }
}

extension NodEngine {
  /// OpenCode is not offered, so its mark does not ship.
  var logo: String? { self == .openCode ? nil : "Logo-\(rawValue)" }

  var letters: String {
    switch self {
    case .claudeAgentSDK: "C"
    case .copilotSDK: "Co"
    case .codex: "Cx"
    case .antigravity: "A"
    case .openCode: "O"
    }
  }

  /// The name on a tab.
  var tabName: String { self == .copilotSDK ? "Copilot" : title }
}
