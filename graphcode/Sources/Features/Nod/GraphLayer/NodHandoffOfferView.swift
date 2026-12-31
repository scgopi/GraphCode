import GraphcodeKit
import SwiftUI

/// Shown once, after the goal is met. Nothing is sent until the person chooses, and the
/// note can be read and changed first.
struct NodHandoffOfferView: View {
  let offer: NodHandoffOffer
  let onHandOff: (String) -> Void
  let onDismiss: () -> Void

  @State private var isEditing = false
  @State private var brief = ""

  var body: some View {
    NodCard {
      NodNeedsYou()
      Text("Hand this on to \(targetNames)?")
        .font(NodTokens.Typography.cardQuestion.scaledFont)
        .foregroundStyle(NodStyle.ink)
        .padding(.top, 4)
      if isEditing {
        NodNoteEditor(text: $brief).padding(.top, 8)
      } else {
        Text("“\(offer.suggestedBrief)”")
          .font(NodTokens.Typography.cardText.scaledFont)
          .lineSpacing(NodTokens.Typography.cardText.scaledLineSpacing)
          .foregroundStyle(NodStyle.body)
          .lineLimit(8)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 5)
      }
      HStack(spacing: 8) {
        Button("Hand off") { onHandOff(isEditing ? brief : offer.suggestedBrief) }
          .buttonStyle(NodButtonStyle(weight: .primary))
          .disabled(isEditing && brief.allSatisfy(\.isWhitespace))
        if isEditing {
          Button("Cancel") { isEditing = false }.buttonStyle(NodButtonStyle(weight: .plain))
        } else {
          Button("Edit the note") {
            brief = offer.suggestedBrief
            isEditing = true
          }
          .buttonStyle(NodButtonStyle(weight: .secondary))
          Button("Not now", action: onDismiss).buttonStyle(NodButtonStyle(weight: .plain))
        }
      }
      .padding(.top, 11)
    }
  }

  private var targetNames: String {
    ListFormatter.localizedString(byJoining: offer.targets.map(\.title))
  }
}

struct NodHandedOn: Equatable {
  var targets: [String]
  var at: Date
}

struct NodHandedOnLine: View {
  let handedOn: NodHandedOn

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.right").font(.nod(size: 10, weight: .semibold))
      Text(
        "Handed on to \(ListFormatter.localizedString(byJoining: handedOn.targets)), "
          + NodMoment.time(handedOn.at))
    }
    .font(.nod(size: 13))
    .foregroundStyle(NodStyle.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A few lines to write or change, inside a card.
struct NodNoteEditor: View {
  @Binding var text: String

  @FocusState private var isFocused: Bool

  var body: some View {
    TextEditor(text: $text)
      .font(NodTokens.Typography.cardText.scaledFont)
      .foregroundStyle(NodStyle.ink)
      .scrollContentBackground(.hidden)
      .frame(minHeight: 64, maxHeight: 200)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.horizontal, 7)
      .padding(.vertical, 8)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceGround))
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .stroke(
            isFocused ? NodStyle.typing : NodTokens.Palette.lineStrong, lineWidth: 1)
      )
      .focused($isFocused)
      .onAppear { isFocused = true }
  }
}
