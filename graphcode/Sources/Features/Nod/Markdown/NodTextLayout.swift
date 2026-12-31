import AppKit

/// Draws what plain text attributes cannot: code chips, quote bars, to-do boxes, the block
/// where text is arriving, and full-width diff lines.
///
/// This is TextKit 1 on purpose. All of the above, the chips that never break and the exact
/// line heights come from this one class, on every macOS the app supports.
final class NodLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
  static let shortChip = 48

  override init() {
    super.init()
    delegate = self
    usesFontLeading = false
  }

  required init?(coder: NSCoder) { nil }

  // MARK: Layout

  /// Centres each line's text in the design's line height, whatever fonts are on it.
  // swiftlint:disable:next function_parameter_count
  func layoutManager(
    _ manager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
    lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>,
    baselineOffset: UnsafeMutablePointer<CGFloat>, in container: NSTextContainer,
    forGlyphRange glyphs: NSRange
  ) -> Bool {
    guard let storage = textStorage, storage.length > 0 else { return false }
    let character = min(characterIndexForGlyph(at: glyphs.location), storage.length - 1)
    guard
      let paragraph = storage.attribute(.paragraphStyle, at: character, effectiveRange: nil)
        as? NSParagraphStyle, paragraph.maximumLineHeight > 0
    else { return false }
    let last = min(characterIndexForGlyph(at: max(NSMaxRange(glyphs) - 1, 0)), storage.length - 1)
    var font: NSFont?
    storage.enumerateAttributes(
      in: NSRange(location: character, length: max(last - character + 1, 1))
    ) { attributes, _, _ in
      guard let next = attributes[.font] as? NSFont else { return }
      if font == nil || (attributes[.nodChip] == nil && next.pointSize >= (font?.pointSize ?? 0)) {
        font = next
      }
    }
    guard let font else { return false }
    // A picture stands on the line the system made for it.
    if storage.containsAttachments(in: NSRange(location: character, length: last - character + 1)) {
      return false
    }
    let line = paragraph.maximumLineHeight
    let top = max(rect.pointee.height - max(line, rect.pointee.height > line ? line : 0), 0)
    baselineOffset.pointee =
      top + ((line + font.ascender + font.descender) / 2).rounded(.toNearestOrAwayFromZero)
    return true
  }

  /// A short command is never split over two lines.
  func layoutManager(
    _ manager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt index: Int
  ) -> Bool {
    guard let storage = textStorage, index > 0, index < storage.length else { return true }
    if storage.attribute(.nodIcon, at: index - 1, effectiveRange: nil) != nil { return false }
    var range = NSRange()
    guard
      storage.attribute(
        .nodChip, at: index, longestEffectiveRange: &range,
        in: NSRange(location: 0, length: storage.length)) != nil
    else { return true }
    return index == range.location || range.length > Self.shortChip
  }

  // MARK: Drawing

  override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
    guard let storage = textStorage else { return }
    let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    storage.enumerateAttribute(.nodLineFill, in: characters) { value, range, _ in
      guard let colour = value as? NSColor else { return }
      colour.setFill()
      eachLine(range) { rect, _ in
        NSRect(
          x: 0, y: rect.minY + origin.y, width: 100_000, height: rect.height
        ).fill()
      }
    }
    storage.enumerateAttribute(.nodMarked, in: characters) { value, range, _ in
      if value != nil { drawMark(range, origin: origin) }
    }
    storage.enumerateAttribute(.nodQuote, in: characters) { value, range, _ in
      guard let depth = value as? Int else { return }
      drawQuoteBars(range, depth: depth, origin: origin)
    }
    super.drawBackground(forGlyphRange: glyphs, at: origin)
    storage.enumerateAttribute(.nodChip, in: characters) { value, range, _ in
      if value != nil { drawChip(range, origin: origin) }
    }
    storage.enumerateAttribute(.nodCheckbox, in: characters) { value, range, _ in
      if let isTicked = value as? Bool { drawCheckbox(range, isTicked: isTicked, origin: origin) }
    }
    storage.enumerateAttribute(.nodIcon, in: characters) { value, range, _ in
      if let symbol = value as? String { drawIcon(range, symbol, origin: origin) }
    }
    storage.enumerateAttribute(.nodStatus, in: characters) { value, range, _ in
      if let status = value as? NodStatusWord { drawStatus(range, status, origin: origin) }
    }
    storage.enumerateAttribute(.nodCaret, in: characters) { value, range, _ in
      if value != nil { drawCaret(range, origin: origin) }
    }
  }

  /// AppKit greys a selection in every text but the one with the keyboard, and a selection
  /// over many of them would show in two colours.
  var isShared = false

  override func fillBackgroundRectArray(
    _ rects: UnsafePointer<NSRect>, count: Int, forCharacterRange range: NSRange, color: NSColor
  ) {
    if isShared, color != NodInk.selected { NodInk.selected.setFill() }
    super.fillBackgroundRectArray(rects, count: count, forCharacterRange: range, color: color)
  }

  private func eachLine(_ characters: NSRange, _ body: (NSRect, NSRange) -> Void) {
    let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
    var lines: [(NSRect, NSRange)] = []
    enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, line, _ in
      lines.append((rect, NSIntersectionRange(line, glyphs)))
    }
    for (rect, glyphs) in lines { body(rect, glyphs) }
  }

  /// The paragraph a link named, without the gap above it.
  private func drawMark(_ range: NSRange, origin: NSPoint) {
    var whole = NSRect.null
    eachLine(range) { rect, _ in whole = whole.union(rect) }
    guard !whole.isNull else { return }
    let style =
      textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
      as? NSParagraphStyle
    let gap = whole.minY > 0 ? style?.paragraphSpacingBefore ?? 0 : 0
    let box = NSRect(
      x: 0, y: whole.minY + gap - 4 + origin.y, width: whole.width, height: whole.height - gap + 8)
    NodInk.menu.setFill()
    NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
  }

  private func drawQuoteBars(_ range: NSRange, depth: Int, origin: NSPoint) {
    var top: CGFloat?
    var bottom: CGFloat = 0
    let spacing =
      (textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
      as? NSParagraphStyle)?.paragraphSpacingBefore ?? 0
    eachLine(range) { rect, _ in
      if top == nil { top = rect.minY + (rect.minY > 0 ? spacing : 0) }
      bottom = rect.maxY
    }
    guard let top else { return }
    NodInk.lineStrong.setFill()
    for level in 0..<depth {
      NSRect(
        x: origin.x + CGFloat(level) * NodMarkdownBuilder.Place.quoteWidth, y: origin.y + top,
        width: 2, height: bottom - top
      ).fill()
    }
  }

  private func drawChip(_ range: NSRange, origin: NSPoint) {
    guard let container = textContainers.first,
      let font = textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
    else { return }
    NodInk.menu.setFill()
    eachLine(range) { rect, glyphs in
      guard glyphs.length > 0 else { return }
      let bounds = boundingRect(forGlyphRange: glyphs, in: container)
      let baseline = rect.minY + location(forGlyphAt: glyphs.location).y
      let height = ceil(font.ascender - font.descender) + 4
      let top = baseline - font.ascender - 2
      NSBezierPath(
        roundedRect: NSRect(
          x: origin.x + bounds.minX, y: origin.y + top.rounded(), width: bounds.width,
          height: height),
        xRadius: NodTokens.Radius.chip, yRadius: NodTokens.Radius.chip
      ).fill()
    }
  }

  private func drawCheckbox(_ range: NSRange, isTicked: Bool, origin: NSPoint) {
    eachLine(range) { rect, glyphs in
      guard glyphs.length > 0 else { return }
      let side: CGFloat = 15
      let x = origin.x + rect.minX + location(forGlyphAt: glyphs.location).x
      let height =
        (textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
        as? NSParagraphStyle)?.maximumLineHeight ?? rect.height
      let box = NSRect(
        x: x, y: (origin.y + rect.maxY - height + (height - side) / 2).rounded(), width: side,
        height: side)
      if isTicked {
        NodInk.secondary.setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        let tick = NSBezierPath()
        tick.move(to: NSPoint(x: box.minX + 3.8, y: box.minY + 7.8))
        tick.line(to: NSPoint(x: box.minX + 6.4, y: box.minY + 10.4))
        tick.line(to: NSPoint(x: box.minX + 11.2, y: box.minY + 5))
        tick.lineWidth = 1.7
        tick.lineCapStyle = .round
        tick.lineJoinStyle = .round
        NodInk.ground.setStroke()
        tick.stroke()
      } else {
        NodInk.quiet.setStroke()
        let edge = NSBezierPath(
          roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: 3.5, yRadius: 3.5)
        edge.lineWidth = 1.5
        edge.stroke()
      }
    }
  }

  private func drawIcon(_ range: NSRange, _ symbol: String, origin: NSPoint) {
    guard let attributes = textStorage?.attributes(at: range.location, effectiveRange: nil),
      let font = attributes[.font] as? NSFont
    else { return }
    let colour = attributes[.foregroundColor] as? NSColor ?? NodInk.secondary
    // The room is one character wide and its kern makes up the difference.
    let width =
      ("\u{2003}" as NSString).size(withAttributes: [.font: font]).width
      + (attributes[.kern] as? CGFloat ?? 0) - 4
    eachLine(range) { rect, glyphs in
      guard glyphs.length > 0 else { return }
      let at = location(forGlyphAt: glyphs.location)
      MainActor.assumeIsolated {
        guard let image = NodInlineIcon.image(symbol, size: width, colour: colour) else { return }
        let fit = min(width / image.size.width, (width + 2) / image.size.height, 1)
        let size = NSSize(width: image.size.width * fit, height: image.size.height * fit)
        let middle = rect.minY + at.y - font.capHeight / 2
        image.draw(
          in: NSRect(
            x: origin.x + rect.minX + at.x + (width - size.width) / 2,
            y: origin.y + middle - size.height / 2, width: size.width, height: size.height),
          from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
      }
    }
  }

  private func drawStatus(_ range: NSRange, _ status: NodStatusWord, origin: NSPoint) {
    let colour =
      textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    (colour ?? NodInk.body).setStroke()
    eachLine(range) { rect, glyphs in
      guard glyphs.length > 0 else { return }
      let scale = NodStatusWord.side / 16
      let left = origin.x + rect.minX + location(forGlyphAt: glyphs.location).x
      let top = (origin.y + rect.midY - NodStatusWord.side / 2).rounded()
      let path = status.path(scale: scale)
      path.transform(using: AffineTransform(translationByX: left, byY: top))
      path.lineWidth = 1.7 * scale
      path.lineCapStyle = .round
      path.lineJoinStyle = .round
      path.stroke()
    }
  }

  private func drawCaret(_ range: NSRange, origin: NSPoint) {
    guard
      let font = textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
    else { return }
    NodInk.secondary.setFill()
    eachLine(range) { rect, glyphs in
      guard glyphs.length > 0 else { return }
      let at = location(forGlyphAt: glyphs.location)
      NSRect(
        x: origin.x + rect.minX + at.x + 2,
        y: (origin.y + rect.minY + at.y - font.ascender).rounded(),
        width: (font.pointSize * 0.5).rounded(), height: ceil(font.ascender - font.descender)
      ).fill()
    }
  }
}

/// A laid-out piece of text that needs no view: table cells are drawn from these, and rows
/// are measured with them on any thread that owns one.
final class NodTextLayout {
  let storage = NSTextStorage()
  let manager = NodLayoutManager()
  let container = NSTextContainer(size: .zero)

  init(_ text: NSAttributedString = NSAttributedString(), width: CGFloat = 0, lines: Int = 0) {
    container.lineFragmentPadding = 0
    storage.addLayoutManager(manager)
    manager.addTextContainer(container)
    set(text, width: width, lines: lines)
  }

  func set(_ text: NSAttributedString, width: CGFloat, lines: Int = 0) {
    container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
    container.maximumNumberOfLines = lines
    show(text)
  }

  /// Without a text view the system draws every link in its own blue.
  private func show(_ text: NSAttributedString) {
    storage.setAttributedString(text)
    let all = NSRange(location: 0, length: storage.length)
    storage.enumerateAttributes(in: all) { attributes, range, _ in
      guard attributes[.link] != nil, let colour = attributes[.foregroundColor] else { return }
      manager.addTemporaryAttribute(.foregroundColor, value: colour, forCharacterRange: range)
    }
  }

  var size: NSSize {
    guard storage.length > 0 else { return .zero }
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container)
    return NSSize(width: ceil(used.width), height: ceil(used.maxY))
  }

  private var shownLength: Int {
    manager.ensureLayout(for: container)
    return NSMaxRange(
      manager.characterRange(
        forGlyphRange: manager.glyphRange(for: container), actualGlyphRange: nil))
  }

  /// The text as it was given, once `cut` has shortened what is drawn.
  private(set) var whole: NSAttributedString?
  var isCut: Bool { whole != nil }

  /// Text that does not fit its lines ends after a whole word, with "… more".
  func cut() {
    let text = NSAttributedString(attributedString: storage)
    var end = shownLength
    guard end < text.length, whole == nil else { return }
    let string = text.string as NSString
    let spaces = CharacterSet.whitespacesAndNewlines
    while end > 0 {
      let space = string.rangeOfCharacter(
        from: spaces, options: .backwards, range: NSRange(location: 0, length: end))
      // One word longer than the cell has no better place to end.
      end = space.location == NSNotFound ? end - 1 : space.location
      var chip = NSRange()
      if end > 0, text.attribute(.nodChip, at: end, effectiveRange: &chip) != nil,
        chip.length <= NodLayoutManager.shortChip
      {
        end = min(end, chip.location)
      }
      while end > 1, let last = Unicode.Scalar(string.character(at: end - 1)),
        last == "." || last == "," || last == ";" || last == ":"
      {
        end -= 1
      }
      guard end > 0 else { break }
      let shown = NSMutableAttributedString(
        attributedString: text.attributedSubstring(from: NSRange(location: 0, length: end)))
      var attributes = text.attributes(at: 0, effectiveRange: nil)
      attributes[.nodChip] = nil
      attributes[.link] = nil
      attributes[.nodCopyAs] = nil
      attributes[.kern] = nil
      attributes[.nodFile] = nil
      attributes[.nodIcon] = nil
      shown.append(NSAttributedString(string: "…\u{00A0}", attributes: attributes))
      attributes[.foregroundColor] = NodInk.link
      attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
      shown.append(NSAttributedString(string: "more", attributes: attributes))
      show(shown)
      if shownLength == shown.length { break }
    }
    whole = text
  }

  func draw(at point: NSPoint) {
    let glyphs = manager.glyphRange(for: container)
    manager.drawBackground(forGlyphRange: glyphs, at: point)
    manager.drawGlyphs(forGlyphRange: glyphs, at: point)
  }

  func attribute(_ key: NSAttributedString.Key, at point: NSPoint) -> Any? {
    guard let index = character(at: point) else { return nil }
    return storage.attribute(key, at: index, effectiveRange: nil)
  }

  func top(of character: Int) -> CGFloat {
    let glyph = manager.glyphIndexForCharacter(at: character)
    return manager.boundingRect(
      forGlyphRange: NSRange(location: glyph, length: 1), in: container
    ).minY
  }

  func address(at point: NSPoint) -> String? {
    character(at: point).flatMap(storage.nodAddress(at:))
  }

  func character(at point: NSPoint) -> Int? {
    guard storage.length > 0 else { return nil }
    let glyph = manager.glyphIndex(for: point, in: container)
    let bounds = manager.boundingRect(
      forGlyphRange: NSRange(location: glyph, length: 1), in: container)
    guard bounds.insetBy(dx: -1, dy: -2).contains(point) else { return nil }
    return manager.characterIndexForGlyph(at: glyph)
  }
}

/// Selectable text in an answer. It never scrolls and never edits.
final class NodTextView: NSTextView {
  var links: NodLinkHandler?
  var marks = NodMarks() { didSet { if marks != oldValue { paintMarks() } } }

  private func paintMarks() {
    if let layoutManager { marks.paint(layoutManager) }
  }

  /// Shows this text's part of a selection that reaches past it, or nil when it has none.
  func share(_ part: Range<Int>?) {
    guard let manager = layoutManager as? NodLayoutManager, part != nil || manager.isShared else {
      return
    }
    manager.isShared = part != nil
    let range = part.map(NSRange.init) ?? NSRange(location: 0, length: 0)
    guard selectedRange() != range, NSMaxRange(range) <= (string as NSString).length else { return }
    setSelectedRange(range)
  }

  static func make() -> NodTextView {
    let storage = NSTextStorage()
    let manager = NodLayoutManager()
    let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.widthTracksTextView = true
    storage.addLayoutManager(manager)
    manager.addTextContainer(container)
    let view = NodTextView(frame: .zero, textContainer: container)
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.textContainerInset = .zero
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.isAutomaticLinkDetectionEnabled = false
    view.linkTextAttributes = [
      .foregroundColor: NodInk.link, .underlineStyle: NSUnderlineStyle.single.rawValue,
      .cursor: NSCursor.pointingHand,
    ]
    // Links and the colours of code are too faint on it.
    view.selectedTextAttributes = [
      .backgroundColor: NodInk.selected, .foregroundColor: NodInk.strong,
    ]
    // The system's own storage reference is unowned here, so the view keeps it alive.
    view.ownedStorage = storage
    return view
  }

  private var ownedStorage: NSTextStorage?
  private var pointerArea: NSTrackingArea?

  func set(_ text: NSAttributedString) {
    guard let storage = textStorage, !storage.isEqual(to: text) else { return }
    defer { if !marks.query.isEmpty { paintMarks() } }
    guard storage.length > 0, selectedRange().length == 0 else {
      let selection = selectedRange()
      storage.setAttributedString(text)
      if NSMaxRange(selection) <= text.length { setSelectedRange(selection) }
      return
    }
    // Only the end is edited, from its line's start: a later letter can restyle its word.
    let old = storage.string as NSString
    let same = min(
      (old.commonPrefix(with: text.string, options: .literal) as NSString).length, old.length)
    let start = old.lineRange(for: NSRange(location: same, length: 0)).location
    let head = NSRange(location: 0, length: start)
    guard start > 0,
      storage.attributedSubstring(from: head).isEqual(to: text.attributedSubstring(from: head))
    else {
      storage.setAttributedString(text)
      return
    }
    storage.replaceCharacters(
      in: NSRange(location: start, length: storage.length - start),
      with: text.attributedSubstring(from: NSRange(location: start, length: text.length - start)))
  }

  override func clicked(onLink link: Any, at charIndex: Int) {
    if let address = NodLink.address(in: link) { links?.open(address) }
  }

  // MARK: Files and links under the pointer

  private struct Place {
    var address: String
    var rect: NSRect
    /// Links in the text are followed by the text view itself, and chips are not.
    var isChip: Bool
  }

  private func place(_ event: NSEvent) -> Place? {
    guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else {
      return nil
    }
    let origin = textContainerOrigin
    let point = convert(event.locationInWindow, from: nil)
    let glyph = layoutManager.glyphIndex(
      for: NSPoint(x: point.x - origin.x, y: point.y - origin.y), in: textContainer)
    let bounds = layoutManager.boundingRect(
      forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer
    ).offsetBy(dx: origin.x, dy: origin.y)
    guard bounds.insetBy(dx: -1, dy: 0).contains(point) else { return nil }
    let index = layoutManager.characterIndexForGlyph(at: glyph)
    return textStorage.nodAddress(at: index).map {
      Place(
        address: $0, rect: bounds,
        isChip: textStorage.attribute(.nodFile, at: index, effectiveRange: nil) != nil)
    }
  }

  func look(at character: Int) {
    guard let layoutManager, let textContainer, let textStorage, character < textStorage.length,
      let address = textStorage.nodAddress(at: character)
    else { return }
    let glyphs = layoutManager.glyphRange(
      forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
    let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
      .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    links?.lookNow(at: address, rect, in: self)
  }

  /// A chip is pressed like a link, and text can still be selected through it.
  override func mouseDown(with event: NSEvent) {
    if let selection = NodSelection.owner(of: self), !isOnSelection(event) {
      selection.track(event, in: self)
      offerSelection()
      return
    }
    NodSelection.around(self)?.clear()
    let pressed = place(event)
    // Returns once the button is up.
    super.mouseDown(with: event)
    offerSelection()
    guard let pressed, pressed.isChip, event.clickCount == 1, selectedRange().length == 0,
      let released = NSApp.currentEvent, released.type == .leftMouseUp,
      place(released)?.address == pressed.address
    else { return }
    links?.open(pressed.address)
  }

  /// AppKit drags the selected words to another place then.
  private func isOnSelection(_ event: NSEvent) -> Bool {
    guard event.clickCount == 1, !event.modifierFlags.contains(.shift),
      (layoutManager as? NodLayoutManager)?.isShared != true
    else { return false }
    let letter = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
    return NSLocationInRange(letter, selectedRange())
  }

  func openAddress(at event: NSEvent) {
    if let address = place(event)?.address { links?.open(address) }
  }

  private func offerSelection() {
    let selection = selectedRange()
    guard selection.length > 0, let links, links.quote != nil, let layoutManager, let textContainer,
      let textStorage
    else { return }
    let glyphs = layoutManager.glyphRange(forCharacterRange: selection, actualCharacterRange: nil)
    let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
      .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    links.offer(
      textStorage.nodCopied(selection).string, at: rect.intersection(visibleRect), in: self)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let address = place(event)?.address, let menu = links?.menu(for: address) else {
      if let selection = NodSelection.around(self) {
        if selection.covers(self) { return selection.menu() }
        selection.clear()
      }
      return super.menu(for: event)
    }
    return menu
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area = pointerArea { removeTrackingArea(area) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self)
    addTrackingArea(area)
    pointerArea = area
  }

  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    let place = place(event)
    links?.rest(on: place?.address, at: place?.rect ?? .zero, in: self)
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    links?.leave(self)
  }

  override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool
  {
    guard let storage = textStorage else { return false }
    let result = NSMutableAttributedString()
    var markdown = ""
    for value in selectedRanges {
      let range = value.rangeValue
      guard range.length > 0 else { continue }
      result.append(storage.nodCopied(range))
      markdown += storage.nodCopiedMarkdown(range)
    }
    guard result.length > 0 else { return false }
    let whole = NSRange(location: 0, length: result.length)
    result.addAttribute(.foregroundColor, value: NSColor.textColor, range: whole)
    result.mutableString.replaceOccurrences(of: "\u{2028}", with: "\n", range: whole)
    var copy = NodCopy(markdown)
    copy.rtf = result.nodRTF
    copy.write(to: board)
    return true
  }
}
