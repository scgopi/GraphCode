import SwiftUI

/// Selectable prose at the height its text needs.
struct NodProseView: NSViewRepresentable {
  let text: NSAttributedString
  var onLink: (String) -> Void = { _ in }

  func makeNSView(context: Context) -> NodTextView { NodTextView.make() }

  func updateNSView(_ view: NodTextView, context: Context) {
    view.set(text)
    view.marks = context.environment.nodMarks
    view.onLink = onLink
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NodTextView, context: Context) -> CGSize?
  {
    let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 600
    return CGSize(width: width, height: NodTextLayout(text, width: width).size.height)
  }
}

/// Blocks one under another, for Markdown outside the message list: a person's message, a
/// document, a note from another loop.
struct NodMarkdownView: View {
  let markdown: NodMarkdown

  @State private var tables: [Int: NodTableState] = [:]
  @State private var wrapped: Set<Int> = []

  @Environment(\.nodContentActions) private var actions
  @Environment(\.nodMarks) private var marks

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(markdown.blocks.enumerated()), id: \.offset) { index, block in
        content(block, index)
          .environment(\.nodMarks, marks(before: index))
          .padding(.leading, block.indent)
          .padding(
            .top,
            index == 0
              ? 0 : NodMarkdown.gap(from: markdown.blocks[index - 1].last, to: block.first))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func marks(before index: Int) -> NodMarks {
    guard marks.current != nil else { return marks }
    return marks.after(
      markdown.blocks[..<index].flatMap(\.searchTexts)
        .map { NodMarks.ranges(of: marks.query, in: $0).count }.reduce(0, +))
  }

  @ViewBuilder
  private func content(_ block: NodMarkdown.Block, _ index: Int) -> some View {
    switch block.content {
    case .prose(let text):
      NodProseView(text: text, onLink: actions.openLink)
        .frame(maxWidth: NodTokens.Width.paragraph)
    case .code(let code):
      NodCodeBlockView(
        code: code,
        isWrapped: Binding(
          get: { wrapped.contains(index) },
          set: { if $0 { wrapped.insert(index) } else { wrapped.remove(index) } }))
    case .table(let table):
      NodTableView(
        table: table,
        state: Binding(
          get: { tables[index] ?? NodTableState() }, set: { tables[index] = $0 }))
    case .images(let images):
      NodImagePlaceholder(images: images)
    case .rule:
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    }
  }
}

/// A picture's words, which open it.
struct NodImagePlaceholder: View {
  let images: [NodMarkdown.Image]

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(Array(images.enumerated()), id: \.offset) { _, image in
        Button {
          actions.openLink(image.address)
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "photo")
            Text(image.alt.isEmpty ? image.address : image.alt)
          }
        }
        .buttonStyle(NodLinkButtonStyle())
      }
    }
  }
}
