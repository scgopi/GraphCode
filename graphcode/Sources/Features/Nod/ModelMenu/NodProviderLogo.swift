import GraphcodeKit
import SwiftUI

/// The provider's own mark. The same model with another mark is another bill, so it is never
/// left out.
struct NodProviderLogo: View {
  let engine: NodEngine
  var size: CGFloat = 16

  var body: some View {
    Image(engine.logo)
      .resizable()
      .scaledToFit()
      .foregroundStyle(NodStyle.ink)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

extension NodEngine {
  var logo: String { "Logo-\(rawValue)" }

  /// The name on a tab.
  var tabName: String { self == .copilotSDK ? "Copilot" : title }
}
