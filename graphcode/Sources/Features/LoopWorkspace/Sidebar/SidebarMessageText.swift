import AppKit
import SwiftUI

/// The text of an open message. It is selected with the mouse and copied with ⌘C, and never has
/// the keyboard, so what is typed goes on to the loop.
struct SidebarMessageText: NSViewRepresentable {
  let text: String
  let query: SidebarQuery
  let isChosen: Bool
  let onClick: () -> Void

  func makeNSView(context: Context) -> SidebarMessageTextView { .make() }

  func updateNSView(_ view: SidebarMessageTextView, context: Context) {
    view.onClick = onClick
    view.show(
      text, marks: NodMarks.ranges(of: query.text, in: text),
      color: NSColor(isChosen ? NodTokens.Sidebar.markChosen : NodTokens.Sidebar.mark))
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: SidebarMessageTextView, context: Context
  ) -> CGSize? {
    guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
    return CGSize(width: width, height: nsView.height(at: width))
  }
}

final class SidebarMessageTextView: NSTextView {
  var onClick: () -> Void = {}

  private var marks: [NSRange] = []
  private var markColor = NSColor.clear
  private var ownedStorage: NSTextStorage?
  private nonisolated(unsafe) var monitor: Any?
  private nonisolated(unsafe) var observer: Any?

  static func make() -> SidebarMessageTextView {
    let storage = NSTextStorage()
    let manager = NodLayoutManager()
    let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.widthTracksTextView = true
    storage.addLayoutManager(manager)
    manager.addTextContainer(container)
    let view = SidebarMessageTextView(frame: .zero, textContainer: container)
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.textContainerInset = .zero
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.selectedTextAttributes = [
      .backgroundColor: NodInk.selected, .foregroundColor: NodInk.strong,
    ]
    // The system's own storage reference is unowned here, so the view keeps it alive.
    view.ownedStorage = storage
    return view
  }

  deinit {
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  func show(_ text: String, marks: [NSRange], color: NSColor) {
    guard let storage = textStorage else { return }
    if storage.string != text || marks != self.marks {
      let style = SidebarStyle.text
      let lines = NSMutableParagraphStyle()
      // Whole points, as SwiftUI draws the texts around it.
      lines.minimumLineHeight = style.lineHeight.rounded(.up)
      lines.maximumLineHeight = lines.minimumLineHeight
      let words = NSMutableAttributedString(
        string: text,
        attributes: [.font: style.nsFont, .foregroundColor: NodInk.body, .paragraphStyle: lines])
      for mark in marks { words.addAttribute(.foregroundColor, value: NodInk.strong, range: mark) }
      let selection = storage.string == text ? selectedRange() : NSRange(location: 0, length: 0)
      storage.setAttributedString(words)
      setSelectedRange(selection)
    }
    self.marks = marks
    markColor = color
    needsDisplay = true
  }

  func height(at width: CGFloat) -> CGFloat {
    guard let layoutManager, let textContainer else { return 0 }
    if textContainer.size.width != width {
      textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }
    layoutManager.ensureLayout(for: textContainer)
    return layoutManager.usedRect(for: textContainer).height
  }

  override func draw(_ dirtyRect: NSRect) {
    if let layoutManager, let textContainer {
      markColor.setFill()
      let letters = SidebarStyle.text.nsFont
      let tall = letters.ascender - letters.descender
      for mark in marks {
        let glyphs = layoutManager.glyphRange(forCharacterRange: mark, actualCharacterRange: nil)
        layoutManager.enumerateEnclosingRects(
          forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
          in: textContainer
        ) { rect, _ in
          let around = rect.insetBy(dx: -1, dy: (rect.height - tall) / 2)
          NSBezierPath(roundedRect: around, xRadius: 3, yRadius: 3).fill()
        }
      }
    }
    super.draw(dirtyRect)
  }

  // MARK: Selecting

  override var acceptsFirstResponder: Bool { false }

  private var hasSelection: Bool { selectedRange().length > 0 }

  private func clearSelection() {
    if hasSelection { setSelectedRange(NSRange(location: 0, length: 0)) }
  }

  /// A click ends a selection first, and only then folds the message.
  override func mouseDown(with event: NSEvent) {
    let hadSelection = hasSelection
    if event.clickCount == 1, !event.modifierFlags.contains(.shift) { clearSelection() }
    // Returns once the button is up.
    super.mouseDown(with: event)
    if event.clickCount == 1, !hadSelection, !hasSelection { onClick() }
  }

  /// What is selected last, here or elsewhere, is what ⌘C copies.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let observer { NotificationCenter.default.removeObserver(observer) }
    (monitor, observer) = (nil, nil)
    guard window != nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] event in
      if let self, event.window === window, !isOver(event) { clearSelection() }
      return event
    }
    observer = NotificationCenter.default.addObserver(
      forName: NSTextView.didChangeSelectionNotification, object: nil, queue: nil
    ) { [weak self] notification in
      guard let other = notification.object as? NSTextView else { return }
      MainActor.assumeIsolated {
        guard let self, other !== self, other.window === self.window,
          other.window?.firstResponder === other, other.selectedRange().length > 0
        else { return }
        self.clearSelection()
      }
    }
  }

  private func isOver(_ event: NSEvent) -> Bool {
    bounds.contains(convert(event.locationInWindow, from: nil))
  }

  // MARK: Copying

  /// Asked before the menu and before the terminal, whoever has the keyboard.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // A terminal says nothing of its selection, and this selects all of it.
    if event.isCommand("a") { clearSelection() }
    guard event.isCommand("c"), hasSelection, isShown else {
      return super.performKeyEquivalent(with: event)
    }
    copy(nil)
    return true
  }

  /// The loops that are open in other tabs lie in the same place, with no opacity.
  private var isShown: Bool {
    var view: NSView? = self
    while let current = view {
      if current.isHidden || current.alphaValue == 0 || current.layer?.opacity == 0 { return false }
      view = current.superview
    }
    return true
  }

  override func copy(_ sender: Any?) {
    let words = (string as NSString).substring(with: selectedRange())
    if !words.isEmpty { SidebarClipboard.copy(words) }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard hasSelection else { return nil }
    let menu = NSMenu()
    let item = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
    item.target = self
    menu.addItem(item)
    return menu
  }
}

extension NSEvent {
  fileprivate func isCommand(_ letter: String) -> Bool {
    modifierFlags.intersection([.command, .option, .control, .shift]) == .command
      && charactersIgnoringModifiers?.lowercased() == letter
  }
}
