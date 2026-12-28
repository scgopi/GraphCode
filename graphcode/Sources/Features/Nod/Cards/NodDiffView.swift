import ComposableArchitecture
import GraphcodeKit
import SwiftUI

struct NodDiffLine: Equatable, Identifiable {
  enum Kind: Equatable { case context, added, removed }

  var id: Int
  var kind: Kind
  var number: Int
  var text: String

  /// How a comment says which line it is about.
  var reference: String {
    let words = text.trimmingCharacters(in: .whitespaces)
    let line = kind == .removed ? "Removed line \(number)" : "Line \(number)"
    return words.isEmpty ? line : "\(line), `\(words)`"
  }

  /// One hunk's lines. A removed line has its old number, every other one its new number.
  static func lines(header: String, diff: String) -> [NodDiffLine] {
    let starts = header.split(whereSeparator: { "@ -+".contains($0) })
      .compactMap { part in part.split(separator: ",").first.flatMap { Int($0) } }
    var old = starts.first ?? 1
    var new = starts.count > 1 ? starts[1] : old
    var lines: [NodDiffLine] = []
    var rows = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    while rows.last == "" { rows.removeLast() }
    for row in rows where !row.hasPrefix("@@") && !row.hasPrefix("\\") {
      let isAdded = row.hasPrefix("+")
      let isRemoved = row.hasPrefix("-")
      let text = String(row.dropFirst())
      lines.append(
        NodDiffLine(
          id: lines.count, kind: isAdded ? .added : isRemoved ? .removed : .context,
          number: isRemoved ? old : new, text: text))
      if !isAdded { old += 1 }
      if !isRemoved { new += 1 }
    }
    return lines
  }
}

/// A change with its line numbers. A click on a line starts a comment about it.
struct NodDiffView: View {
  let lines: [NodDiffLine]
  var chosen: NodDiffLine?
  var onChoose: ((NodDiffLine) -> Void)?

  init(
    lines: [NodDiffLine], chosen: NodDiffLine? = nil, onChoose: ((NodDiffLine) -> Void)? = nil
  ) {
    self.lines = lines
    self.chosen = chosen
    self.onChoose = onChoose
  }

  init(header: String, diff: String) {
    self.init(lines: NodDiffLine.lines(header: header, diff: diff))
  }

  var body: some View {
    NodSideways { width in
      VStack(alignment: .leading, spacing: 0) {
        ForEach(lines) { line in
          row(line).frame(minWidth: width, alignment: .leading).background(ground(line.kind))
            .overlay(alignment: .leading) {
              if line == chosen { Rectangle().fill(NodStyle.action).frame(width: 3) }
            }
            .contentShape(Rectangle())
            .onTapGesture { onChoose?(line) }
        }
      }
      .fixedSize()
      .padding(.vertical, 8)
    }
    .accessibilityLabel("Change")
  }

  private func row(_ line: NodDiffLine) -> some View {
    HStack(spacing: 0) {
      Text("\(line.number)")
        .foregroundStyle(line.kind == .context ? NodStyle.muted : ink(line.kind))
        .frame(width: 38, alignment: .leading)
      Text(line.kind == .added ? "+" : line.kind == .removed ? "−" : "")
        .frame(width: 18, alignment: .leading)
      Text(line.text)
    }
    .font(.system(size: 12.5, design: .monospaced))
    .foregroundStyle(ink(line.kind))
    .padding(.horizontal, 14)
    .frame(height: 21)
    .accessibilityElement(children: .combine)
  }

  private func ink(_ kind: NodDiffLine.Kind) -> Color {
    switch kind {
    case .context: return NodStyle.secondary
    case .added: return NodTokens.Palette.textAdded
    case .removed: return NodTokens.Palette.textRemoved
    }
  }

  private func ground(_ kind: NodDiffLine.Kind) -> Color {
    switch kind {
    case .context: return .clear
    case .added: return NodTokens.Palette.surfaceAdded
    case .removed: return NodTokens.Palette.surfaceRemoved
    }
  }
}

/// Edits that wait for a yes, one at a time. Nothing is written before that.
struct NodReviewCard: View {
  let hunks: [NodTranscript.HunkCard]
  @Bindable var store: StoreOf<NodChatFeature>
  let isActive: Bool

  @Environment(\.nodContentActions) private var actions

  private var draft: NodCardDraft { store.state.cardDraft(hunks[0].staged.hunkID) }
  private var index: Int { min(draft.change, hunks.count - 1) }
  private var hunk: NodEvent.HunkStaged { hunks[index].staged }
  private var isCommenting: Bool { store.commentingHunkID == hunk.hunkID }

  var body: some View {
    let lines = NodDiffLine.lines(header: hunk.header, diff: hunk.diff)
    let line = draft.line
    NodAskCard(label: "Edit to review", isActive: isActive, padding: EdgeInsets()) {
      header
      NodDiffView(
        lines: isCommenting ? lines.filter { line == nil || $0 == line } : lines, chosen: line
      ) { store.send(.card(.lineChosen(hunkID: hunk.hunkID, $0))) }
      if isCommenting { comment } else { buttons }
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      NodNeedsYou(text: "Review")
      NodFileChip(name: (hunk.file as NSString).lastPathComponent).help(hunk.file)
        .layoutPriority(1)
      NodChangeCount(added: hunk.added, removed: hunk.removed).fixedSize()
      Spacer(minLength: 0)
      if hunks.count > 1 {
        ViewThatFits(in: .horizontal) {
          Text("Change \(index + 1) of \(hunks.count)").fixedSize()
          Text("\(index + 1) of \(hunks.count)").fixedSize()
        }
        .font(.system(size: 12))
        .foregroundStyle(NodStyle.muted)
        step("chevron.left", "Previous change", -1)
        step("chevron.right", "Next change", 1)
      }
    }
    .lineLimit(1)
    .padding(EdgeInsets(top: 10, leading: 14, bottom: 8, trailing: 10))
  }

  private func step(_ symbol: String, _ label: String, _ by: Int) -> some View {
    Button {
      store.send(.card(.changeMoved(by)))
    } label: {
      Image(systemName: symbol).font(.system(size: 11, weight: .medium))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  private var buttons: some View {
    NodCardFooter {
      NodCardButton(title: "Accept", key: "Y", weight: .primary) {
        store.send(.hunkDecided(hunkID: hunk.hunkID, .accept))
      }
      NodCardButton(title: "Reject", key: "N") {
        store.send(.hunkDecided(hunkID: hunk.hunkID, .reject))
      }
      NodCardButton(title: "Comment", key: "C", weight: .plain) {
        store.send(.hunkDecided(hunkID: hunk.hunkID, .comment))
      }
    } end: {
      if hunks.count > 1 {
        NodCardLink(title: hunks.count == 2 ? "Accept both" : "Accept all \(hunks.count)") {
          store.send(.card(.allAccepted))
        }
      }
      NodCardLink(title: "Open in Diff") {
        store.send(.delegate(.show(.diff(hunk.file))))
      }
    }
    .padding(EdgeInsets(top: 10, leading: 14, bottom: 14, trailing: 14))
  }

  private var comment: some View {
    VStack(alignment: .leading, spacing: 12) {
      NodCardField(
        placeholder: draft.line == nil ? "What should be different" : "About this line",
        text: $store.hunkComment.sending(\.hunkCommentChanged),
        onSubmit: { store.send(.hunkCommentSubmitted) },
        onCancel: { store.send(.hunkCommentCancelled) })
      HStack(spacing: 8) {
        NodCardButton(title: "Send comment", weight: .primary) { store.send(.hunkCommentSubmitted) }
        NodCardButton(title: "Cancel", weight: .plain) { store.send(.hunkCommentCancelled) }
      }
    }
    .padding(EdgeInsets(top: 4, leading: 14, bottom: 14, trailing: 14))
  }
}

/// An edit that was decided, in one line.
struct NodReviewedLine: View {
  let card: NodTranscript.HunkCard

  var body: some View {
    let file = Text.nodCode((card.staged.file as NSString).lastPathComponent)
    switch card.decision {
    case .accept:
      NodSettledLine(
        "checkmark",
        Text("Accepted, \(file) ") + Text("+\(card.staged.added)").foregroundStyle(NodStyle.added)
          + Text(" −\(card.staged.removed)").foregroundStyle(NodStyle.removed))
    case .reject:
      NodSettledLine(
        "xmark",
        card.staged.autoAccepted
          ? Text("Undone, \(file) is as it was") : Text("Rejected, \(file) was not changed"))
    case .comment:
      NodSettledLine(
        "arrow.uturn.left",
        Text("Sent back, \(file): ")
          + Text(card.resolution?.note ?? "").foregroundStyle(NodStyle.ink))
    case nil:
      NodSettledLine("clock", Text("Not decided, \(file) was not changed"))
    }
  }
}
