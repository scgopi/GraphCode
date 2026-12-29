import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Which sides of the frame around the opened steps a row draws besides its own two.
struct NodFramePlace: Equatable {
  var isFirst = true
  var isLast = true
}

/// One step in the frame: what was done, who allowed it, how it went and how long it took.
/// Opened, the whole of it.
struct NodStepRow: View {
  let step: NodStep
  let isOpen: Bool
  let place: NodFramePlace
  let store: StoreOf<NodChatFeature>
  /// The loop a message went to.
  var recipient: String?
  @Binding var showsAll: Bool
  let onToggle: () -> Void
  /// Set while the edits of this step can be taken back.
  var onUndo: (() -> Void)?

  @State private var isHovering = false

  @Environment(\.nodMarks) private var marks
  @Environment(\.nodMarkdownStyle) private var style

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if case .answered(let item) = step.kind {
        NodAnsweredLines(item: item)
          .padding(.horizontal, NodTokens.Space.m).padding(.vertical, 6)
      } else {
        header
        if isOpen, canOpen {
          VStack(alignment: .leading, spacing: NodTokens.Space.s) { details }
            .padding(.horizontal, NodTokens.Space.m)
            .padding(.bottom, NodTokens.Space.m)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background { NodFrameSides(place: place).stroke(NodTokens.Palette.lineQuiet, lineWidth: 1) }
  }

  // MARK: The line

  private var header: some View {
    HStack(spacing: NodTokens.Space.xs) {
      if canOpen {
        Button(action: onToggle) { line }
          .buttonStyle(.plain)
          .onHover { isHovering = $0 }
          .accessibilityValue(isOpen ? "Opened" : "Folded")
      } else {
        line
      }
      if let onUndo {
        NodCardLink(title: "Undo", action: onUndo)
          .fixedSize()
          .accessibilityLabel("Undo \(step.title)")
      }
      if step.isRunning, step.command != nil, let id = step.tool?.call.callID,
        store.state.offers("stopCommand")
      {
        NodCardLink(title: "Stop") { store.send(.message(.stopCommandTapped(callID: id))) }
          .fixedSize()
          .accessibilityLabel("Stop this command")
      }
    }
    .padding(.horizontal, NodTokens.Space.m)
  }

  private var line: some View {
    HStack(spacing: NodTokens.Space.s) {
      ZStack { if canOpen { NodChevron(isOpen: isOpen) } }.frame(width: 10)
      words
        .lineLimit(1)
        .truncationMode(.tail)
        .foregroundStyle(isHovering || (isOpen && canOpen) ? NodStyle.ink : NodStyle.secondary)
      if step.isFailed {
        Text(style.isNarrow ? "Failed" : failure).foregroundStyle(NodStyle.failed).fixedSize()
      } else if !result.isEmpty {
        ViewThatFits(in: .horizontal) {
          Text(result).lineLimit(1).fixedSize()
          Text(result).lineLimit(1).frame(minWidth: 80, alignment: .leading)
          Color.clear.frame(width: 0, height: 0)
        }
        .foregroundStyle(NodStyle.muted)
        .layoutPriority(-1)
      }
      if let decided, !style.isNarrow || !step.isFailed {
        Text(decided).lineLimit(1).foregroundStyle(NodStyle.muted).fixedSize()
      }
      Spacer(minLength: NodTokens.Space.s)
      if let milliseconds = step.milliseconds {
        Text(NodChatPresentation.stepDuration(ms: milliseconds))
          .monospacedDigit()
          .foregroundStyle(NodStyle.muted)
          .fixedSize()
      }
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .frame(minHeight: 34)
    .contentShape(Rectangle())
  }

  private var words: Text {
    if isOpen, case .thought(let thought) = step.kind, !thought.isSilent {
      return Text(NodTranscript.Thought.words(thought.seconds ?? 0))
    }
    let words = step.words(recipient)
    var subject = AttributedString(words.subject)
    if words.isCode {
      subject.font = .nod(size: NodTokens.Typography.hint.size, design: .monospaced)
    }
    let whole = AttributedString(words.verb) + subject
    return Text(isOpen && step.repeatsItsLine ? whole : marks.paint(whole))
  }

  private var result: String {
    if !step.edits.isEmpty {
      let added = step.edits.map(\.staged.added).reduce(0, +)
      let removed = step.edits.map(\.staged.removed).reduce(0, +)
      return "+\(added)" + (removed > 0 ? " −\(removed)" : "")
    }
    guard let summary = step.tool?.result?.summary, !step.isRefused else { return "" }
    return summary == "exit 0" ? "" : summary
  }

  private var failure: String {
    let code = step.tool?.result?.summary.wholeMatch(of: /(?i)exit(?: code)? (\d+)/)
    return code.map { "Failed, exit code \($0.1)" } ?? "Failed"
  }

  /// Who let it through, in a few words.
  private var decided: String? {
    if let permission = step.permissions.last { return permission.words(engine) }
    var words: [String] = []
    for word in step.edits.compactMap(\.decidedWords) where !words.contains(word) {
      words.append(word)
    }
    return words.isEmpty ? nil : words.joined(separator: ", ")
  }

  private var engine: NodEngine? { store.transcript.session?.engine }

  // MARK: Opened

  private var output: NodStepOutput? {
    NodStepOutput(step.tool?.result?.output, isFailed: step.isFailed, showsAll: showsAll)
  }

  private var canOpen: Bool {
    if case .thought(let thought) = step.kind { return !thought.isSilent }
    if case .sent = step.kind { return true }
    return step.command != nil || !step.edits.isEmpty || !step.permissions.isEmpty || output != nil
  }

  @ViewBuilder
  private var details: some View {
    switch step.kind {
    case .thought(let thought):
      prose(thought.paragraphs)
    case .sent(let sent):
      if sent.mail.isUnconfirmed == true {
        Text("Not confirmed, it may not have arrived")
          .font(NodTokens.Typography.hint.scaledFont).foregroundStyle(NodStyle.attentionInk)
      }
      prose([AttributedString(sent.mail.text)])
    default:
      if let command = step.command { block(command: command) }
      ForEach(Array(step.permissions.enumerated()), id: \.offset) { permission($0.element) }
      if !step.edits.isEmpty { edits }
      if let output { block(output) }
    }
  }

  private func prose(_ paragraphs: [AttributedString]) -> some View {
    var before = 0
    let shown = paragraphs.map { paragraph in
      let text = marks.after(before).paint(paragraph)
      before += NodMarks.ranges(of: marks.query, in: String(paragraph.characters)).count
      return text
    }
    return VStack(alignment: .leading, spacing: 10) {
      ForEach(Array(shown.enumerated()), id: \.offset) { Text($0.element) }
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .lineSpacing(NodTokens.Typography.activity.scaledLineSpacing)
    .foregroundStyle(NodStyle.body)
    .textSelection(.enabled)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.leading, 18)
  }

  @ViewBuilder
  private func permission(_ permission: NodStepPermission) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if case .person(let card) = permission, card.decision == .alwaysAllow, !card.isDropped {
        NodAlwaysLine(
          card: card, store: store, isOpen: .constant(false),
          isInStep: step.command != nil)
      } else {
        let words = permission.words(engine)
        NodSettledLine(
          permission.isRefused ? "xmark" : "checkmark",
          Text(words.prefix(1).uppercased() + words.dropFirst() + time(permission)))
      }
      if !permission.reason.isEmpty {
        Text(permission.reason)
          .font(NodTokens.Typography.hint.scaledFont)
          .foregroundStyle(NodStyle.muted)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 23)
      }
    }
  }

  private func time(_ permission: NodStepPermission) -> String {
    guard case .person(let card) = permission, let decidedAt = card.decidedAt else { return "" }
    return ", " + NodMoment.time(decidedAt)
  }

  private var edits: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(step.edits, id: \.staged.hunkID) { hunk in
        NodDiffView(header: hunk.staged.header, diff: hunk.staged.diff)
        if let note = hunk.resolution?.note, !note.isEmpty {
          Text(note).font(NodTokens.Typography.activity.scaledFont).foregroundStyle(NodStyle.ink)
            .padding(.horizontal, NodTokens.Space.m).padding(.bottom, NodTokens.Space.s)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(ground)
    .clipShape(RoundedRectangle(cornerRadius: NodTokens.Radius.button))
  }

  private var ground: some View {
    RoundedRectangle(cornerRadius: NodTokens.Radius.button).fill(NodTokens.Palette.surfaceRaised)
  }

  private func label(_ text: String) -> some View {
    Text(text)
      .font(NodTokens.Typography.hint.scaledFont)
      .foregroundStyle(NodStyle.muted)
      .padding(.horizontal, NodTokens.Space.m)
      .padding(.top, NodTokens.Space.s)
      .padding(.bottom, -NodTokens.Space.xs)
  }

  private func block(command: String) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      label("Command")
      NodOutputText(
        text: NodCodeBlock(info: "sh", source: command, style: style).text,
        maximumHeight: command.utf8.count > NodStepOutput.shortText ? 480 : nil
      )
      .accessibilityLabel("Command")
      HStack(spacing: 2) {
        NodCopyButton(title: "Copy command") { NodCopy(command) }
        // A command the log has cut short would do something else.
        if !command.hasSuffix("…") {
          NodToolButton(title: "Open in Terminal", symbol: "terminal") {
            store.send(.openInShellTabTapped(command: command))
          }
        }
      }
      .padding([.horizontal, .bottom], NodTokens.Space.s)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(ground)
  }

  private func block(_ output: NodStepOutput) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      label(
        output.hiddenLines > 0 && output.keepsEnd
          ? "Result, \(output.hiddenLines) line\(output.hiddenLines == 1 ? "" : "s") above"
          : "Result")
      NodOutputText(
        text: NodOutputText.plain(output.text, style), maximumHeight: showsAll ? 480 : nil
      )
      .environment(\.nodMarks, marks.after(matchesBeforeOutput))
      .accessibilityLabel("Result")
      HStack(spacing: 2) {
        NodCopyButton(title: "Copy result") {
          NodCopy(step.tool?.result?.output ?? output.text)
        }
        if output.hiddenLines > 0 || showsAll {
          NodToolButton(
            title: showsAll ? "Show less" : "Show all",
            symbol: showsAll ? "chevron.up" : "chevron.down"
          ) { showsAll.toggle() }
        }
      }
      .padding([.horizontal, .bottom], NodTokens.Space.s)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(ground)
  }

  private var matchesBeforeOutput: Int {
    step.searchTexts(isWithOutput: false)
      .map { NodMarks.ranges(of: marks.query, in: $0).count }.reduce(0, +)
  }
}

/// The sides of the frame, and the thin line under every step.
struct NodFrameSides: Shape {
  var place: NodFramePlace

  func path(in rect: CGRect) -> Path {
    let radius = NodTokens.Radius.panel
    let left = rect.minX + 0.5
    let right = rect.maxX - 0.5
    let bottom = rect.maxY - 0.5
    var path = Path()
    if place.isLast {
      path.move(to: CGPoint(x: left, y: place.isFirst ? rect.midY : rect.minY))
      path.addArc(
        tangent1End: CGPoint(x: left, y: bottom), tangent2End: CGPoint(x: right, y: bottom),
        radius: radius)
      path.addArc(
        tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: right, y: rect.minY),
        radius: radius)
      path.addLine(to: CGPoint(x: right, y: place.isFirst ? rect.midY : rect.minY))
    } else {
      path.move(to: CGPoint(x: left, y: bottom))
      path.addLine(to: CGPoint(x: right, y: bottom))
    }
    if place.isFirst {
      let end = place.isLast ? rect.midY : rect.maxY
      path.move(to: CGPoint(x: left, y: end))
      path.addArc(
        tangent1End: CGPoint(x: left, y: rect.minY + 0.5),
        tangent2End: CGPoint(x: right, y: rect.minY + 0.5), radius: radius)
      path.addArc(
        tangent1End: CGPoint(x: right, y: rect.minY + 0.5),
        tangent2End: CGPoint(x: right, y: rect.maxY), radius: radius)
      path.addLine(to: CGPoint(x: right, y: end))
    } else if !place.isLast {
      path.move(to: CGPoint(x: left, y: rect.minY))
      path.addLine(to: CGPoint(x: left, y: rect.maxY))
      path.move(to: CGPoint(x: right, y: rect.minY))
      path.addLine(to: CGPoint(x: right, y: rect.maxY))
    }
    return path
  }
}

extension NodTranscript.HunkCard {
  fileprivate var decidedWords: String? {
    switch decision {
    case .accept: return staged.autoAccepted ? nil : "accepted by you"
    case .reject: return staged.autoAccepted ? "undone" : "rejected by you"
    case .comment: return "sent back"
    case nil: return "not decided"
    }
  }
}

extension NodStep {
  /// What the row says: a verb with the space after it, and what it was done to.
  func words(_ recipient: String? = nil) -> (verb: String, subject: String, isCode: Bool) {
    switch kind {
    case .tool(let card):
      if let purpose = card.call.purpose {
        return (isRefused ? "Did not run: " : "", purpose, false)
      }
      let text = NodStepText(card.call)
      let verb =
        card.result == nil || card.status == .running
        ? text.running : isRefused ? "Did not run:" : text.done
      return (verb + (text.subject.isEmpty ? "" : " "), text.subject, text.isCode)
    case .edit:
      let file = edits.first.map { ($0.staged.file as NSString).lastPathComponent } ?? ""
      return ("Edited ", file, true)
    case .thought(let thought): return ("", thought.firstWords, false)
    case .sent(let sent):
      return ("Sent to ", recipient ?? sent.mail.to ?? "another loop", false)
    case .answered: return ("", "", false)
    case .permission:
      let subject = permissions.first?.subject ?? ""
      return ("", subject.split(whereSeparator: \.isWhitespace).joined(separator: " "), true)
    }
  }

  var title: String {
    let words = words()
    return words.verb + words.subject
  }

  /// Opened, the same words stand under the line, and a search counts them once.
  var repeatsItsLine: Bool {
    switch kind {
    case .thought(let thought): return !thought.isSilent
    case .sent: return true
    default: return command != nil && tool?.call.purpose == nil
    }
  }

  /// Every text the opened row draws marks in, in the order it draws them.
  func searchTexts(isWithOutput: Bool = true) -> [String] {
    switch kind {
    case .answered: return []
    case .thought(let thought) where !thought.isSilent:
      return thought.paragraphs.map { String($0.characters) }
    case .sent(let sent): return [sent.mail.text]
    default:
      let output =
        isWithOutput
        ? NodStepOutput(tool?.result?.output, isFailed: isFailed, showsAll: true)?.text : nil
      return [repeatsItsLine ? nil : title, command, output].compactMap(\.self)
    }
  }
}
