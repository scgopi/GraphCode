import SwiftUI

/// A few lines of a file around the ones a reference names.
struct NodExcerpt: Equatable {
  struct Line: Equatable, Identifiable {
    var id: Int
    var text: String
    var isNamed: Bool
  }

  var lines: [Line]

  init(lines: [Line]) { self.lines = lines }

  init(path: String, around named: ClosedRange<Int>?, limit: Int = 2_000_000) {
    guard let handle = FileHandle(forReadingAtPath: path),
      let data = try? handle.read(upToCount: limit)
    else {
      lines = []
      return
    }
    try? handle.close()
    let all = String(decoding: data, as: UTF8.self)
      .split(separator: "\n", omittingEmptySubsequences: false)
    let first = max((named?.lowerBound ?? 1) - (named == nil ? 0 : 2), 1)
    let last = min(named.map { min($0.upperBound + 1, $0.lowerBound + 8) } ?? 4, all.count)
    lines =
      first > last
      ? []
      : (first...last).map { number in
        Line(
          id: number, text: String(all[number - 1].prefix(200)),
          isNamed: named?.contains(number) == true)
      }
  }
}

/// The lines a chip names, without leaving the chat.
struct NodFileLook: View {
  let file: NodFoundFile
  let folder: String
  let excerpt: NodExcerpt
  let onOpen: () -> Void
  let onEditor: () -> Void
  let onAdd: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: NodInlineIcon(file).rawValue).font(.nod(size: 12))
          .foregroundStyle(NodStyle.secondary)
        Text(file.name).font(.nod(size: 13, weight: .semibold)).foregroundStyle(NodStyle.ink)
        Text(folder).font(.nod(size: 12)).foregroundStyle(NodStyle.muted)
      }
      .lineLimit(1)
      VStack(alignment: .leading, spacing: 0) {
        ForEach(excerpt.lines) { line in
          HStack(spacing: 0) {
            Text("\(line.id)").foregroundStyle(line.isNamed ? NodStyle.body : NodStyle.muted)
              .frame(width: 34, alignment: .leading)
            Text(line.text.isEmpty ? " " : line.text)
              .foregroundStyle(line.isNamed ? NodStyle.ink : NodStyle.body)
            Spacer(minLength: 0)
          }
          .lineLimit(1)
          .frame(minHeight: 20)
          .padding(.horizontal, 8)
          .background(
            RoundedRectangle(cornerRadius: 4)
              .fill(line.isNamed ? NodTokens.Palette.surfaceSelected : .clear)
          )
          .padding(.horizontal, -8)
        }
      }
      .font(.nod(size: 12.5, design: .monospaced))
      HStack(spacing: 16) {
        Button("Open", action: onOpen)
        Button("Open in editor", action: onEditor)
        Button("Add to message", action: onAdd)
      }
      .buttonStyle(NodLinkButtonStyle())
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .frame(width: 440, alignment: .leading)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

/// The full address, with the real site standing out. The page itself is not fetched.
struct NodLinkLook: View {
  let url: URL
  var isMisleading = false
  let onOpen: () -> Void
  let onOutside: () -> Void

  private var address: AttributedString {
    let whole = url.absoluteString
    var text = AttributedString(String(whole.prefix(240)) + (whole.count > 240 ? "…" : ""))
    text.foregroundColor = NodStyle.secondary
    if let host = url.host(), let range = text.range(of: host) {
      text[range].foregroundColor = NodStyle.ink
      text[range].font = .nod(size: 13, weight: .semibold)
    }
    return text
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(address).font(.nod(size: 13)).lineLimit(4)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 16) {
        Button(isMisleading ? "Open…" : "Open here", action: onOpen)
        if !isMisleading {
          Button("Open in \(NodEditor.browserName)", action: onOutside)
        }
        NodLinkCopyButton(text: url.absoluteString)
      }
      .buttonStyle(NodLinkButtonStyle())
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .frame(width: 440, alignment: .leading)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

struct NodLinkCopyButton: View {
  let text: String
  @State private var isCopied = false

  var body: some View {
    Button(isCopied ? "Copied" : "Copy link") {
      NodClipboard.copy(text)
      isCopied = true
    }
  }
}

/// Asked in the chat before a link or file opens that a person may not expect.
struct NodLinkQuestionCard: View {
  let question: NodLinkQuestion
  let project: String
  let onAnswer: (Bool) -> Void

  var body: some View {
    NodCard {
      Text(title).font(.nod(size: 15, weight: .semibold)).foregroundStyle(NodStyle.ink)
      Text(message)
        .font(.nod(size: 14)).lineSpacing(4).foregroundStyle(NodStyle.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 3)
      NodFlowRow(spacing: 8) {
        Button(refusal) { onAnswer(false) }.buttonStyle(NodButtonStyle(weight: .secondary))
        Button(acceptance) { onAnswer(true) }.buttonStyle(NodButtonStyle(weight: .plain))
        if case .misleading(_, let url) = question {
          NodLinkCopyButton(text: url.absoluteString)
            .buttonStyle(NodButtonStyle(weight: .plain))
        }
      }
      .padding(.top, 12)
    }
    .accessibilityElement(children: .contain)
  }

  private var title: String {
    switch question {
    case .misleading(_, let url): return "Open \(url.host() ?? "this link")?"
    case .outside: return "Open a file outside \(project)?"
    case .missing(let file): return "Cannot find \(file.name)"
    }
  }

  private var message: String {
    switch question {
    case .misleading(let says, _): return "The link says \(says) but goes to a different site."
    case .outside(let file, _): return file.path
    case .missing: return "It may have been moved, renamed or deleted since Nod wrote this."
    }
  }

  private var refusal: String {
    if case .missing = question { return "Close" }
    return "Do not open"
  }

  private var acceptance: String {
    switch question {
    case .misleading: return "Open anyway"
    case .outside: return "Open"
    case .missing: return "Look for it"
    }
  }
}

struct NodSelectionOffer: View {
  let onQuote: () -> Void
  let onCopy: () -> Void

  var body: some View {
    HStack(spacing: 2) {
      NodToolButton(title: "Quote in chat", symbol: "arrow.right", action: onQuote)
      NodToolButton(title: "Copy", symbol: "doc.on.doc", action: onCopy)
    }
    .padding(3)
    .background(NodTokens.Palette.surfaceMenu)
  }
}
