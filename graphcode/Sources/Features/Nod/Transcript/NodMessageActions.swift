import AppKit
import GraphcodeKit
import SwiftUI

/// Everything one message offers: its time, a few icons, and the rest behind the dots.
struct NodMessageBar<Icons: View, More: View>: View {
  let time: String
  @ViewBuilder let icons: Icons
  @ViewBuilder let more: More

  var body: some View {
    HStack(spacing: 2) {
      if !time.isEmpty {
        Text(time)
          .font(.nod(size: 12))
          .foregroundStyle(NodStyle.muted)
          .padding(.leading, 7)
          .padding(.trailing, 4)
      }
      icons
      Menu {
        more
      } label: {
        NodIconLabel(symbol: "ellipsis")
      }
      .nodPlainMenu()
      .help("More")
      .accessibilityLabel("More")
    }
    .lineLimit(1)
    .fixedSize()
    .padding(2)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceMenu))
    .overlay(RoundedRectangle(cornerRadius: 8).stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Message actions")
  }
}

/// What a person's message offers.
struct NodPromptActions: View {
  let sentAt: Date
  let markdown: NodMarkdown
  let source: String
  let link: String
  @Binding var isForking: Bool
  /// `nil` where the engine cannot go back to this message.
  var onEdit: (() -> Void)?
  var onFork: (() -> Void)?

  var body: some View {
    NodMessageBar(time: NodMoment.short(sentAt)) {
      if let onEdit { NodIconButton(name: "Edit", symbol: "pencil", action: onEdit) }
      NodCopyMessageButton(markdown: { markdown }, source: source)
    } more: {
      NodCopyMenu(markdown: { markdown }, source: source, link: link)
      if let onFork {
        Divider()
        Button("Fork into a new loop", action: onFork)
      }
    }
    .modifier(NodForkPopover(isForking: $isForking, onFork: onFork))
  }
}

/// What `/fork` asks, on the message it forks from.
struct NodForkPopover: ViewModifier {
  @Binding var isForking: Bool
  let onFork: (() -> Void)?
  /// Only where the side chat knows what the fork would: at the end of the chat.
  var onAskOnSide: (() -> Void)?

  func body(content: Content) -> some View {
    content.popover(isPresented: $isForking, arrowEdge: .bottom) {
      VStack(spacing: 0) {
        if let onFork {
          NodMenuRow(
            symbol: "arrow.triangle.branch",
            title: Text("Fork into a new loop beside this one"), action: onFork)
        }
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
struct NodCopyMessageButton: View {
  let markdown: () -> NodMarkdown
  let source: String

  var body: some View {
    NodCopyIcon { NodClipboard.copy(source, rich: markdown().plainRichText) }
  }
}

struct NodCopyMenu: View {
  let markdown: () -> NodMarkdown
  let source: String
  let link: String

  var body: some View {
    Button("Copy as Markdown") { NodClipboard.copy(source) }
    Button("Copy as plain text") { NodClipboard.copy(markdown().plainRichText.string) }
    Button("Copy link to this message") { NodClipboard.copy(link) }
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

/// What an answer offers, for all of it: a table in it has its commands here as well.
struct NodAnswerActions: View {
  let answer: NodAnswer
  let isSideChat: Bool
  let link: String
  @Binding var isForking: Bool
  let markdown: () -> NodMarkdown
  let tableState: (String) -> Binding<NodTableState>
  let onAddToMain: () -> Void
  let onAskOnSide: () -> Void
  let onFork: () -> Void

  private var canFork: Bool { answer.canFork && !isSideChat }

  var body: some View {
    NodMessageBar(time: answer.when) {
      NodCopyMessageButton(markdown: markdown, source: answer.message.text)
      if isSideChat {
        NodIconButton(
          name: "Add to main chat", symbol: "arrow.right",
          help: "Put this answer into the main message box as a quote. It does not send.",
          action: onAddToMain)
      } else {
        NodIconButton(name: "Ask on the side", symbol: "bubble.left", action: onAskOnSide)
      }
    } more: {
      NodCopyMenu(markdown: markdown, source: answer.message.text, link: link)
      if !answer.tables.isEmpty {
        Divider()
        ForEach(answer.tables) { placed in
          Menu(answer.tables.count == 1 ? "Table" : "Table: \(placed.table.name)") {
            NodTableCommands(table: placed.table, state: tableState(placed.id))
          }
        }
      }
      Divider()
      if isSideChat {
        Button("Add to main chat", action: onAddToMain)
      } else {
        Button("Ask on the side", action: onAskOnSide)
      }
      if canFork { Button("Fork into a new loop", action: onFork) }
    }
    .modifier(
      NodForkPopover(
        isForking: $isForking, onFork: canFork ? onFork : nil,
        onAskOnSide: answer.isNewest && !isSideChat ? onAskOnSide : nil))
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
