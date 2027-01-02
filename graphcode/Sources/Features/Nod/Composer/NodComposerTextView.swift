import AppKit
import SwiftUI

/// An `NSTextView` rather than a SwiftUI field: SwiftUI's focus cannot take first responder
/// off a Ghostty surface in the same window (the zsh split beside the chat), and the keys
/// that matter here — ⏎, ⌘⏎, esc, ⇥ — arrive as AppKit commands before SwiftUI sees them.
struct NodComposerTextView: NSViewRepresentable {
  @Binding var text: String
  var placeholder: String
  var focus = NodPaneFocus()
  var onEditing: (Bool) -> Void = { _ in }
  var onReturn: () -> Void
  var onCommandReturn: () -> Void
  var onEscape: () -> Void
  /// Returns whether it consumed the ⇥.
  var onTab: () -> Bool
  /// Returns whether the arrow meant something other than moving the caret.
  var onMove: (Move) -> Bool = { _ in false }
  /// Whether the card that waits has a use for this key, and gives it to it.
  var isCardKey: (NodCardKey) -> Bool = { _ in false }
  var onCardKey: (NodCardKey) -> Bool = { _ in false }
  /// Files and images pasted into the box.
  var onAttach: ([URL]) -> Void = { _ in }
  var onAttachFailed: () -> Void = {}
  /// Delete, with nothing before the caret to delete.
  var onDeleteAttachment: () -> Bool = { false }
  /// Where a pasted picture is kept. Without one the box takes words only.
  var imageDirectory: URL?
  var style = NodTokens.Typography.body
  /// The box grows with what is typed up to this height, then scrolls.
  var maximumHeight: CGFloat = 240
  /// Return makes a new line, and only ⌘⏎ sends.
  var returnBreaksLine = false
  /// See `KeepsKeyboard`. Nod's own boxes ask for the keyboard through `focus` instead.
  var keepsKeyboard = false

  enum Move {
    case up, down, previousQuestion, nextQuestion, latest
    /// ⌘C and ⏎ in an empty box, for the message the arrow keys are on.
    case copy, open
    /// Space, for the next file, link or picture of that message.
    case look
  }

  /// At least one line, at most `maximum`, and never half a line. The last line has no
  /// space under it.
  static func height(
    forUsedHeight usedHeight: CGFloat, style: NodTokens.TextStyle, maximum: CGFloat
  )
    -> CGFloat
  {
    let one = Self.usedHeight(of: "x", width: 1000, style: style)
    let step = Self.usedHeight(of: "x\nx", width: 1000, style: style) - one
    let most = one + max(((maximum - one) / step).rounded(.down), 0) * step
    return min(max(usedHeight, one), most)
  }

  static func attributes(_ style: NodTokens.TextStyle) -> [NSAttributedString.Key: Any] {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = style.lineSpacing
    return [.font: style.nsFont, .foregroundColor: NodInk.strong, .paragraphStyle: paragraph]
  }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let textView = ComposerTextView(frame: .zero)
    textView.delegate = context.coordinator
    textView.coordinator = context.coordinator
    textView.isRichText = false
    textView.allowsUndo = true
    textView.drawsBackground = false
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticDashSubstitutionEnabled = false
    textView.insertionPointColor = NSColor(NodTokens.Palette.actionFill)
    Self.apply(style, to: textView)
    textView.textContainerInset = .zero
    textView.textContainer?.lineFragmentPadding = 0
    // Without a maximum size an NSTextView made in code never grows past its first line,
    // so the box got taller while the text inside stayed one line high.
    textView.minSize = .zero
    textView.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.containerSize = NSSize(
      width: 0, height: CGFloat.greatestFiniteMagnitude)
    textView.textContainer?.widthTracksTextView = true
    textView.placeholder = placeholder

    let scroll = ComposerScrollView()
    scroll.contentView = ComposerClipView()
    scroll.verticalScrollElasticity = .none
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = textView
    return scroll
  }

  private static func apply(_ style: NodTokens.TextStyle, to textView: ComposerTextView) {
    textView.style = style
    let attributes = attributes(style)
    textView.font = style.nsFont
    textView.textColor = NodInk.strong
    textView.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
    textView.typingAttributes = attributes
    textView.textStorage?.setAttributes(
      attributes, range: NSRange(location: 0, length: textView.textStorage?.length ?? 0))
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let textView = scroll.documentView as? ComposerTextView else { return }
    if textView.style != style { Self.apply(style, to: textView) }
    context.coordinator.takeKeyboardIfAsked(textView)
    if textView.string != text {
      textView.string = text
      Self.apply(style, to: textView)
      textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    }
    if textView.placeholder != placeholder {
      textView.placeholder = placeholder
      textView.needsDisplay = true
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context)
    -> CGSize?
  {
    guard let textView = nsView.documentView as? NSTextView else { return nil }
    let proposed = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    let width = proposed ?? max(nsView.frame.width, 1)
    // The box's own width is only a guess for its height: given as the least width, it keeps
    // the chat from making room for what opens beside it.
    let taken = proposal.width == 0 ? 0 : width
    let height = Self.height(
      forUsedHeight: Self.usedHeight(of: textView.string, width: width, style: style),
      style: style, maximum: maximumHeight)
    // AppKit rounds the text view up to whole pixels and the box to the nearest one.
    return CGSize(width: taken, height: height.rounded(.up))
  }

  /// Measured on a scratch layout, never the live one: SwiftUI asks for sizes it will not
  /// use, and resizing the live container for one of those left the box a line tall while
  /// the text wrapped to four, so narrowing the pane cut the draft off.
  static func usedHeight(of text: String, width: CGFloat, style: NodTokens.TextStyle) -> CGFloat {
    let storage = NSTextStorage(string: text, attributes: attributes(style))
    let manager = NSLayoutManager()
    let container = NSTextContainer(
      size: NSSize(width: width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)
    manager.ensureLayout(for: container)
    return manager.usedRect(for: container).height
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: NodComposerTextView

    private var answered: Int?

    init(_ parent: NodComposerTextView) { self.parent = parent }

    func takeKeyboardIfAsked(_ textView: ComposerTextView) {
      guard answered != parent.focus.request, let window = textView.window else { return }
      let isFirst = answered == nil
      answered = parent.focus.request
      guard parent.focus.isActive else { return }
      // Somebody typing in a field of the sidebar keeps it when a chat merely appears.
      if isFirst, let editor = window.firstResponder as? NSText, editor.isFieldEditor { return }
      DispatchQueue.main.async { window.makeFirstResponder(textView) }
    }

    func textDidChange(_ notification: Notification) {
      guard let textView = notification.object as? NSTextView else { return }
      parent.text = textView.string
      // Past its height limit the box scrolls; keep the line being typed in view.
      textView.scrollRangeToVisible(textView.selectedRange())
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      switch selector {
      case #selector(NSResponder.insertNewline(_:)):
        if parent.returnBreaksLine { return false }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
        if textView.string.isEmpty, parent.onCardKey(.enter) { return true }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
          parent.onCommandReturn()
        } else if !textView.string.isEmpty || !parent.onMove(.open) {
          parent.onReturn()
        }
        return true
      case #selector(NSResponder.cancelOperation(_:)):
        parent.onEscape()
        return true
      case #selector(NSResponder.insertTab(_:)):
        return parent.onTab()
      case #selector(NSResponder.insertBacktab(_:)):
        textView.window?.selectPreviousKeyView(nil)
        return true
      case #selector(NSResponder.deleteBackward(_:)):
        guard textView.selectedRange() == NSRange(location: 0, length: 0) else { return false }
        return parent.onDeleteAttachment()
      default:
        return false
      }
    }
  }

  /// Typing a new line grows the text view before SwiftUI grows the box, and AppKit scrolls
  /// to the caret in between; the offset outlived the resize and pushed a line out of view.
  /// After every resize the box shows everything when it fits, and the caret when it does not.
  final class ComposerScrollView: NSScrollView {
    override func layout() {
      super.layout()
      guard let textView = documentView as? ComposerTextView else { return }
      if textView.fits(contentView.bounds.size) {
        showFromTheTop()
      } else {
        textView.scrollRangeToVisible(textView.selectedRange())
      }
    }

    func showFromTheTop() {
      guard contentView.bounds.origin != .zero else { return }
      contentView.scroll(to: .zero)
      reflectScrolledClipView(contentView)
    }
  }

  /// AppKit counts the space under a line when it scrolls to the caret, which it does after
  /// every key, and so scrolled past the end and moved a text that fits.
  final class ComposerClipView: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
      var origin = newOrigin
      if let textView = documentView as? ComposerTextView {
        let end = textView.fits(bounds.size) ? 0 : textView.frame.height - bounds.height
        origin.y = min(max(origin.y, 0), max(end, 0))
      }
      super.scroll(to: origin)
    }
  }

  final class ComposerTextView: NSTextView, KeepsKeyboard {
    var keepsKeyboard: Bool { coordinator?.parent.keepsKeyboard == true }
    weak var coordinator: Coordinator?
    var board = NSPasteboard.general
    var placeholder = ""
    var style: NodTokens.TextStyle?

    override func setFrameSize(_ newSize: NSSize) {
      super.setFrameSize(newSize)
      guard let scroll = enclosingScrollView as? ComposerScrollView,
        fits(scroll.contentView.bounds.size)
      else { return }
      scroll.showFromTheTop()
    }

    /// The view can be taller than its text by the space under the last line.
    func fits(_ box: NSSize) -> Bool {
      guard box.height > 0 else { return false }
      if frame.height <= box.height + 0.5 { return true }
      guard let style, frame.height <= box.height + style.lineSpacing + 1 else { return false }
      let needed = NodComposerTextView.usedHeight(of: string, width: frame.width, style: style)
      return needed <= box.height + 0.5
    }

    /// ⌘⏎ never reaches `insertNewline` — AppKit treats it as a key equivalent — so it is
    /// caught here first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      if window?.firstResponder === self, event.keyCode == 36,
        event.modifierFlags.contains(.command)
      {
        if string.isEmpty, coordinator?.parent.onCardKey(.commandEnter) == true { return true }
        coordinator?.parent.onCommandReturn()
        return true
      }
      if window?.firstResponder === self, moveCaret(event) { return true }
      return super.performKeyEquivalent(with: event)
    }

    /// The app's menu changes tabs with ⌘← and ⌘→. In a message box they move the caret, as
    /// in every text field.
    private func moveCaret(_ event: NSEvent) -> Bool {
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      guard flags == .command || flags == [.command, .shift] else { return false }
      let extends = flags.contains(.shift)
      switch event.keyCode {
      case 123: extends ? moveToLeftEndOfLineAndModifySelection(nil) : moveToLeftEndOfLine(nil)
      case 124: extends ? moveToRightEndOfLineAndModifySelection(nil) : moveToRightEndOfLine(nil)
      default: return false
      }
      return true
    }

    override func copy(_ sender: Any?) {
      if selectedRange().length == 0, coordinator?.parent.onMove(.copy) == true { return }
      super.copy(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
      if item.action == #selector(NSText.copy(_:)), selectedRange().length == 0 { return true }
      // A view for plain text refuses a picture before `paste` is ever asked.
      if item.action == #selector(NSText.paste(_:)) {
        let words: [NSPasteboard.PasteboardType] = [.string, .rtf, .rtfd, .html, .URL]
        return isEditable && (pastedFiles != nil || board.availableType(from: words) != nil)
      }
      return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
      if string.isEmpty, !hasMarkedText(), let key = cardKey(event),
        coordinator?.parent.isCardKey(key) == true
      {
        // A key held down must not answer the card after this one too.
        if !event.isARepeat { _ = coordinator?.parent.onCardKey(key) }
        return
      }
      if !hasMarkedText(), let move = move(event), coordinator?.parent.onMove(move) == true {
        return
      }
      super.keyDown(with: event)
    }

    private func cardKey(_ event: NSEvent) -> NodCardKey? {
      let flags = event.modifierFlags.intersection([.command, .option, .control])
      guard flags.isEmpty else { return nil }
      switch event.keyCode {
      case 126: return .up
      case 125: return .down
      case 53: return .escape
      default:
        guard let typed = event.characters?.lowercased(), typed.count == 1, let key = typed.first
        else { return nil }
        return key.isLetter || key.isNumber ? .character(key) : nil
      }
    }

    private func move(_ event: NSEvent) -> Move? {
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      switch (event.keyCode, flags) {
      case (126, []): return .up
      case (125, []): return .down
      case (126, .option) where string.isEmpty: return .previousQuestion
      case (125, .option) where string.isEmpty: return .nextQuestion
      case (125, .command) where string.isEmpty: return .latest
      case (49, []) where string.isEmpty: return .look
      default: return nil
      }
    }

    private var pastedFiles: (content: NodPastedFiles.Content, directory: URL)? {
      guard let directory = coordinator?.parent.imageDirectory,
        let content = NodPastedFiles.content(of: board)
      else { return nil }
      return (content, directory)
    }

    override func paste(_ sender: Any?) {
      if let (content, directory) = pastedFiles {
        let urls = NodPastedFiles.read(content, on: board, savingImagesIn: directory)
        if urls.isEmpty {
          coordinator?.parent.onAttachFailed()
        } else {
          coordinator?.parent.onAttach(urls)
        }
      } else if let table = NodPastedTable.markdown(board) {
        insertText(table, replacementRange: selectedRange())
      } else {
        readSelection(from: board)
      }
    }

    /// The box itself takes no drops: the whole pane does.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      coordinator?.takeKeyboardIfAsked(self)
    }

    override func becomeFirstResponder() -> Bool {
      guard super.becomeFirstResponder() else { return false }
      report(true)
      return true
    }

    override func resignFirstResponder() -> Bool {
      guard super.resignFirstResponder() else { return false }
      report(false)
      return true
    }

    private func report(_ isEditing: Bool) {
      DispatchQueue.main.async { [weak self] in
        guard let parent = self?.coordinator?.parent else { return }
        parent.onEditing(isEditing)
        if isEditing, !parent.focus.isActive { parent.focus.onFocused() }
      }
    }

    override func mouseDown(with event: NSEvent) {
      window?.makeFirstResponder(self)
      super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
      super.draw(dirtyRect)
      guard string.isEmpty else { return }
      var attributes = NodComposerTextView.attributes(style ?? NodTokens.Typography.body)
      attributes[.foregroundColor] = NodInk.quiet
      let truncating = NSMutableParagraphStyle()
      truncating.lineBreakMode = .byTruncatingTail
      attributes[.paragraphStyle] = truncating
      (placeholder as NSString).draw(
        with: NSRect(x: 0, y: 0, width: bounds.width, height: 40),
        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
  }
}
