import GraphcodeKit
import SwiftUI

/// Puts what the person wrote at the right, as wide as its words, and never so wide that it
/// reaches the edge where Nod's answers begin.
struct NodOwnSide: ViewModifier {
  let isNarrow: Bool

  static func gap(isNarrow: Bool) -> CGFloat { isNarrow ? 24 : 48 }

  func body(content: Content) -> some View {
    content
      .padding(.leading, Self.gap(isNarrow: isNarrow))
      .frame(maxWidth: .infinity, alignment: .trailing)
  }
}

extension View {
  func nodOwnSide(isNarrow: Bool) -> some View { modifier(NodOwnSide(isNarrow: isNarrow)) }
}

/// A person's message: a bubble at the right, set like the answer under it.
struct NodPromptBand: View {
  static let foldAbove = 12
  /// Kept free under the message for the buttons of the answer.
  static let barHeight: CGFloat = 34
  /// Between the message's own buttons and the bubble under them.
  static let barInset: CGFloat = 6

  let message: NodEvent.UserMessage
  let origin: NodTurnOrigin
  let text: NodMarkdown
  @Binding var isOpen: Bool
  var isActive = false
  var hint: String?
  var version: NodVersion?
  var onVersion: (Int) -> Void = { _ in }

  @State private var height: CGFloat = 0

  @Environment(\.nodMarkdownStyle) private var style

  private var foldedHeight: CGFloat { style.body.lineHeight * CGFloat(Self.foldAbove) }
  private var isLong: Bool { height > foldedHeight + style.body.lineHeight }
  private var isFromLoop: Bool { origin == .handoff || origin == .mail }
  private var sender: String {
    origin == .handoff ? "Handed to this loop" : "Message from another loop"
  }

  var body: some View {
    if isFromLoop {
      bubble.frame(maxWidth: .infinity, alignment: .leading)
    } else {
      VStack(alignment: .trailing, spacing: 0) {
        bubble
        if let version { NodVersionSteps(version: version, onStep: onVersion) }
      }
      .nodOwnSide(isNarrow: style.isNarrow)
    }
  }

  private var bubble: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let hint = isFromLoop ? sender : hint {
        Text(hint)
          .font(NodTokens.Typography.hint.scaledFont)
          .foregroundStyle(NodStyle.muted)
      }
      NodMarkdownView(markdown: text, hugs: true)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          height = $0
        }
        .frame(maxHeight: isLong && !isOpen ? foldedHeight : nil, alignment: .top)
        .clipped()
      if isLong {
        Button(isOpen ? "Show less" : "Show all") { isOpen.toggle() }
          .buttonStyle(NodLinkButtonStyle())
      }
      if !message.attachments.isEmpty { NodSentAttachments(attachments: message.attachments) }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 11)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .fill(NodTokens.Palette.surfaceRaised)
    )
    .overlay {
      if isActive {
        RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
          .stroke(NodStyle.focus, lineWidth: 2)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(isFromLoop ? "Message from a loop" : "You said")
  }
}

/// `‹ Version 1 of 2 ›` under a message that was sent more than once.
struct NodVersionSteps: View {
  let version: NodVersion
  let onStep: (Int) -> Void

  var body: some View {
    HStack(spacing: 2) {
      step("chevron.left", "Earlier version", -1, version.index > 0)
      Text("Version \(version.index + 1) of \(version.count)")
        .font(.nod(size: 13).monospacedDigit())
        .foregroundStyle(NodStyle.secondary)
      step("chevron.right", "Later version", 1, version.index < version.count - 1)
    }
    .padding(.top, 4)
  }

  private func step(_ symbol: String, _ name: String, _ by: Int, _ isEnabled: Bool) -> some View {
    Button {
      onStep(by)
    } label: {
      Image(systemName: symbol)
        .font(.nod(size: 11, weight: .medium))
        .foregroundStyle(isEnabled ? NodStyle.secondary : NodStyle.hairline)
        .frame(width: 26, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .help(name)
    .accessibilityLabel(name)
  }
}

/// A sent message, open in its place to be changed.
struct NodPromptEditor: View {
  let edit: NodMessageEdit
  /// How many answers go when it is sent.
  let replaces: Int
  /// Messages that went to Nod in the same turn, and are taken back with it.
  var others = 0
  let onChange: (String) -> Void
  let onSend: () -> Void
  let onCancel: () -> Void

  @Environment(\.nodMarkdownStyle) private var style

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      NodComposerTextView(
        text: Binding(get: { edit.text }, set: onChange), placeholder: "Your message",
        focus: NodPaneFocus(isActive: true, request: 1), onReturn: onSend,
        onCommandReturn: onSend,
        onEscape: onCancel, onTab: { false }, style: style.body, maximumHeight: 320
      )
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityLabel("Change your message")
      if !edit.attachments.isEmpty { NodSentAttachments(attachments: edit.attachments) }
      NodCardFooter {
        Button(edit.isSending ? "Sending" : "Send again", action: onSend)
          .buttonStyle(NodButtonStyle(weight: .primary))
          .disabled(!edit.canSend)
        Button("Cancel", action: onCancel)
          .buttonStyle(NodButtonStyle(weight: .plain))
          .disabled(edit.isSending)
      } end: {
        Text(note).font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .fill(NodTokens.Palette.surfaceBox)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel).stroke(
        NodStyle.boxTyping, lineWidth: 1)
    )
    .nodOwnSide(isNarrow: style.isNarrow)
    // The ring is drawn half outside of the box.
    .padding(.vertical, 1)
    .accessibilityElement(children: .contain)
  }

  private var note: String {
    let answers = "Replaces \(replaces) answer\(replaces == 1 ? "" : "s"). "
    let messages =
      others == 1
      ? "Takes back 1 other message of this turn. "
      : "Takes back \(others) other messages of this turn. "
    return (replaces > 0 ? answers : "") + (others > 0 ? messages : "")
      + "File edits stay as they are."
  }
}
