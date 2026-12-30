import SwiftUI

/// Names the chat's older views still use, each pointing at the design's own value.
enum NodStyle {
  static let paneBackground = NodTokens.Palette.surfaceGround
  static let cardBackground = NodTokens.Palette.surfaceRaised
  static let composerBackground = NodTokens.Palette.surfaceBox
  static let bubble = NodTokens.Palette.surfaceRaised
  static let hairline = NodTokens.Palette.lineQuiet

  static let ink = NodTokens.Palette.textStrong
  static let body = NodTokens.Palette.textBody
  static let secondary = NodTokens.Palette.textSecondary
  static let muted = NodTokens.Palette.textQuiet

  static let action = NodTokens.Palette.actionFill
  static let actionInk = NodTokens.Palette.textLink
  static let typing = NodTokens.Palette.lineTyping
  static let boxTyping = NodTokens.Palette.lineBoxTyping
  static let focus = NodTokens.Palette.focusRing
  static let attention = NodTokens.Palette.attentionFill
  static let attentionInk = NodTokens.Palette.textNeedsYou
  static let met = NodTokens.Palette.textAdded
  static let failed = NodTokens.Palette.textRemoved
  static let added = NodTokens.Palette.textAdded
  static let removed = NodTokens.Palette.textRemoved

  static let columnWidth = NodTokens.Width.block
  /// A button's words grow with the text size, so the button does too. It never gets smaller.
  @MainActor static var buttonHeight: CGFloat {
    NodTokens.Width.button * max(NodTextSize.shared.scale, 1)
  }
  @MainActor static var mono: Font { .nod(size: 12, design: .monospaced) }
}

/// The design's three button weights: filled light for the one thing to do, a quiet
/// filled one beside it, and bare text for the way out.
struct NodButtonStyle: ButtonStyle {
  enum Weight {
    case primary, secondary, plain

    var font: Font.Weight {
      switch self {
      case .primary: return .semibold
      case .secondary: return .medium
      case .plain: return .regular
      }
    }
  }
  var weight: Weight = .secondary

  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 12.5, weight: weight.font))
      .foregroundStyle(foreground)
      .padding(.horizontal, weight == .plain ? 8 : 11)
      .frame(minHeight: NodStyle.buttonHeight)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(background.opacity(configuration.isPressed ? 0.7 : 1))
      )
      .contentShape(Rectangle())
  }

  private var foreground: Color {
    guard isEnabled else { return NodStyle.muted }
    switch weight {
    case .primary: return NodTokens.Palette.actionOnFill
    case .secondary: return NodStyle.ink
    case .plain: return NodStyle.secondary
    }
  }

  private var background: Color {
    switch weight {
    case .primary where !isEnabled: return NodTokens.Palette.surfaceControl
    case .primary: return NodStyle.action
    case .secondary: return NodTokens.Palette.surfaceControl
    case .plain: return .clear
    }
  }
}

/// An action in bare words, as the goal check's "Mark done anyway".
struct NodLinkButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 12.5, weight: .medium))
      .foregroundStyle(NodStyle.actionInk.opacity(configuration.isPressed ? 0.6 : 1))
      .contentShape(Rectangle())
      .modifier(NodBareWords())
  }
}

/// Bare words look like text, so a line shows under the pointer or with the keyboard that they act.
struct NodBareWords: ViewModifier {
  @State private var isHovering = false
  @Environment(\.isFocused) private var isFocused
  @Environment(\.isEnabled) private var isEnabled

  func body(content: Content) -> some View {
    content
      .underline(isEnabled && (isHovering || isFocused))
      .onHover { isHovering = $0 }
  }
}

extension View {
  /// A tick box without the system's color.
  func nodCheckbox() -> some View { toggleStyle(.checkbox).tint(NodStyle.focus) }
}

/// Marks a part of a picture or a page. Dark beside light, as what is under it can be either.
struct NodPickFrame: View {
  let radius: CGFloat

  var body: some View {
    RoundedRectangle(cornerRadius: radius)
      .stroke(NodStyle.paneBackground, lineWidth: 4)
      .overlay(RoundedRectangle(cornerRadius: radius).stroke(NodStyle.action, lineWidth: 2))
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

/// A tint under strong words: the answer's one offer, quieter than a filled button.
struct NodTintedButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.nod(size: 12.5, weight: .semibold))
      .foregroundStyle(NodStyle.actionInk)
      .padding(.horizontal, 11)
      .frame(minHeight: NodStyle.buttonHeight)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(NodTokens.Palette.surfaceTinted.opacity(configuration.isPressed ? 0.7 : 1))
      )
      .contentShape(Rectangle())
  }
}
