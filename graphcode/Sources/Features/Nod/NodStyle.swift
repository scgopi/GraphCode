import SwiftUI

/// Names the chat's older views still use, each pointing at the design's own value.
enum NodStyle {
  static let paneBackground = NodTokens.Palette.surfaceGround
  static let cardBackground = NodTokens.Palette.surfaceRaised
  static let composerBackground = NodTokens.Palette.surfaceRaised
  static let bubble = NodTokens.Palette.surfaceRaised
  static let hairline = NodTokens.Palette.lineQuiet

  static let ink = NodTokens.Palette.textStrong
  static let body = NodTokens.Palette.textBody
  static let secondary = NodTokens.Palette.textSecondary
  static let muted = NodTokens.Palette.textQuiet

  static let action = NodTokens.Palette.actionFill
  static let actionInk = NodTokens.Palette.textLink
  static let attention = NodTokens.Palette.attentionFill
  static let attentionInk = NodTokens.Palette.textNeedsYou
  static let met = NodTokens.Palette.textAdded
  static let failed = NodTokens.Palette.textRemoved
  static let added = NodTokens.Palette.textAdded
  static let removed = NodTokens.Palette.textRemoved

  static let columnWidth = NodTokens.Width.block
  @MainActor static var mono: Font { .nod(size: 12, design: .monospaced) }
}

/// The design's three button weights: filled blue for the one thing to do, a quiet
/// filled one beside it, and bare text for the way out.
struct NodButtonStyle: ButtonStyle {
  enum Weight { case primary, secondary, plain }
  var weight: Weight = .secondary

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 13, weight: weight == .primary ? .semibold : .regular))
      .foregroundStyle(foreground)
      .padding(.horizontal, 12)
      .frame(minHeight: 28)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .fill(background.opacity(configuration.isPressed ? 0.7 : 1))
      )
      .contentShape(Rectangle())
  }

  private var foreground: Color {
    switch weight {
    case .primary: return NodTokens.Palette.actionOnFill
    case .secondary: return NodStyle.ink
    case .plain: return NodStyle.secondary
    }
  }

  private var background: Color {
    switch weight {
    case .primary: return NodStyle.action
    case .secondary: return NodTokens.Palette.surfaceControl
    case .plain: return .clear
    }
  }
}

/// A link-weight action in blue ink, as the goal check's "Mark done anyway".
struct NodLinkButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 13))
      .foregroundStyle(NodStyle.actionInk.opacity(configuration.isPressed ? 0.6 : 1))
      .contentShape(Rectangle())
  }
}

/// The small rounded chips under the composer and on attachments.
struct NodChip<Label: View>: View {
  @ViewBuilder var label: Label

  var body: some View {
    label
      .font(.nod(size: 12))
      .foregroundStyle(NodStyle.secondary)
      .padding(.horizontal, 7)
      .padding(.vertical, 2)
      .background(RoundedRectangle(cornerRadius: 5).fill(NodTokens.Palette.surfaceMenu))
  }
}

/// A blue tint with blue words: the answer's one offer, quieter than a filled button.
struct NodTintedButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 13, weight: .semibold))
      .foregroundStyle(NodStyle.actionInk)
      .padding(.horizontal, 12)
      .frame(minHeight: 30)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(NodTokens.Palette.surfaceTinted.opacity(configuration.isPressed ? 0.7 : 1))
      )
      .contentShape(Rectangle())
  }
}
