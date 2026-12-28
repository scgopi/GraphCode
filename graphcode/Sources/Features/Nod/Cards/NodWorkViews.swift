import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// What Nod thought between two pieces of text.
struct NodThinking: Equatable, Identifiable {
  var id: String
  var text: String
  var seconds: TimeInterval

  /// Everything thought between two pieces of text, once it is worth a line.
  init?(_ thoughts: [NodTranscript.Thought]) {
    let finished = thoughts.filter { $0.seconds != nil }
    guard let first = finished.first else { return nil }
    id = "thought:\(first.id)"
    text = finished.map(\.text).filter { !$0.allSatisfy(\.isWhitespace) }
      .joined(separator: "\n\n")
    seconds = finished.compactMap(\.seconds).reduce(0, +)
    guard !text.isEmpty || seconds >= 1 else { return nil }
  }
}

/// Smaller and dimmer than an answer, so nobody takes one for the other.
struct NodThinkingView: View {
  let thinking: NodThinking
  let isOpen: Bool
  let onToggle: () -> Void

  private var title: String {
    let seconds = Int(thinking.seconds.rounded())
    return seconds < 1 ? "Thought" : "Thought for \(NodChatPresentation.elapsed(seconds: seconds))"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if thinking.text.isEmpty {
        NodFoldLine(text: title).padding(.leading, 18)
      } else {
        NodFoldLine(text: title, isOpen: isOpen, onToggle: onToggle)
        if isOpen {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
              Text(paragraph)
            }
          }
          .font(.nod(size: 14))
          .lineSpacing(4)
          .foregroundStyle(NodStyle.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 680, alignment: .leading)
          .padding(.leading, 20)
          .padding(.top, 4)
          .padding(.bottom, 4)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var paragraphs: [AttributedString] {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return thinking.text.components(separatedBy: "\n\n")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .map { text in
        var words =
          (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        words.link = nil
        return words
      }
  }
}

/// A quiet line that opens, or one that only says something.
struct NodFoldLine: View {
  let text: String
  var isOpen = false
  var onToggle: (() -> Void)?

  @State private var isHovering = false

  var body: some View {
    if let onToggle {
      Button(action: onToggle) {
        HStack(spacing: 8) {
          NodChevron(isOpen: isOpen)
          words
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { isHovering = $0 }
      .accessibilityValue(isOpen ? "Opened" : "Folded")
    } else {
      words
    }
  }

  private var words: some View {
    Text(text)
      .font(NodTokens.Typography.activity.scaledFont)
      .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
      .lineLimit(1)
      .frame(minHeight: 22)
  }
}

/// Nod's own list of what is left. It stays where it was written, and changes there.
struct NodChecklistView: View {
  let list: NodEvent.Checklist
  /// The turn is over: one line, that opens.
  let isFinished: Bool
  let isOpen: Bool
  let onToggle: () -> Void

  private var done: Int { list.items.count { $0.status == .done } }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if isFinished {
        NodFoldLine(
          text: "Finished \(done) of \(list.items.count) step\(list.items.count == 1 ? "" : "s")",
          isOpen: isOpen, onToggle: onToggle)
      } else {
        Text("\(done) of \(list.items.count) done")
          .font(.nod(size: 13))
          .foregroundStyle(NodStyle.secondary)
          .padding(.bottom, 6)
      }
      if isOpen || !isFinished {
        ForEach(list.items, id: \.id) { row($0) }.padding(.leading, isFinished ? 18 : 0)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Steps")
  }

  private func row(_ item: NodChecklistItem) -> some View {
    let isCurrent = item.status == .current && !isFinished
    return HStack(alignment: .firstTextBaseline, spacing: 10) {
      mark(item.status)
      Text(item.text)
        .font(.nod(size: 15, weight: isCurrent ? .semibold : .regular))
        .foregroundStyle(
          isCurrent ? NodStyle.ink : item.status == .done ? NodStyle.muted : NodStyle.body
        )
        .fixedSize(horizontal: false, vertical: true)
      if isCurrent {
        Text("in progress").font(.nod(size: 13)).foregroundStyle(NodStyle.muted)
      }
      Spacer(minLength: 0)
    }
    .frame(minHeight: 26)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder
  private func mark(_ status: NodChecklistItem.Status) -> some View {
    Group {
      switch status {
      case .done:
        Image(systemName: "checkmark").font(.nod(size: 11, weight: .semibold))
          .foregroundStyle(NodStyle.secondary)
          .accessibilityLabel("Done")
      case .current where !isFinished:
        Circle().fill(NodStyle.ink).frame(width: 6, height: 6)
          .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
          .accessibilityHidden(true)
      default:
        Circle().strokeBorder(NodStyle.muted, lineWidth: 1.5).frame(width: 10, height: 10)
          .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
          .accessibilityLabel("Not done")
      }
    }
    .frame(width: 16)
  }
}

/// Agents Nod started and waits for: a row each, with what it is doing now.
struct NodHelpersView: View {
  let group: NodTranscript.HelperGroup
  let opened: Set<String>
  let onToggle: (String) -> Void
  let onStop: (() -> Void)?
  /// Shows what a helper wrote in the panel beside the chat.
  var onOpenBeside: ((NodTranscript.Helper) -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(.nod(size: 14))
        .foregroundStyle(NodStyle.body)
        .frame(minHeight: 22)
        .padding(.bottom, 2)
      ForEach(group.helpers) { helper in
        row(helper)
        Rectangle().fill(NodStyle.hairline).frame(height: 1)
      }
      if let onStop, group.isWorking {
        NodToolButton(title: "Stop all helpers", symbol: "xmark", action: onStop)
          .padding(.leading, -6)
          .padding(.top, 8)
      }
    }
    .frame(maxWidth: NodTokens.Width.paragraph, alignment: .leading)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Helpers")
  }

  private var title: String {
    let working = group.helpers.count { $0.status == .running }
    let stopped = group.helpers.count { $0.status == .stopped || $0.status == .failed }
    let finished = group.helpers.count - working - stopped
    func count(_ number: Int) -> String { "\(number) helper\(number == 1 ? "" : "s")" }
    var parts: [String] = []
    if working > 0 { parts.append("working") }
    if finished > 0 { parts.append("finished") }
    if stopped > 0 { parts.append("did not finish") }
    let counts = [working, finished, stopped].filter { $0 > 0 }
    let words = zip(counts, parts).enumerated().map { index, part in
      (index == 0 ? count(part.0) : "\(part.0)") + " " + part.1
    }
    return words.joined(separator: ", ")
  }

  private func row(_ helper: NodTranscript.Helper) -> some View {
    let isOpen = opened.contains(helper.id)
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        mark(helper.status)
        Text(helper.title)
          .font(.nod(size: 14, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .layoutPriority(1)
        Text(line(helper))
          .font(.nod(size: 13))
          .foregroundStyle(helper.status == .failed ? NodStyle.failed : NodStyle.secondary)
        Spacer(minLength: 0)
        time(helper)
        if !helper.texts.isEmpty {
          NodCardLink(title: isOpen ? "Close" : "Open") {
            if let onOpenBeside, !isOpen { onOpenBeside(helper) } else { onToggle(helper.id) }
          }
          .accessibilityLabel("\(isOpen ? "Close" : "Open") \(helper.title)")
        }
      }
      .lineLimit(1)
      .frame(minHeight: 24)
      if isOpen {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(Array(helper.texts.enumerated()), id: \.offset) { _, text in
            NodMarkdownView(
              markdown: NodMarkdown(
                text, style: NodMarkdownStyle(isNarrow: true, scale: NodTextSize.shared.scale)))
          }
        }
        .padding(.leading, 26)
        .padding(.top, 10)
      }
    }
    .padding(.vertical, 6)
  }

  private func line(_ helper: NodTranscript.Helper) -> String {
    switch helper.status {
    case .running: return helper.line ?? ""
    case .done: return helper.line ?? ""
    case .failed: return "Failed"
    case .stopped: return "Stopped"
    }
  }

  @ViewBuilder
  private func mark(_ status: NodHelperStatus) -> some View {
    Group {
      switch status {
      case .running: NodWorkingDot()
      case .done: Image(systemName: "checkmark")
      case .failed: Image(systemName: "xmark").foregroundStyle(NodStyle.failed)
      case .stopped: RoundedRectangle(cornerRadius: 2).frame(width: 8, height: 8)
      }
    }
    .font(.nod(size: 11, weight: .semibold))
    .foregroundStyle(NodStyle.secondary)
    .frame(width: 16)
    .accessibilityHidden(true)
  }

  private func time(_ helper: NodTranscript.Helper) -> some View {
    TimelineView(.periodic(from: helper.startedAt, by: helper.seconds == nil ? 1 : 3600)) {
      let seconds = helper.seconds ?? $0.date.timeIntervalSince(helper.startedAt)
      if (0..<86_400).contains(seconds) {
        Text(NodChatPresentation.elapsed(seconds: Int(seconds)))
      }
    }
    .font(.nod(size: 13).monospacedDigit())
    .foregroundStyle(NodStyle.muted)
  }
}
