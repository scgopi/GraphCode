import AppKit
import SwiftUI

/// All the steps between two pieces of text, in one line that opens.
struct NodActivityLine: View {
  let activity: NodActivity
  let isOpen: Bool
  let onToggle: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: onToggle) {
      HStack(spacing: 8) {
        NodChevron(isOpen: isOpen)
        Text(activity.line).lineLimit(1).monospacedDigit()
      }
      .font(NodTokens.Typography.activity.scaledFont)
      .foregroundStyle(isHovering ? NodStyle.ink : NodStyle.secondary)
      .frame(minHeight: 22)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
    .accessibilityValue(isOpen ? "Opened" : "Folded")
    .frame(maxWidth: .infinity, alignment: .leading)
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

/// One step: what was done, how it went, how long it took, and its output once opened.
struct NodStepRow: View {
  let step: NodStep
  let isOpen: Bool
  @Binding var showsAll: Bool
  let onToggle: () -> Void
  let onOpenInTerminal: (String) -> Void
  /// Set while the edits of this step can be taken back.
  var onUndo: (() -> Void)?

  @State private var isHovering = false

  @Environment(\.nodMarks) private var marks

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if canOpen {
        HStack(spacing: 4) {
          Button(action: onToggle) { line }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .accessibilityValue(isOpen ? "Opened" : "Folded")
          if let onUndo {
            NodCardLink(title: "Undo", action: onUndo)
              .fixedSize()
              .accessibilityLabel("Undo \(step.title)")
          }
        }
      } else {
        line
      }
      if isOpen {
        if !step.edits.isEmpty { edits }
        if let output {
          block(output)
        }
      }
    }
    .frame(maxWidth: NodTokens.Width.paragraph - 20, alignment: .leading)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var output: NodStepOutput? {
    NodStepOutput(step.tool?.result?.output, isFailed: step.isFailed, showsAll: showsAll)
  }

  private var canOpen: Bool { !step.edits.isEmpty || output != nil }

  private var isStrong: Bool { step.isFailed || isHovering || (isOpen && canOpen) }

  private var line: some View {
    HStack(spacing: 10) {
      Group {
        if step.isFailed {
          Image(systemName: "xmark").font(.nod(size: 9, weight: .semibold))
            .foregroundStyle(NodStyle.failed)
            .accessibilityLabel("Failed")
        } else if canOpen {
          NodChevron(isOpen: isOpen)
        } else {
          Circle().fill(NodStyle.muted).frame(width: 3, height: 3)
        }
      }
      .frame(width: 12)
      words
        .lineLimit(1)
        .truncationMode(.middle)
        .foregroundStyle(isStrong ? NodStyle.ink : NodStyle.secondary)
      if !detail.isEmpty {
        Text(detail)
          .lineLimit(1)
          .foregroundStyle(step.isFailed ? NodStyle.failed : NodStyle.muted)
          .layoutPriority(-1)
      }
      Spacer(minLength: 8)
      if let ms = step.tool?.result?.durationMs {
        Text(NodChatPresentation.stepDuration(ms: ms))
          .monospacedDigit()
          .foregroundStyle(NodStyle.muted)
          .fixedSize()
      }
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .frame(minHeight: 26)
    .contentShape(Rectangle())
  }

  private var words: Text {
    let words = step.words
    var subject = AttributedString(words.subject)
    if words.isCode { subject.font = .nod(size: 12.5, design: .monospaced) }
    return Text(marks.paint(AttributedString(words.verb) + subject))
  }

  private var detail: String {
    if !step.edits.isEmpty {
      let added = step.edits.map(\.staged.added).reduce(0, +)
      let removed = step.edits.map(\.staged.removed).reduce(0, +)
      return "+\(added)" + (removed > 0 ? " −\(removed)" : "")
    }
    switch step.kind {
    case .allowed(let decided): return decided.reason
    case .edit: return ""
    case .tool(let card):
      guard let summary = card.result?.summary, !summary.isEmpty else {
        return step.isFailed ? "Failed" : ""
      }
      guard step.isFailed else { return summary == "exit 0" ? "Passed" : summary }
      let code = summary.wholeMatch(of: /(?i)exit(?: code)? (\d+)/)
      return code.map { "Failed, exit code \($0.1)" } ?? "Failed"
    }
  }

  private var edits: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(step.edits, id: \.staged.hunkID) { hunk in
        NodDiffView(header: hunk.staged.header, diff: hunk.staged.diff)
      }
    }
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceRaised))
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .padding(.leading, 22)
    .padding(.top, 4)
    .padding(.bottom, 8)
  }

  private func block(_ output: NodStepOutput) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if output.hiddenLines > 0, output.keepsEnd {
        Text("… \(output.hiddenLines) line\(output.hiddenLines == 1 ? "" : "s") above")
          .font(.nod(size: 12.5, design: .monospaced))
          .foregroundStyle(NodStyle.muted)
          .padding(.horizontal, 14)
          .padding(.top, 12)
          .padding(.bottom, -10)
      }
      NodOutputText(text: output.text, maximumHeight: showsAll ? 480 : nil)
        .environment(
          \.nodMarks, marks.after(NodMarks.ranges(of: marks.query, in: step.title).count)
        )
        .accessibilityLabel("Command output")
      HStack(spacing: 2) {
        NodCopyButton(title: "Copy output") {
          NodCopy(step.tool?.result?.output ?? output.text)
        }
        if let command {
          NodToolButton(title: "Open in Terminal", symbol: "terminal") { onOpenInTerminal(command) }
        }
        if output.hiddenLines > 0 || showsAll {
          NodToolButton(
            title: showsAll ? "Show less" : "Show all",
            symbol: showsAll ? "chevron.up" : "chevron.down"
          ) { showsAll.toggle() }
        }
      }
      .padding(.horizontal, 8)
      .padding(.bottom, 8)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceRaised))
    .padding(.leading, 22)
    .padding(.top, 4)
    .padding(.bottom, 8)
  }

  /// Nothing to type for a command the log has cut short.
  private var command: String? {
    guard let call = step.tool?.call, NodToolVerb(call) == .shell, !call.title.hasSuffix("…")
    else { return nil }
    return call.title
  }
}

/// Plain output that keeps its line breaks and can be selected.
struct NodOutputText: View {
  let text: String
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
    NodProseView(text: Self.attributed(text))
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
  }

  private static func attributed(_ text: String) -> NSAttributedString {
    let size = NodTextSize.shared.scaled(12)
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = (size * 20 / 12).rounded()
    paragraph.maximumLineHeight = paragraph.minimumLineHeight
    paragraph.lineBreakMode = .byCharWrapping
    return NSAttributedString(
      string: text,
      attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular),
        .foregroundColor: NodInk.body, .paragraphStyle: paragraph,
      ])
  }
}

extension NodStep {
  /// What the row says: a verb with the space after it, and what it was done to.
  var words: (verb: String, subject: String, isCode: Bool) {
    switch kind {
    case .tool(let card):
      let text = NodStepText(card.call)
      let verb = card.result == nil ? "Stopped: \(text.running.lowercased())" : text.done
      return (verb + (text.subject.isEmpty ? "" : " "), text.subject, text.isCode)
    case .edit:
      let file = edits.first.map { ($0.staged.file as NSString).lastPathComponent } ?? ""
      return ("Edited ", file, true)
    case .allowed(let decided):
      return ("Auto allowed ", decided.subject, true)
    }
  }

  var title: String { words.verb + words.subject }
}
