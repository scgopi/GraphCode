import AppKit

/// The sizes one answer is set in. A pane under 700 points reads one size smaller, and the
/// person's own text size moves everything together.
struct NodMarkdownStyle: Hashable, Sendable {
  var isNarrow = false
  var scale: CGFloat = 1

  static let bodyRange: ClosedRange<CGFloat> = 12...24

  private func scaled(_ style: NodTokens.TextStyle) -> NodTokens.TextStyle {
    var style = style
    style.size *= scale
    style.lineHeight = (style.lineHeight * scale).rounded()
    return style
  }

  var body: NodTokens.TextStyle {
    scaled(isNarrow ? NodTokens.Typography.bodyNarrow : NodTokens.Typography.body)
  }
  var code: NodTokens.TextStyle { scaled(NodTokens.Typography.code) }
  var cell: NodTokens.TextStyle { scaled(NodTokens.Typography.tableCell) }
  var header: NodTokens.TextStyle { scaled(NodTokens.Typography.tableHeader) }

  func heading(_ level: Int) -> NodTokens.TextStyle {
    switch level {
    case 1: return scaled(NodTokens.Typography.heading1)
    case 2: return scaled(NodTokens.Typography.heading2)
    default: return scaled(NodTokens.Typography.heading3)
    }
  }
}

enum NodInk {
  static let strong = NSColor(NodTokens.Palette.textStrong)
  static let body = NSColor(NodTokens.Palette.textBody)
  static let secondary = NSColor(NodTokens.Palette.textSecondary)
  static let quiet = NSColor(NodTokens.Palette.textQuiet)
  static let link = NSColor(NodTokens.Palette.textLink)
  static let added = NSColor(NodTokens.Palette.textAdded)
  static let removed = NSColor(NodTokens.Palette.textRemoved)
  static let keyword = NSColor(NodTokens.Palette.codeKeyword)
  static let string = NSColor(NodTokens.Palette.codeString)
  static let type = NSColor(NodTokens.Palette.codeType)
  static let ground = NSColor(NodTokens.Palette.surfaceGround)
  static let raised = NSColor(NodTokens.Palette.surfaceRaised)
  static let menu = NSColor(NodTokens.Palette.surfaceMenu)
  static let selected = NSColor(NodTokens.Palette.surfaceSelected)
  /// A cell keeps the colours of its words, and a link is too faint on `selected`.
  static let selectedCell = NSColor(NodTokens.Palette.surfaceTinted)
  static let addedFill = NSColor(NodTokens.Palette.surfaceAdded)
  static let removedFill = NSColor(NodTokens.Palette.surfaceRemoved)
  static let line = NSColor(NodTokens.Palette.lineQuiet)
  static let lineStrong = NSColor(NodTokens.Palette.lineStrong)
}

extension NSAttributedString.Key {
  /// Inline code: a rounded chip is drawn behind it, and a short one never breaks.
  static let nodChip = NSAttributedString.Key("nodChip")
  /// How deep in quotes a paragraph is, for the bars at its left.
  static let nodQuote = NSAttributedString.Key("nodQuote")
  /// The file a chip opens, as an address.
  static let nodFile = NSAttributedString.Key("nodFile")
  /// Room for an icon, by its symbol's name.
  static let nodIcon = NSAttributedString.Key("nodIcon")
  /// Room for the icon of a `NodStatusWord`.
  static let nodStatus = NSAttributedString.Key("nodStatus")
  /// A to-do item's box: whether it is ticked.
  static let nodCheckbox = NSAttributedString.Key("nodCheckbox")
  /// The block that marks where text is still arriving.
  static let nodCaret = NSAttributedString.Key("nodCaret")
  /// A colour filled behind the whole line, for a diff.
  static let nodLineFill = NSAttributedString.Key("nodLineFill")
  static let nodMarked = NSAttributedString.Key("nodMarked")
  /// The level of the heading a paragraph is.
  static let nodHeadingLevel = NSAttributedString.Key("nodHeadingLevel")
  /// The `NodCellSource` a piece of a cell was drawn from.
  static let nodCellSource = NSAttributedString.Key("nodCellSource")
  /// What a copy takes instead of the characters on screen.
  static let nodCopyAs = NSAttributedString.Key("nodCopyAs")
}

extension NSAttributedString {
  static func nodParagraph(
    _ style: NodTokens.TextStyle, before: CGFloat = 0, first: CGFloat = 0, indent: CGFloat = 0,
    tab: CGFloat? = nil, alignment: NSTextAlignment = .natural
  ) -> NSParagraphStyle {
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = style.lineHeight
    paragraph.maximumLineHeight = style.lineHeight
    paragraph.paragraphSpacingBefore = before
    paragraph.firstLineHeadIndent = first
    paragraph.headIndent = indent
    paragraph.alignment = alignment
    paragraph.tabStops = tab.map { [NSTextTab(textAlignment: .left, location: $0)] } ?? []
    return paragraph
  }

  /// What a copy of `range` puts on the clipboard.
  func nodCopied(_ range: NSRange) -> NSAttributedString {
    let result = NSMutableAttributedString()
    enumerateAttributes(in: range) { attributes, piece, _ in
      if let replacement = attributes[.nodCopyAs] as? String {
        // One marker can span several runs, and is copied once.
        var whole = NSRange()
        _ = attribute(.nodCopyAs, at: piece.location, longestEffectiveRange: &whole, in: range)
        if whole.location == piece.location {
          result.append(NSAttributedString(string: replacement, attributes: attributes))
        }
      } else {
        result.append(attributedSubstring(from: piece))
      }
    }
    return result
  }

  /// Where the heading with this anchor begins.
  func nodHeading(_ anchor: String) -> Int? {
    let string = string as NSString
    var found: Int?
    string.enumerateSubstrings(
      in: NSRange(location: 0, length: string.length), options: .byParagraphs
    ) { line, range, _, stop in
      guard range.length > 0, let line, NodDocument.anchor(line) == anchor,
        let font = self.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont,
        font.fontDescriptor.symbolicTraits.contains(.bold)
      else { return }
      found = range.location
      stop.pointee = true
    }
    return found
  }

  /// Where each file and link begins.
  var nodAddresses: [Int] {
    var found: [Int] = []
    var last: String?
    enumerateAttributes(in: NSRange(location: 0, length: length)) { _, range, _ in
      let address = nodAddress(at: range.location)
      if let address, address != last { found.append(range.location) }
      last = address
    }
    return found
  }

  func nodAddress(at index: Int) -> String? {
    guard index >= 0, index < length else { return nil }
    let attributes = attributes(at: index, effectiveRange: nil)
    return attributes[.nodFile] as? String ?? NodLink.address(in: attributes[.link])
  }

  var nodPlainText: String { nodCopied(NSRange(location: 0, length: length)).string }
}
