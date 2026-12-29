import AppKit
import SwiftUI

/// One file beside the chat: a document as a page, everything else as numbered lines.
struct SideFilePageView: View {
  let page: SideFilesFeature.Page
  let facts: NodFileFacts
  let actions: NodContentActions
  let onQuote: (NodQuote) -> Void
  let onSource: (Bool) -> Void
  let onPage: () -> Void
  let onBack: () -> Void

  @State private var parsed: Parsed?
  /// A heading of this document that a link in it named, and how often one was pressed.
  @State private var heading: (name: String, count: Int)?

  private struct Parsed {
    var text: String
    var isNarrow: Bool
    var lines: ClosedRange<Int>?
    var markdown: NodMarkdown
  }

  private static let narrow: CGFloat = 460

  private var url: URL { URL(fileURLWithPath: page.path) }
  private var path: String { facts.inProject(page.path) ?? page.path }
  private var folder: String { (path as NSString).deletingLastPathComponent }

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      GeometryReader { pane in
        content(isNarrow: pane.size.width < Self.narrow)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      Button(action: onBack) {
        Image(systemName: "chevron.left").font(.system(size: 11, weight: .medium))
          .frame(width: 24, height: 28).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(NodStyle.secondary)
      .help("Back to all files")
      .accessibilityLabel("Back to all files")
      Text(url.lastPathComponent)
        .font(.system(size: 13, weight: .semibold)).foregroundStyle(NodStyle.ink)
        .layoutPriority(1)
      Text(folder).font(.system(size: 12)).foregroundStyle(NodStyle.muted)
        .truncationMode(.head)
      Spacer(minLength: 8)
      if page.isDocument {
        SideSegments(titles: ["Page", "Source"], selected: page.showsSource ? 1 : 0) {
          onSource($0 == 1)
        }
      }
      if SideFilePage.isPage(page.path), page.content != nil {
        Button("Open as page", action: onPage)
          .buttonStyle(NodButtonStyle(weight: .secondary)).fixedSize()
      }
      menu
    }
    .lineLimit(1)
    .padding(.leading, 8)
    .padding(.trailing, 10)
    .frame(height: 42)
  }

  private var menu: some View {
    Menu {
      Button("Open in Your Editor") { NodEditor.open(url, line: page.lines?.lowerBound) }
      Button("Reveal in Finder") { NodEditor.reveal(url) }
      Divider()
      Button("Copy Path") { NodClipboard.copy(path) }
      if case .text(let text)? = page.content {
        Button(page.isDocument ? "Copy as Markdown" : "Copy Contents") { NodClipboard.copy(text) }
      }
      Divider()
      Button("Add to Message") { actions.addToMessage("`\(path)`") }
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 28, height: 28).contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    .accessibilityLabel("More")
  }

  @ViewBuilder
  private func content(isNarrow: Bool) -> some View {
    switch page.content {
    case nil: Color.clear
    case .picture?:
      ScrollView {
        NodPictureFigure(picture: NodPicture(path: page.path), store: .shared) {
          actions.showPicture(NodPicture(path: page.path), [NodPicture(path: page.path)])
        }
        .padding(24)
      }
      .environment(\.nodContentActions, actions)
    case .other(let why)?:
      VStack(spacing: 10) {
        Text(why).font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        Button("Open in your editor") { NodEditor.open(url, line: nil) }
          .buttonStyle(NodButtonStyle(weight: .secondary))
      }
    case .text(let text)?:
      if page.isDocument, !page.showsSource {
        document(text, isNarrow: isNarrow)
      } else {
        SideSourceView(
          text: text, language: url.pathExtension.lowercased(), lines: page.lines, links: links)
      }
    }
  }

  // MARK: A document

  private var links: NodLinkHandler {
    let links = NodLinkHandler()
    links.facts = facts
    links.changes = actions.links.changes
    links.show = actions.links.show
    links.ask = actions.links.ask
    links.showPicture = actions.links.showPicture
    links.addToMessage = actions.addToMessage
    links.goToHeading = { heading = ($0, (heading?.count ?? 0) + 1) }
    links.quote = { [title = url.lastPathComponent, path] in
      onQuote(NodQuote(title: title, text: $0, file: path))
    }
    return links
  }

  private func document(_ text: String, isNarrow: Bool) -> some View {
    let markdown = markdown(text, isNarrow: isNarrow)
    var actions = actions
    actions.links = links
    return ScrollViewReader { scroll in
      ScrollView {
        NodMarkdownView(markdown: markdown, target: target(in: markdown, text))
          .environment(\.nodContentActions, actions)
          .environment(\.nodMarkdownStyle, style(isNarrow: isNarrow))
          .padding(.horizontal, isNarrow ? 18 : 32)
          .padding(.vertical, 22)
      }
      .task(id: "\(heading?.count ?? 0) \(page.section ?? "") \(page.lines?.lowerBound ?? 0)") {
        guard heading != nil || page.section != nil || page.lines != nil else { return }
        // The place exists only once the page has been laid out.
        await Task.yield()
        scroll.scrollTo(NodMarkdownView.targetID, anchor: UnitPoint(x: 0, y: 0.1))
      }
    }
    .onAppear { keep(markdown, text, isNarrow) }
    .onChange(of: text) { keep(markdown, text, isNarrow) }
    .onChange(of: isNarrow) { keep(markdown, text, isNarrow) }
    .onChange(of: page.lines) { keep(markdown, text, isNarrow) }
  }

  private func keep(_ markdown: NodMarkdown, _ text: String, _ isNarrow: Bool) {
    parsed = Parsed(text: text, isNarrow: isNarrow, lines: page.lines, markdown: markdown)
  }

  private func style(isNarrow: Bool) -> NodMarkdownStyle { NodMarkdownStyle(isNarrow: isNarrow) }

  private func markdown(_ text: String, isNarrow: Bool) -> NodMarkdown {
    if let parsed, parsed.text == text, parsed.isNarrow == isNarrow, parsed.lines == page.lines {
      return parsed.markdown
    }
    var files = facts
    files.changes = []
    let markdown = NodMarkdown(text, style: style(isNarrow: isNarrow), files: files)
    return page.lines.map { markdown.marking(lines: $0, of: text) } ?? markdown
  }

  private func target(in markdown: NodMarkdown, _ text: String) -> NodMarkdownView.Target? {
    if let section = heading?.name ?? page.section {
      return markdown.place(ofHeading: section)
    }
    return page.lines.flatMap { markdown.place(ofLines: $0, in: text) }
      .map { NodMarkdownView.Target(block: $0.block, character: $0.range.location) }
  }
}

extension NodMarkdown {
  func place(ofHeading name: String) -> NodMarkdownView.Target? {
    let anchor = NodDocument.anchor(name)
    for (index, block) in blocks.enumerated() {
      if case .prose(let text) = block.content, let place = text.nodHeading(anchor) {
        return NodMarkdownView.Target(block: index, character: place)
      }
    }
    return nil
  }

  /// The paragraph that source lines became. Drawing Markdown loses the line numbers, so the
  /// words of the first line that has any are looked for.
  func place(ofLines lines: ClosedRange<Int>, in source: String) -> (block: Int, range: NSRange)? {
    let all = source.components(separatedBy: "\n")
    guard lines.lowerBound <= all.count else { return nil }
    let style = NodMarkdownStyle()
    for line in all[(lines.lowerBound - 1)..<min(lines.upperBound, all.count)] {
      guard case .prose(let drawn)? = NodMarkdown(line, style: style).blocks.first?.content else {
        continue
      }
      let words = String(
        drawn.nodPlainText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
      guard words.count > 3 else { continue }
      for (index, block) in blocks.enumerated() {
        guard case .prose(let text) = block.content else { continue }
        let found = (text.string as NSString).range(of: words)
        if found.location != NSNotFound {
          return (index, (text.string as NSString).paragraphRange(for: found))
        }
      }
    }
    return nil
  }

  func marking(lines: ClosedRange<Int>, of source: String) -> NodMarkdown {
    guard let place = place(ofLines: lines, in: source),
      case .prose(let text) = blocks[place.block].content
    else { return self }
    let marked = NSMutableAttributedString(attributedString: text)
    marked.addAttribute(.nodMarked, value: true, range: place.range)
    var copy = self
    copy.blocks[place.block].content = .prose(marked)
    return copy
  }
}

/// Two or three choices in one quiet box.
struct SideSegments: View {
  let titles: [String]
  let selected: Int
  let onSelect: (Int) -> Void

  var body: some View {
    HStack(spacing: 0) {
      ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
        Button {
          onSelect(index)
        } label: {
          Text(title)
            .font(.system(size: 12.5))
            .foregroundStyle(index == selected ? NodStyle.ink : NodStyle.secondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
              RoundedRectangle(cornerRadius: 5)
                .fill(index == selected ? NodTokens.Palette.surfaceControl : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(index == selected ? .isSelected : [])
      }
    }
    .padding(2)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(NodTokens.Palette.surfaceRaised))
  }
}

/// A whole file with its line numbers. AppKit lays out only what is on screen.
struct SideSourceView: NSViewRepresentable {
  let text: String
  let language: String
  let lines: ClosedRange<Int>?
  let links: NodLinkHandler

  final class Coordinator {
    var text: String?
    var lines: ClosedRange<Int>?
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    let view = NodTextView.make()
    view.isVerticallyResizable = true
    view.isHorizontallyResizable = true
    view.maxSize = NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude)
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.size = NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude)
    view.layoutManager?.allowsNonContiguousLayout = true
    view.textContainerInset = NSSize(width: 14, height: 12)
    scroll.documentView = view
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let view = scroll.documentView as? NodTextView else { return }
    view.links = links
    let kept = context.coordinator
    guard kept.text != text || kept.lines != lines else { return }
    let moves = kept.text == nil || kept.lines != lines
    (kept.text, kept.lines) = (text, lines)
    let drawn = Self.attributed(text, language: language, lines: lines)
    view.textStorage?.setAttributedString(drawn.text)
    guard moves, let place = drawn.place else { return }
    DispatchQueue.main.async {
      view.scrollRangeToVisible(NSRange(location: place, length: 0))
      guard let manager = view.layoutManager else { return }
      let glyph = manager.glyphIndexForCharacter(at: place)
      let top = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
      scroll.contentView.scroll(to: NSPoint(x: 0, y: max(top - scroll.bounds.height / 3, 0)))
      scroll.reflectScrolledClipView(scroll.contentView)
    }
  }

  static func attributed(_ source: String, language: String, lines: ClosedRange<Int>?)
    -> (text: NSAttributedString, place: Int?)
  {
    let style = NodMarkdownStyle()
    let base = NodCodeBlock.attributes(style, colour: NodInk.body)
    let coloured = NSMutableAttributedString(string: source, attributes: base)
    if source.utf8.count < 300_000 { NodCodeColours.colour(coloured, language: language) }
    let whole = source as NSString
    let result = NSMutableAttributedString()
    var gutter = base
    gutter[.foregroundColor] = NodInk.quiet
    gutter[.nodCopyAs] = ""
    var ranges: [NSRange] = []
    whole.enumerateSubstrings(
      in: NSRange(location: 0, length: whole.length),
      options: [.byLines, .substringNotRequired]
    ) { _, _, range, _ in ranges.append(range) }
    let digits = max(String(ranges.count).count, 2)
    var place: Int?
    for (index, range) in ranges.enumerated() {
      let number = String(index + 1)
      let start = result.length
      result.append(
        NSAttributedString(
          string: String(repeating: " ", count: digits - number.count) + number + "   ",
          attributes: gutter))
      result.append(coloured.attributedSubstring(from: range))
      if lines?.contains(index + 1) == true {
        place = place ?? start
        // Tinted, not selected: every colour of code is readable on it.
        result.addAttribute(
          .nodLineFill, value: NSColor(NodTokens.Palette.surfaceTinted),
          range: NSRange(location: start, length: result.length - start))
        result.addAttribute(
          .foregroundColor, value: NodInk.body, range: NSRange(location: start, length: digits))
      }
    }
    return (result, place)
  }
}
