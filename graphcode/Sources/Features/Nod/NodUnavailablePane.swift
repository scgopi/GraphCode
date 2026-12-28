import GraphcodeKit
import SwiftUI

/// Where the chat would be, for a loop whose project Nod cannot run in.
struct NodUnavailablePane: View {
  let refusal: NodAvailability.Refusal

  var body: some View {
    VStack(spacing: 10) {
      Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
        .font(.system(size: 26))
        .foregroundStyle(.white.opacity(0.35))
      Text(refusal.sentence)
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.white.opacity(0.85))
      Text("This loop cannot start. To do its work here, make a new loop with another agent.")
        .font(.system(size: 12))
        .foregroundStyle(.white.opacity(0.6))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.canvasTone)
    .accessibilityElement(children: .combine)
  }
}
