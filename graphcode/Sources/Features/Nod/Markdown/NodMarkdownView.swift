import SwiftUI

/// Selectable prose at the height its text needs.
struct NodProseView: NSViewRepresentable {
  let text: NSAttributedString
  var links = NodLinkHandler()
  /// As wide as its longest line, and not as wide as the room.
  var hugs = false

  func makeNSView(context: Context) -> NodTextView { NodTextView.make() }

  func updateNSView(_ view: NodTextView, context: Context) {
    view.set(text)
    view.marks = context.environment.nodMarks
    view.links = links
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NodTextView, context: Context) -> CGSize?
  {
    let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 600
    let size = NodTextLayout(text, width: width).size
    return CGSize(width: hugs ? min(size.width + 1, width) : width, height: size.height)
  }
}

/// Blocks one under another, for Markdown outside the message list: a person's message, a
/// document, a note from another loop.
struct NodMarkdownView: View {
  static let targetID = "nodMarkdownTarget"

  /// A place inside a block that a scroll can go to.
  struct Target: Equatable {
    var block: Int
    var character: Int
  }

  let markdown: NodMarkdown
  var target: Target?
  /// As wide as its text needs. Anything but text takes all the room there is.
  var hugs = false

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
    .frame(maxWidth: hugs ? nil : .infinity, alignment: .leading)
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
      NodProseView(text: text, links: actions.links, hugs: hugs)
        .overlay(alignment: .topLeading) {
          if let target, target.block == index {
            GeometryReader { area in
              Color.clear.frame(width: 1, height: 1).id(Self.targetID)
                .padding(
                  .top, NodTextLayout(text, width: area.size.width).top(of: target.character))
            }
          }
        }
        .frame(maxWidth: hugs ? nil : NodTokens.Width.paragraph)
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
      NodPicturesView(pictures: images)
    case .rule:
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    }
  }
}
