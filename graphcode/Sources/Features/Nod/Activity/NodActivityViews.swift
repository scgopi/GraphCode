import AppKit
import SwiftUI

/// All the steps between two pieces of text, in one line that opens. While Nod works the same
/// line says what it does.
struct NodActivityLine: View {
  let activity: NodActivity
  let isOpen: Bool
  let onToggle: () -> Void
  var onStop: ((String) -> Void)?

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: NodTokens.Space.s) {
      if activity.canOpen {
        Button(action: onToggle) { line }
          .buttonStyle(.plain)
          .onHover { isHovering = $0 }
          .accessibilityValue(isOpen ? "Opened" : "Folded")
      } else {
        line
      }
      if let onStop, let call = activity.now?.call, let startedAt = call.startedAt {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
          if context.date.timeIntervalSince(startedAt) >= Double(NodStatusLine.stopAfter) {
            Button("Stop") { onStop(call.call.callID) }
              .buttonStyle(NodLinkButtonStyle())
              .fixedSize()
              .help("Stops this command. Nod goes on without it.")
              .accessibilityLabel("Stop this command")
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var line: some View {
    HStack(spacing: NodTokens.Space.s) {
      ZStack {
        if activity.now?.since != nil {
          NodWorkingDot()
        } else if activity.now == nil, activity.canOpen {
          NodChevron(isOpen: isOpen)
        }
      }
      .frame(width: 10)
      words.lineLimit(1).truncationMode(.middle).monospacedDigit()
      if let now = activity.now {
        if let since = now.since { NodRunningTime(since: since) }
        if activity.canOpen { NodChevron(isOpen: isOpen) }
      }
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
    .frame(minHeight: 22)
    .contentShape(Rectangle())
  }

  private var words: Text {
    if let now = activity.now { return Text(now.text) }
    var words = AttributedString()
    for (index, part) in activity.parts.enumerated() {
      if index > 0 { words += AttributedString(", ") }
      var text = AttributedString(part.text)
      if part.isFailure { text.foregroundColor = NodStyle.failed }
      words += text
    }
    return Text(words)
  }
}

/// Counts up, a second at a time.
struct NodRunningTime: View {
  let since: Date

  var body: some View {
    TimelineView(.periodic(from: since, by: 1)) { context in
      let seconds = Int(context.date.timeIntervalSince(since))
      if since > .distantPast, (0..<86_400).contains(seconds) {
        Text(NodChatPresentation.elapsed(seconds: seconds))
          .monospacedDigit()
          .foregroundStyle(NodStyle.muted)
          .fixedSize()
      }
    }
  }
}

struct NodChevron: View {
  let isOpen: Bool

  var body: some View {
    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
      .font(.nod(size: 9, weight: .medium))
      .foregroundStyle(NodStyle.muted)
      .frame(width: 10)
      .accessibilityHidden(true)
  }
}

/// A command or its output: it keeps its line breaks and can be selected.
struct NodOutputText: View {
  let text: NSAttributedString
  var maximumHeight: CGFloat?

  var body: some View {
    if let maximumHeight {
      ScrollView { prose }
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      prose
    }
  }

  private var prose: some View {
    NodProseView(text: text)
      .padding(.horizontal, NodTokens.Space.m)
      .padding(.vertical, NodTokens.Space.s)
  }

  static func plain(_ text: String, _ style: NodMarkdownStyle) -> NSAttributedString {
    NSAttributedString(
      string: text, attributes: NodCodeBlock.attributes(style, colour: NodInk.body))
  }
}
