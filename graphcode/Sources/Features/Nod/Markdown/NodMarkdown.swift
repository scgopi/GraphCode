import AppKit

/// A reply's Markdown as the blocks the chat draws. Text that follows text stays in one
/// block, so a selection runs across headings, paragraphs, lists and quotes.
struct NodMarkdown: Equatable {
  /// What a block begins or ends with, which decides the space between two of them.
  enum Element: Equatable {
    case heading(Int)
    case paragraph, list, quote, table, code, image, rule
  }

  enum Content: Equatable {
    case prose(NSAttributedString)
    case code(NodCodeBlock)
    case table(NodTable)
    case images([NodPicture])
    case rule
  }

  struct Block: Equatable {
    var content: Content
    var first: Element
    var last: Element
    /// How far in a list or quote holds it.
    var indent: CGFloat = 0
  }

  var blocks: [Block]

  init(
    _ text: String, style: NodMarkdownStyle, isLive: Bool = false, keepsLineBreaks: Bool = false,
    ink: NSColor = NodInk.body, files: NodFileFacts = NodFileFacts()
  ) {
    let source = NodMarkdownSource.prepare(text, isLive: isLive, keepsLineBreaks: keepsLineBreaks)
    guard
      let parsed = try? AttributedString(
        markdown: source,
        options: .init(
          allowsExtendedAttributes: false, interpretedSyntax: .full,
          failurePolicy: .returnPartiallyParsedIfPossible))
    else {
      let plain = NSAttributedString(
        string: text,
        attributes: [
          .font: style.body.nsFont, .foregroundColor: ink,
          .paragraphStyle: NSAttributedString.nodParagraph(style.body),
        ])
      blocks = [Block(content: .prose(plain), first: .paragraph, last: .paragraph)]
      return
    }
    var builder = NodMarkdownBuilder(style: style, ink: ink, files: files)
    for run in parsed.runs {
      builder.add(String(parsed[run.range].characters), run)
    }
    blocks = builder.finish()
    if isLive { markOpenEnd(style: style) }
  }

  static func gap(from previous: Element, to next: Element) -> CGFloat {
    switch next {
    case .heading(1): return NodTokens.Space.xxxl
    case .heading(2): return previous == .rule ? 32 : NodTokens.Space.xxl
    case .heading: return NodTokens.Space.xl
    case .rule: return 34
    case .code, .image: return previous.isHeading ? NodTokens.Space.m : NodTokens.Space.l
    case .table: return NodTokens.Space.l
    case .quote: return previous.isHeading ? 10 : 22
    case .list, .paragraph: break
    }
    switch previous {
    case .heading(2): return NodTokens.Space.s
    case .heading: return 10
    case .rule: return 32
    case .quote: return 22
    case .code, .table, .image: return next == .list ? NodTokens.Space.l : 24
    case .paragraph: return next == .list ? 10 : NodTokens.Space.m
    case .list: return NodTokens.Space.m
    }
  }

  /// The last block is still being written: it says so, and shows where.
  private mutating func markOpenEnd(style: NodMarkdownStyle) {
    guard let index = blocks.indices.last else { return }
    switch blocks[index].content {
    case .prose(let text):
      blocks[index].content = .prose(text.withCaret(in: style.body))
    case .code(let code):
      blocks[index].content = .code(
        NodCodeBlock(
          info: [code.language, code.file].compactMap(\.self).joined(separator: " "),
          source: code.source, style: style, isOpen: true))
    case .table(var table):
      table.isOpen = true
      if let row = table.rows.indices.last {
        let filled = table.rows[row].lastIndex { $0.length > 0 } ?? 0
        table.rows[row][filled] = table.rows[row][filled].withCaret(in: style.cell)
      }
      blocks[index].content = .table(table)
    case .images, .rule: break
    }
  }
}

extension NodMarkdown.Element {
  var isHeading: Bool { if case .heading = self { return true } else { return false } }
}

/// Turns Foundation's runs, each carrying the blocks it sits in, back into those blocks.
struct NodMarkdownBuilder {
  typealias Run = AttributedString.Runs.Run
  typealias Intent = PresentationIntent.IntentType

  let style: NodMarkdownStyle
  let ink: NSColor
  let files: NodFileFacts

  private var blocks: [NodMarkdown.Block] = []
  private var prose = NSMutableAttributedString()
  private var proseFirst: NodMarkdown.Element?
  private var proseLast: NodMarkdown.Element?
  private var paragraphID: Int?
  private var paragraphAttributes: [NSAttributedString.Key: Any] = [:]
  private var paragraphIsDone = false
  private var startedItems: Set<Int> = []
  private var itemID: Int?
  /// Images seen since the paragraph began, while it holds nothing else.
  private var images: [(picture: NodPicture, address: String)] = []
  private var table: (id: Int, value: NodTable, filled: Int)?

  init(style: NodMarkdownStyle, ink: NSColor, files: NodFileFacts) {
    self.files = files
    self.style = style
    self.ink = ink
  }

  mutating func add(_ text: String, _ run: Run) {
    let intents = run.presentationIntent?.components ?? []
    if let tableIntent = intents.first(where: {
      if case .table = $0.kind { return true } else { return false }
    }) {
      addCell(text, run, intents, tableIntent)
      return
    }
    closeTable()
    switch intents.first?.kind {
    case .codeBlock(let hint):
      closeProse()
      let source = text.hasSuffix("\n") ? String(text.dropLast()) : text
      let info = hint == "<none>" || hint?.isEmpty == true ? nil : hint
      blocks.append(
        NodMarkdown.Block(
          content: .code(NodCodeBlock(info: info, source: source, style: style)), first: .code,
          last: .code, indent: Place(intents, style: style).indent))
    case .thematicBreak:
      closeProse()
      blocks.append(NodMarkdown.Block(content: .rule, first: .rule, last: .rule))
    case nil:
      addHTML(text)
    default:
      addProse(text, run, intents)
    }
  }

  mutating func finish() -> [NodMarkdown.Block] {
    closeTable()
    closeProse()
    return blocks
  }

  // MARK: Text

  private mutating func closeProse() {
    flushImages()
    if prose.length > 0, let first = proseFirst, let last = proseLast {
      blocks.append(NodMarkdown.Block(content: .prose(prose), first: first, last: last))
    }
    prose = NSMutableAttributedString()
    proseFirst = nil
    proseLast = nil
    paragraphID = nil
    itemID = nil
  }

  private mutating func flushImages() {
    guard !images.isEmpty else { return }
    var shown = images.map(\.picture)
    images = []
    if prose.length > 0 { closeProse() }
    if case .images(let earlier) = blocks.last?.content, !NodPicture.arePair(earlier),
      !NodPicture.arePair(shown)
    {
      blocks.removeLast()
      shown = earlier + shown
    }
    // A before and an after stay together, whatever came in front of them.
    if shown.count > 2, NodPicture.arePair(shown.suffix(2)) {
      addPictures(Array(shown.dropLast(2)))
      shown = shown.suffix(2)
    }
    addPictures(shown)
  }

  private mutating func addPictures(_ pictures: [NodPicture]) {
    blocks.append(NodMarkdown.Block(content: .images(pictures), first: .image, last: .image))
  }

  private mutating func addProse(_ text: String, _ run: Run, _ intents: [Intent]) {
    let place = Place(intents, style: style)
    if paragraphID != intents.first?.identity {
      flushImages()
      paragraphID = intents.first?.identity
      paragraphIsDone = false
    }
    let isBlank = text.allSatisfy(\.isWhitespace)
    if !paragraphIsDone {
      if let url = run.imageURL {
        // Without words Foundation leaves a stand-in character.
        let alt = text == "\u{FFFC}" ? "" : text
        images.append(
          (files.picture(alt: alt, address: url.relativeString), url.relativeString))
        return
      }
      if isBlank { return }
      if !images.isEmpty { inlineImages(place) }
      begin(place)
    }
    append(text, run, place)
  }

  /// A picture inside a sentence is shown as its words, which open it.
  private mutating func inlineImages(_ place: Place) {
    let pending = images
    images = []
    begin(place)
    for image in pending {
      var attributes = baseAttributes(place)
      attributes[.link] = image.address
      attributes[.foregroundColor] = NodInk.link
      attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
      let words = image.picture.alt.isEmpty ? image.picture.name : image.picture.alt
      prose.append(NSAttributedString(string: words + " ", attributes: attributes))
    }
  }

  private mutating func begin(_ place: Place) {
    guard !paragraphIsDone else { return }
    paragraphIsDone = true
    let element = place.element
    var before: CGFloat = 0
    if let last = proseLast {
      let isSameList = last == .list && element == .list
      before =
        isSameList
        ? (place.isFirst(in: itemID) ? 6 : 8)
        : NodMarkdown.gap(from: last, to: element)
      if last == .quote, element == .quote { before = NodTokens.Space.m }
      prose.append(NSAttributedString(string: "\n", attributes: lastAttributes))
    } else {
      proseFirst = element
    }
    proseLast = element
    itemID = place.item?.id

    let marker = place.item.flatMap { startedItems.insert($0.id).inserted ? $0 : nil }
    let text = place.textStyle(style)
    paragraphAttributes = [
      .paragraphStyle: NSAttributedString.nodParagraph(
        text, before: before, first: marker == nil ? place.indent : place.markerIndent,
        indent: place.indent, tab: marker == nil ? nil : place.indent)
    ]
    if place.quotes > 0 { paragraphAttributes[.nodQuote] = place.quotes }
    if case .heading(let level) = element { paragraphAttributes[.nodHeadingLevel] = level }
    if let marker {
      var attributes = baseAttributes(place)
      attributes[.foregroundColor] = NodInk.quiet
      attributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: text.size, weight: .regular)
      attributes[.nodCopyAs] = String(repeating: "  ", count: place.depth - 1) + marker.copied + " "
      prose.append(NSAttributedString(string: marker.shown + "\t", attributes: attributes))
    }
  }

  private var lastAttributes: [NSAttributedString.Key: Any] {
    guard prose.length > 0 else { return [:] }
    let dropped: Set<NSAttributedString.Key> = [
      .nodChip, .link, .nodCopyAs, .nodFile, .nodIcon, .cursor, .kern, .strikethroughStyle,
      .underlineStyle,
    ]
    return prose.attributes(at: prose.length - 1, effectiveRange: nil).filter {
      !dropped.contains($0.key)
    }
  }

  private func baseAttributes(_ place: Place) -> [NSAttributedString.Key: Any] {
    let text = place.textStyle(style)
    let colour =
      place.element.isHeading ? NodInk.strong : place.quotes > 0 ? NodInk.secondary : ink
    return paragraphAttributes.merging([.font: text.nsFont, .foregroundColor: colour]) { $1 }
  }

  private mutating func append(_ text: String, _ run: Run, _ place: Place) {
    var text = text
    if place.item != nil, prose.string.hasSuffix("\t") {
      let isTicked = text.lowercased().hasPrefix("[x] ")
      if isTicked || text.hasPrefix("[ ] ") {
        text = String(text.dropFirst(4))
        makeCheckbox(isTicked: isTicked)
      }
    }
    let piece = inline(
      text, run, base: baseAttributes(place), size: place.textStyle(style).size,
      isStrong: place.element.isHeading)
    prose.append(Self.marking(piece, from: text, run, at: prose.length))
  }

  /// The item's bullet becomes its box, and a finished item steps back.
  private mutating func makeCheckbox(isTicked: Bool) {
    let marker = NSRange(location: prose.length - 2, length: 2)
    guard marker.location >= 0 else { return }
    prose.replaceCharacters(in: NSRange(location: marker.location, length: 1), with: "\u{2003}")
    prose.addAttributes(
      [.nodCheckbox: isTicked], range: NSRange(location: marker.location, length: 1))
    prose.addAttribute(.nodCopyAs, value: isTicked ? "- [x] " : "- [ ] ", range: marker)
    let old = prose.attribute(.paragraphStyle, at: marker.location, effectiveRange: nil)
    if let paragraph = (old as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
      let indent = paragraph.firstLineHeadIndent + Place.numberWidth * style.scale
      paragraph.headIndent = indent
      paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
      prose.addAttribute(.paragraphStyle, value: paragraph, range: marker)
      paragraphAttributes[.paragraphStyle] = paragraph
    }
  }
}

extension NodMarkdownBuilder {
  // MARK: Inline

  /// Tags that only style their text, which the chat leaves out rather than print.
  private static let quietTags: Set<String> = [
    "kbd", "b", "i", "em", "strong", "u", "sub", "sup", "span", "p", "div", "details", "summary",
    "center", "a", "small", "code", "font", "mark", "ins", "abbr", "br",
  ]

  func inline(
    _ text: String, _ run: Run, base: [NSAttributedString.Key: Any], size: CGFloat,
    isStrong: Bool = false, weight: NSFont.Weight = .regular
  ) -> NSAttributedString {
    let intent = run.inlinePresentationIntent ?? []
    var attributes = base
    if intent.contains(.softBreak) { return NSAttributedString(string: " ", attributes: base) }
    if intent.contains(.lineBreak) {
      return NSAttributedString(string: "\u{2028}", attributes: base)
    }
    if intent.contains(.inlineHTML) {
      switch Self.meaning(ofTag: text) {
      case .lineBreak: return NSAttributedString(string: "\u{2028}", attributes: base)
      case .nothing: return NSAttributedString()
      case .words: break
      }
    }
    let isBold = isStrong || intent.contains(.stronglyEmphasized)
    if isBold, attributes[.foregroundColor] as? NSColor == NodInk.body {
      attributes[.foregroundColor] = NodInk.strong
    }
    if intent.contains(.strikethrough) {
      attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      attributes[.foregroundColor] = NodInk.secondary
    }
    if intent.contains(.code) {
      if run.link == nil, let file = files.find(code: text) {
        return .nodFileChip(
          file, text: text, project: files.project, base: attributes, size: size, isBold: isBold)
      }
      return Self.chip(text, base: attributes, size: size, isBold: isBold)
    }
    if isBold || intent.contains(.emphasized) || weight != .regular {
      var font = NSFont.systemFont(ofSize: size, weight: isBold ? .semibold : weight)
      if intent.contains(.emphasized) {
        font =
          NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font
      }
      attributes[.font] = font
    }
    if let address = run.link?.relativeString ?? run.imageURL?.relativeString {
      return NodLinkText.make(text, address: address, attributes: attributes, facts: files)
    }
    return NSAttributedString(string: text, attributes: attributes)
  }

  static func chip(
    _ text: String, base: [NSAttributedString.Key: Any], size: CGFloat, isBold: Bool = false
  ) -> NSAttributedString {
    let codeSize = max(
      NodTokens.Typography.smallest, size * NodTokens.Typography.inlineCodeScale)
    var attributes = base
    attributes[.font] = NSFont.monospacedSystemFont(
      ofSize: codeSize, weight: isBold ? .semibold : .regular)
    attributes[.foregroundColor] = NodInk.strong
    attributes[.nodChip] = text
    let result = NSMutableAttributedString(attributedString: chipPadding(attributes))
    result.append(NSAttributedString(string: text, attributes: attributes))
    result.append(chipPadding(attributes))
    return result
  }

  /// Room at each end of a chip. A no-break space, so a line never ends between the two.
  static func chipPadding(
    _ attributes: [NSAttributedString.Key: Any], copiedAs copy: String = ""
  ) -> NSAttributedString {
    let pad = "\u{202F}"
    var attributes = attributes
    attributes[.nodCopyAs] = copy
    let width = (pad as NSString).size(withAttributes: [.font: attributes[.font] as Any]).width
    attributes[.kern] = NodTokens.Radius.chip - width
    return NSAttributedString(string: pad, attributes: attributes)
  }

  // MARK: HTML

  enum TagMeaning { case lineBreak, nothing, words }

  static func meaning(ofTag text: String) -> TagMeaning {
    let tag = text.lowercased().drop { $0 == "<" || $0 == "/" }.prefix(while: \.isLetter)
    if tag == "br" { return .lineBreak }
    return text.hasPrefix("<!--") || quietTags.contains(String(tag)) ? .nothing : .words
  }

  /// What a piece of HTML says once the tags the chat does not draw are gone.
  static func words(ofHTML text: String) -> String {
    var plain = text
    for tag in quietTags.union([
      "img", "table", "tr", "td", "th", "tbody", "thead", "ul", "li",
    ]) {
      plain = plain.replacingOccurrences(
        of: "</?\(tag)(\\s[^>]*)?/?>", with: "", options: [.regularExpression, .caseInsensitive])
    }
    plain = plain.replacingOccurrences(
      of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
    return plain.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private mutating func addHTML(_ text: String) {
    let plain = Self.words(ofHTML: text)
    guard !plain.isEmpty else { return }
    let place = Place([], style: style)
    paragraphIsDone = false
    paragraphID = nil
    begin(place)
    prose.append(
      NSAttributedString(
        string: plain.replacingOccurrences(of: "\n", with: "\u{2028}"),
        attributes: baseAttributes(place)))
  }
}

extension NodMarkdownBuilder {
  // MARK: Tables

  private mutating func closeTable() {
    guard var value = table?.value else { return }
    table = nil
    for column in value.columns.indices {
      if value.columns[column].alignment == .left, value.isNumeric(column) {
        value.columns[column].alignment = .right
      }
      dropLoneChips(&value, column)
      if NodStatusWord.isStatus(value.columns[column].title) {
        for row in value.rows.indices {
          value.rows[row][column] = NodStatusWord.marking(value.rows[row][column])
        }
      }
    }
    blocks.append(NodMarkdown.Block(content: .table(value), first: .table, last: .table))
  }

  /// A column that is all code reads as a list of names, and needs no chips.
  private func dropLoneChips(_ table: inout NodTable, _ column: Int) {
    let cells = table.rows.map { $0[column] }.filter { $0.length > 0 }
    let isAllCode = cells.allSatisfy { cell in
      var range = NSRange()
      let chip = cell.attribute(
        .nodChip, at: 0, longestEffectiveRange: &range,
        in: NSRange(location: 0, length: cell.length))
      return chip != nil && range.length == cell.length
        && cell.attribute(.nodFile, at: 0, effectiveRange: nil) == nil
    }
    guard isAllCode, cells.count > 1 else { return }
    for row in table.rows.indices where table.rows[row][column].length > 2 {
      let cell = NSMutableAttributedString(
        attributedString: table.rows[row][column].attributedSubstring(
          from: NSRange(location: 1, length: table.rows[row][column].length - 2)))
      let whole = NSRange(location: 0, length: cell.length)
      cell.removeAttribute(.nodChip, range: whole)
      if column > 0 { cell.addAttribute(.foregroundColor, value: NodInk.body, range: whole) }
      table.rows[row][column] = cell
    }
  }

  private mutating func addCell(
    _ text: String, _ run: Run, _ intents: [Intent], _ tableIntent: Intent
  ) {
    if table?.id != tableIntent.identity {
      closeTable()
      closeProse()
      guard case .table(let columns) = tableIntent.kind else { return }
      let value = NodTable(
        columns: columns.map { column in
          let alignment: NSTextAlignment =
            column.alignment == .right ? .right : column.alignment == .center ? .center : .left
          return NodTable.Column(title: NSAttributedString(), alignment: alignment)
        }, rows: [])
      table = (tableIntent.identity, value, 0)
    }
    guard var value = table?.value else { return }
    var column = 0
    var row: Int?
    for intent in intents {
      if case .tableCell(let index) = intent.kind { column = index }
      // The header is row 0, and the body starts at 1.
      if case .tableRow(let index) = intent.kind { row = index - 1 }
    }
    guard value.columns.indices.contains(column) else { return }
    if let row {
      while value.rows.count <= row {
        value.rows.append(Array(repeating: NSAttributedString(), count: value.columns.count))
      }
      let base = cellAttributes(isFirst: column == 0)
      let piece =
        run.imageURL.flatMap { cellPicture(text, $0.relativeString, base) }
        ?? inline(
          text, run, base: base, size: style.cell.size, weight: column == 0 ? .medium : .regular)
      value.rows[row][column] = adding(piece, from: text, run, to: value.rows[row][column])
    } else {
      let base: [NSAttributedString.Key: Any] = [
        .font: style.header.nsFont, .foregroundColor: NodInk.secondary,
        .paragraphStyle: NSAttributedString.nodParagraph(style.header),
      ]
      let piece = inline(text, run, base: base, size: style.header.size, weight: .semibold)
      value.columns[column].title = adding(
        piece, from: text, run, to: value.columns[column].title)
    }
    table?.value = value
  }

  private func adding(
    _ piece: NSAttributedString, from text: String, _ run: Run, to cell: NSAttributedString
  ) -> NSAttributedString {
    guard piece.length > 0 else { return cell }
    return cell.nodAppending(Self.marking(piece, from: text, run, at: cell.length))
  }

  /// The piece with the Markdown it was drawn from.
  private static func marking(
    _ piece: NSAttributedString, from text: String, _ run: Run, at place: Int
  ) -> NSAttributedString {
    var source = NodCellSource(order: place, text: text)
    source.intent = run.inlinePresentationIntent ?? []
    source.address = run.link?.relativeString ?? run.imageURL?.relativeString
    source.isImage = run.imageURL != nil
    if source.isImage, text == "\u{FFFC}" { source.text = "" }
    if source.intent.contains(.inlineHTML), meaning(ofTag: text) == .lineBreak {
      source.intent = .lineBreak
    }
    let marked = NSMutableAttributedString(attributedString: piece)
    marked.addAttribute(
      .nodCellSource, value: source, range: NSRange(location: 0, length: marked.length))
    return marked
  }

  /// In a cell a picture is at most 40 points tall, and a click opens it.
  private func cellPicture(
    _ alt: String, _ address: String, _ base: [NSAttributedString.Key: Any]
  ) -> NSAttributedString? {
    let picture = files.picture(alt: alt, address: address)
    guard case .file(let path) = picture.source, let points = picture.points,
      let image = NodPicture.read(path, longestSide: 320)
    else { return nil }
    let scale = min(40 / points.height, 160 / points.width, 1)
    let attachment = NSTextAttachment()
    let size = NSSize(width: points.width * scale, height: points.height * scale)
    attachment.image = NSImage(cgImage: image, size: size)
    attachment.bounds = NSRect(origin: NSPoint(x: 0, y: -4), size: size)
    let result = NSMutableAttributedString(attachment: attachment)
    var attributes = base
    let paragraph = NSMutableParagraphStyle()
    paragraph.paragraphSpacingBefore = 4
    attributes[.paragraphStyle] = paragraph
    attributes[.nodFile] = URL(fileURLWithPath: path).absoluteString
    attributes[.nodCopyAs] = "![\(alt)](\(address))"
    result.addAttributes(attributes, range: NSRange(location: 0, length: result.length))
    return result
  }

  private func cellAttributes(isFirst: Bool) -> [NSAttributedString.Key: Any] {
    [
      .font: style.cell.nsFont, .foregroundColor: isFirst ? NodInk.strong : NodInk.body,
      .paragraphStyle: NSAttributedString.nodParagraph(style.cell),
    ]
  }

  // MARK: Where a paragraph sits

  /// The lists and quotes around a paragraph, as indents and a marker.
  struct Place {
    struct Item {
      var id: Int
      var shown: String
      var copied: String
    }

    static let numberWidth: CGFloat = 28
    static let bulletWidth: CGFloat = 20
    static let quoteWidth: CGFloat = 20

    var element = NodMarkdown.Element.paragraph
    var quotes = 0
    var depth = 0
    var indent: CGFloat = 0
    var markerIndent: CGFloat = 0
    var item: Item?

    init(_ intents: [Intent], style: NodMarkdownStyle) {
      var isInItem = false
      for (index, intent) in intents.enumerated().reversed() {
        switch intent.kind {
        case .blockQuote:
          quotes += 1
          indent += Self.quoteWidth
        case .listItem(let ordinal):
          var isOrdered = false
          if intents.indices.contains(index + 1), case .orderedList = intents[index + 1].kind {
            isOrdered = true
          }
          depth += 1
          markerIndent = indent
          let digits = CGFloat(max(String(ordinal).count - 2, 0)) * 9
          indent += (isOrdered ? Self.numberWidth + digits : Self.bulletWidth) * style.scale
          item = Item(
            id: intent.identity, shown: isOrdered ? "\(ordinal)." : "•",
            copied: isOrdered ? "\(ordinal)." : "-")
          isInItem = true
        case .header(let level):
          element = .heading(level)
        default: break
        }
      }
      if case .heading = element { return }
      element = isInItem ? .list : quotes > 0 ? .quote : .paragraph
    }

    func isFirst(in previous: Int?) -> Bool { previous != item?.id }

    func textStyle(_ style: NodMarkdownStyle) -> NodTokens.TextStyle {
      if case .heading(let level) = element { return style.heading(level) }
      return style.body
    }
  }
}

extension NSAttributedString {
  func nodAppending(_ other: NSAttributedString) -> NSAttributedString {
    let result = NSMutableAttributedString(attributedString: self)
    result.append(other)
    return result
  }
}
