import GraphcodeKit
import SwiftUI

private struct NodIsOpenKey: EnvironmentKey {
  static var defaultValue: Binding<Bool> { .constant(false) }
}

extension EnvironmentValues {
  /// Whether a long message is shown whole. The list keeps it, as a row away from the screen is gone.
  var nodIsOpen: Binding<Bool> {
    get { self[NodIsOpenKey.self] }
    set { self[NodIsOpenKey.self] = newValue }
  }
}

/// A message from another loop, where it arrived, under its sender's name, so it is never
/// taken for the person's words or for Nod's. A reply Nod drafted waits below it.
struct NodInlineMailCard: View {
  let mail: NodInboundMail
  let draft: NodEvent.MailDraft?
  var receivedAt: Date?
  /// When the reply went out from here. The draft then folds to a line.
  var repliedAt: Date?
  let onSendReply: (NodEvent.MailDraft, String) -> Void
  let onAnswerMyself: (String) -> Void
  let onOpenTranscript: (UUID) -> Void

  private enum Composing: Equatable {
    case none
    case editingDraft
    case answeringMyself
  }

  /// A message with more lines than this shows the first `foldTo`.
  static let foldAbove = 10
  static let foldTo = 6

  @State private var composing = Composing.none
  @State private var text = ""
  @State private var height: CGFloat = 0

  @Environment(\.nodMarkdownStyle) private var chatStyle
  @Environment(\.nodMarks) private var marks
  @Environment(\.nodIsOpen) private var isOpen

  private var style: NodMarkdownStyle {
    var style = chatStyle
    style.isBoxed = true
    return style
  }

  /// Half a line is room for what a chip adds to its line.
  static func folds(height: CGFloat, line: CGFloat) -> Bool {
    height > line * (CGFloat(foldAbove) + 0.5)
  }

  private var isLong: Bool { Self.folds(height: height, line: style.body.lineHeight) }
  /// What a search found must be on screen.
  private var isFolded: Bool { isLong && !isOpen.wrappedValue && marks.current == nil }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if !mail.body.isEmpty {
        NodMarkdownView(markdown: NodMarkdown(mail.body, style: style, keepsLineBreaks: true))
          .fixedSize(horizontal: false, vertical: true)
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            height = $0
          }
          .frame(
            maxHeight: isFolded ? style.body.lineHeight * CGFloat(Self.foldTo) : nil,
            alignment: .top
          )
          .clipped()
          .padding(.top, 5)
        if isLong, marks.current == nil {
          Button(isOpen.wrappedValue ? "Show less" : "Show all") { isOpen.wrappedValue.toggle() }
            .buttonStyle(NodLinkButtonStyle())
            .padding(.top, 5)
        }
      }
      if mail.kind == .mail {
        reply
      } else if let sender = mail.sender {
        NodToolButton(title: "Open its transcript", symbol: "bubble.left") {
          onOpenTranscript(sender.id)
        }
        .padding(.leading, -6)
        .padding(.top, 8)
      }
    }
    .environment(\.nodMarkdownStyle, style)
    .padding(EdgeInsets(top: 11, leading: 14, bottom: 11, trailing: 14))
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.panel)
        .fill(NodTokens.Palette.surfaceRaised)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(mail.senderTitle) \(headline)")
  }

  private var headline: String {
    mail.kind == .handoff ? "handed work to this loop" : "sent a message"
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: mail.kind == .handoff ? "arrow.down.to.line" : "envelope")
        .foregroundStyle(NodStyle.secondary)
      Text(mail.senderTitle.isEmpty ? "Another loop" : mail.senderTitle)
        .fontWeight(.semibold).foregroundStyle(NodStyle.ink)
      Text(headline).foregroundStyle(NodStyle.secondary)
      Spacer(minLength: 8)
      if let receivedAt {
        Text(NodMoment.time(receivedAt)).font(.nod(size: 12)).foregroundStyle(NodStyle.muted)
      }
    }
    .font(.nod(size: 12.5))
    .lineLimit(1)
  }

  @ViewBuilder private var reply: some View {
    if let repliedAt {
      HStack(spacing: 8) {
        Image(systemName: "checkmark").font(.nod(size: 10, weight: .semibold))
        Text("Reply sent, \(NodMoment.time(repliedAt))")
      }
      .font(.nod(size: 13))
      .foregroundStyle(NodStyle.secondary)
      .padding(.top, 10)
    } else {
      switch composing {
      case .none:
        if let draft {
          drafted(draft)
        } else if mail.sender != nil {
          HStack(spacing: 8) {
            Button("Write a reply") { begin(.answeringMyself, with: "") }
              .buttonStyle(NodButtonStyle(weight: .secondary))
            Spacer()
            open
          }
          .padding(.top, 9)
        }
      case .editingDraft, .answeringMyself:
        NodNoteEditor(text: $text).padding(.top, 9)
        HStack(spacing: 8) {
          Button("Send reply", action: send)
            .buttonStyle(NodButtonStyle(weight: .primary))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(text.allSatisfy(\.isWhitespace))
          Button("Cancel") { composing = .none }.buttonStyle(NodButtonStyle(weight: .plain))
        }
        .padding(.top, 9)
      }
    }
  }

  private func drafted(_ draft: NodEvent.MailDraft) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      NodNeedsYou(text: "Nod drafted a reply").padding(.top, 9)
      NodMarkdownView(markdown: NodMarkdown(draft.text, style: style, keepsLineBreaks: true))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: NodTokens.Width.paragraph, alignment: .leading)
        .padding(.top, 4)
      HStack(spacing: 8) {
        Button("Send reply") { onSendReply(draft, draft.text) }
          .buttonStyle(NodButtonStyle(weight: .primary))
        Button("Edit") { begin(.editingDraft, with: draft.text) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
        Button("Write my own") { begin(.answeringMyself, with: "") }
          .buttonStyle(NodButtonStyle(weight: .plain))
        Spacer(minLength: 0)
        open
      }
      .padding(.top, 9)
    }
    .padding(.top, 9)
  }

  @ViewBuilder private var open: some View {
    if let sender = mail.sender {
      Button("Open \(mail.senderTitle)") { onOpenTranscript(sender.id) }
        .buttonStyle(NodLinkButtonStyle())
    }
  }

  private func begin(_ mode: Composing, with initial: String) {
    text = initial
    composing = mode
  }

  private func send() {
    let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !reply.isEmpty else { return }
    if composing == .editingDraft, let draft {
      onSendReply(draft, reply)
    } else {
      onAnswerMyself(reply)
    }
    composing = .none
  }
}
