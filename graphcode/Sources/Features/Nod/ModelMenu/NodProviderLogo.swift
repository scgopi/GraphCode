import GraphcodeKit
import SwiftUI

/// The provider's own mark. The same model with another mark is another bill, so it is never
/// left out.
struct NodProviderLogo: View {
  let engine: NodEngine
  var size: CGFloat = 16

  var body: some View {
    (engine.logo.map { Image($0) } ?? Image(systemName: "terminal"))
      .resizable()
      .scaledToFit()
      .foregroundStyle(NodStyle.ink)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

extension NodEngine {
  /// OpenCode is not offered, so its mark does not ship.
  var logo: String? { self == .openCode ? nil : "Logo-\(rawValue)" }

  /// The name on a tab.
  var tabName: String { self == .copilotSDK ? "Copilot" : title }
}
