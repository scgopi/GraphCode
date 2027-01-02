import SwiftUI

/// A part of a text that was searched for. A background color would do, but has square corners.
private struct SidebarMarkAttribute: TextAttribute {}

private struct SidebarMarkRenderer: TextRenderer {
  let color: Color

  /// The mark is a little wider than its letters, also at the edge of the text.
  var displayPadding: EdgeInsets { EdgeInsets(top: 1, leading: 1, bottom: 1, trailing: 1) }

  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    for line in layout {
      var mark: CGRect?
      for run in line {
        if run[SidebarMarkAttribute.self] != nil {
          let rect = run.typographicBounds.rect
          mark = mark?.union(rect) ?? rect
        } else {
          fill(mark, in: context)
          mark = nil
        }
      }
      fill(mark, in: context)
      context.draw(line)
    }
  }

  private func fill(_ mark: CGRect?, in context: GraphicsContext) {
    guard let mark else { return }
    context.fill(
      Path(roundedRect: mark.insetBy(dx: -1, dy: 0), cornerRadius: 3), with: .color(color))
  }
}

extension SidebarQuery {
  /// The text in pieces, each a match or what lies between two.
  func pieces(of text: AttributedString) -> [(text: AttributedString, isMatch: Bool)] {
    let plain = String(text.characters)
    var pieces: [(text: AttributedString, isMatch: Bool)] = []
    var from = text.startIndex
    for range in NodMarks.ranges(of: self.text, in: plain) {
      guard let range = Range(range, in: plain),
        let start = AttributedString.Index(range.lowerBound, within: text),
        let end = AttributedString.Index(range.upperBound, within: text)
      else { continue }
      if from < start { pieces.append((AttributedString(text[from..<start]), false)) }
      pieces.append((AttributedString(text[start..<end]), true))
      from = end
    }
    if from < text.endIndex { pieces.append((AttributedString(text[from...]), false)) }
    return pieces
  }

  @ViewBuilder
  func marked(_ text: AttributedString, isChosen: Bool = false) -> some View {
    if isEmpty {
      Text(text)
    } else {
      Self.joined(pieces(of: text)[...])
        .textRenderer(
          SidebarMarkRenderer(
            color: isChosen ? NodTokens.Sidebar.markChosen : NodTokens.Sidebar.mark))
    }
  }

  func marked(_ plain: String, isChosen: Bool = false) -> some View {
    marked(AttributedString(plain), isChosen: isChosen)
  }

  static func marked(_ plain: String, at marks: [Range<String.Index>], isChosen: Bool = false)
    -> some View
  {
    var pieces: [(text: AttributedString, isMatch: Bool)] = []
    var from = plain.startIndex
    for mark in marks {
      if from < mark.lowerBound {
        pieces.append((AttributedString(plain[from..<mark.lowerBound]), false))
      }
      pieces.append((AttributedString(plain[mark]), true))
      from = mark.upperBound
    }
    if from < plain.endIndex { pieces.append((AttributedString(plain[from...]), false)) }
    return joined(pieces[...])
      .textRenderer(
        SidebarMarkRenderer(color: isChosen ? NodTokens.Sidebar.markChosen : NodTokens.Sidebar.mark)
      )
  }

  /// By halves: one letter can be found a thousand times, and texts joined one after another lie
  /// that deep in each other.
  private static func joined(_ pieces: ArraySlice<(text: AttributedString, isMatch: Bool)>)
    -> Text
  {
    guard pieces.count > 1 else {
      guard let piece = pieces.first else { return Text(verbatim: "") }
      guard piece.isMatch else { return Text(piece.text) }
      var match = piece.text
      match.foregroundColor = NodStyle.ink
      return Text(match).customAttribute(SidebarMarkAttribute())
    }
    let middle = pieces.startIndex + pieces.count / 2
    return joined(pieces[..<middle]) + joined(pieces[middle...])
  }
}
