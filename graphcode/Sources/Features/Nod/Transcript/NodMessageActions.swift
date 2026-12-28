import AppKit
import GraphcodeKit
import SwiftUI

/// Above a person's message: when it was sent, and what can be done with it.
struct NodPromptTools: View {
  let sentAt: Date
  let markdown: NodMarkdown
  let source: String
  let link: String
  @Binding var isForking: Bool
  /// `nil` where the engine cannot go back to this message.
  var onEdit: (() -> Void)?
  var onFork: (() -> Void)?

  var body: some View {
    HStack(spacing: 12) {
      Text("Sent \(NodMoment.dayAndTime(sentAt))")
        .font(.nod(size: 12))
        .foregroundStyle(NodStyle.muted)
      HStack(spacing: 2) {
        NodCopyAnswerButton(markdown: { markdown }, source: source, link: link)
        if let onEdit { NodToolButton(title: "Edit", symbol: "pencil", action: onEdit) }
        if let onFork {
          NodForkButton(title: "Fork from here", isForking: $isForking, onFork: onFork)
        }
      }
      .padding(3)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceMenu))
      .overlay(
        RoundedRectangle(cornerRadius: 8).stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
    }
    .lineLimit(1)
  }
}

struct NodForkButton: View {
  let title: String
  @Binding var isForking: Bool
  let onFork: () -> Void
  /// Only where the side chat knows what the fork would: at the end of the chat.
  var onAskOnSide: (() -> Void)?

  var body: some View {
    NodToolButton(title: title, symbol: "arrow.triangle.branch") { isForking = true }
      .popover(isPresented: $isForking, arrowEdge: .bottom) {
        VStack(spacing: 0) {
          NodMenuRow(
            symbol: "arrow.triangle.branch",
            title: Text("Fork into a new loop beside this one"), action: onFork)
          if let onAskOnSide {
            NodMenuRow(symbol: "bubble.left", title: Text("Fork into a side chat"), hint: "⌘D") {
              isForking = false
              onAskOnSide()
            }
          }
        }
        .padding(6)
        .frame(width: 334 * max(NodTextSize.shared.scale, 1))
        .background(NodTokens.Palette.surfaceMenu)
      }
  }
}

/// Copies Markdown and rich text together, so it pastes well into a document or an editor.
struct NodCopyAnswerButton: View {
  let markdown: () -> NodMarkdown
  let source: String
  let link: String

  @State private var isCopied = false

  var body: some View {
    NodToolButton(
      title: isCopied ? "Copied" : "Copy", symbol: isCopied ? "checkmark" : "doc.on.doc"
    ) {
      NodClipboard.copy(source, rich: markdown().plainRichText)
      isCopied = true
      Task {
        try? await Task.sleep(for: .seconds(1.5))
        isCopied = false
      }
    }
    .contextMenu {
      Button("Copy") { NodClipboard.copy(source, rich: markdown().plainRichText) }
      Button("Copy as Markdown") { NodClipboard.copy(source) }
        .keyboardShortcut("c", modifiers: [.command, .shift])
      Button("Copy as plain text") { NodClipboard.copy(markdown().plainRichText.string) }
      Button("Copy link to this message") { NodClipboard.copy(link) }
    }
    .accessibilityLabel("Copy")
  }
}

@MainActor
enum NodClipboard {
  static func copy(_ text: String, rich: NSAttributedString? = nil) {
    let board = NSPasteboard.general
    board.clearContents()
    if let rich,
      let data = rich.rtf(
        from: NSRange(location: 0, length: rich.length), documentAttributes: [:])
    {
      board.setData(data, forType: .rtf)
    }
    board.setString(text, forType: .string)
  }
}

extension NodMarkdown {
  /// The words with their weights and sizes, and without the chat's colours, which would
  /// be light text on somebody else's white page.
  var plainRichText: NSAttributedString {
    let all = NSMutableAttributedString()
    for block in blocks {
      if all.length > 0 { all.append(NSAttributedString(string: "\n\n")) }
      switch block.content {
      case .prose(let text): all.append(text)
      case .code(let code): all.append(code.text)
      case .table(let table): all.append(NSAttributedString(string: table.tabSeparated()))
      case .images(let images):
        all.append(
          NSAttributedString(
            string: images.map { $0.alt.isEmpty ? $0.name : $0.alt }.joined(separator: "\n")))
      case .rule: all.append(NSAttributedString(string: "———"))
      }
    }
    let whole = NSRange(location: 0, length: all.length)
    all.removeAttribute(.foregroundColor, range: whole)
    all.removeAttribute(.backgroundColor, range: whole)
    all.mutableString.replaceOccurrences(of: "\u{2028}", with: "\n", range: whole)
    return all
  }
}

/// Under an answer. Always there on the newest one, on hover for the others.
struct NodAnswerActions: View {
  let answer: NodAnswer
  let isShown: Bool
  let isSideChat: Bool
  let link: String
  @Binding var isForking: Bool
  let markdown: () -> NodMarkdown
  let onAddToMain: () -> Void
  let onAskOnSide: () -> Void
  let onFork: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      row(isShort: false)
      row(isShort: true)
    }
    .opacity(isShown || isForking ? 1 : 0)
    .frame(minHeight: 26)
  }

  private func row(isShort: Bool) -> some View {
    HStack(spacing: isShort ? 2 : 8) {
      if isSideChat {
        Button(action: onAddToMain) {
          HStack(spacing: 7) {
            Image(systemName: "arrow.right").font(.nod(size: 11))
            Text("Add to main chat")
          }
        }
        .buttonStyle(NodTintedButtonStyle())
        .help("Put this answer into the main message box as a quote. It does not send.")
        .padding(.leading, 6)
      }
      NodCopyAnswerButton(markdown: markdown, source: answer.message.text, link: link)
      if !isSideChat {
        if answer.canFork {
          NodForkButton(
            title: isShort ? "Fork" : "Fork from here", isForking: $isForking, onFork: onFork,
            onAskOnSide: answer.isNewest ? onAskOnSide : nil)
        }
        NodToolButton(
          title: isShort ? "Side chat" : "Ask on the side", symbol: "bubble.left",
          action: onAskOnSide)
      }
      Text(when).font(.nod(size: 12)).foregroundStyle(NodStyle.muted).padding(.leading, 6)
      Spacer(minLength: 0)
    }
    .lineLimit(1)
    .padding(.leading, -6)
  }

  private var when: String {
    guard let endedAt = answer.endedAt else { return "" }
    let took = NodChatPresentation.elapsed(seconds: Int(answer.seconds))
    return NodMoment.time(endedAt) + (answer.seconds >= 1 ? ", took \(took)" : "")
  }
}

/// A line across the chat with words in it.
struct NodWordsDivider: View {
  let text: String
  var isStrong = false
  var action: (title: String, run: () -> Void)?

  var body: some View {
    HStack(spacing: 12) {
      line
      Text(text)
        .fontWeight(isStrong ? .semibold : .regular)
        .foregroundStyle(isStrong ? NodStyle.ink : NodStyle.secondary)
        .fixedSize()
      if let action {
        Button(action.title, action: action.run).buttonStyle(NodLinkButtonStyle()).fixedSize()
      }
      line
    }
    .font(.nod(size: 13))
    .frame(minHeight: 22)
  }

  private var line: some View {
    Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
  }
}
