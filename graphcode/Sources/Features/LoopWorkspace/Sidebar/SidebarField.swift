import AppKit
import SwiftUI

/// A one-line field of the sidebar, beside a terminal. See `KeepsKeyboard` for how it keeps what
/// is typed in it.
struct SidebarField: NSViewRepresentable {
  enum Key: Equatable { case enter, escape, up, down, tab, backtab, commandEnter }

  @Binding var text: String
  var placeholder = ""
  var label: String
  var size: CGFloat = 13
  /// The field takes the keyboard when this changes, and not when it first appears with 0.
  var focusRequest = 0
  var onEditing: (Bool) -> Void = { _ in }
  /// Whether the key meant something here. If not, the field does what it always does.
  var onKey: (Key) -> Bool = { _ in false }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> Field {
    let field = Field()
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.textColor = NodInk.strong
    field.font = .systemFont(ofSize: size)
    field.lineBreakMode = .byTruncatingTail
    field.cell?.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.delegate = context.coordinator
    field.coordinator = context.coordinator
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }

  func updateNSView(_ field: Field, context: Context) {
    context.coordinator.parent = self
    field.setAccessibilityLabel(label)
    if field.stringValue != text { field.stringValue = text }
    if field.placeholderAttributedString?.string != placeholder {
      field.placeholderAttributedString = NSAttributedString(
        string: placeholder,
        attributes: [
          .foregroundColor: NSColor(NodTokens.Palette.textSecondary),
          .font: NSFont.systemFont(ofSize: size),
        ])
    }
    context.coordinator.focusIfAsked(field)
  }

  final class Field: NSTextField, KeepsKeyboard {
    weak var coordinator: Coordinator?
    let keepsKeyboard = true

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      coordinator?.focusIfAsked(self)
    }

    override func becomeFirstResponder() -> Bool {
      guard super.becomeFirstResponder() else { return false }
      coordinator?.report(true)
      return true
    }

    /// The menu changes tabs with ⌘← and ⌘→, and ⌘⏎ never reaches the text commands.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard let editor = currentEditor() as? NSTextView, window?.firstResponder === editor
      else { return super.performKeyEquivalent(with: event) }
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      let extends = flags == [.command, .shift]
      if flags == .command, event.keyCode == 36 {
        return coordinator?.parent.onKey(.commandEnter) == true
      }
      if flags == .command || extends {
        switch event.keyCode {
        case 123:
          extends
            ? editor.moveToLeftEndOfLineAndModifySelection(nil) : editor.moveToLeftEndOfLine(nil)
          return true
        case 124:
          extends
            ? editor.moveToRightEndOfLineAndModifySelection(nil)
            : editor.moveToRightEndOfLine(nil)
          return true
        default: break
        }
      }
      return super.performKeyEquivalent(with: event)
    }
  }

  @MainActor
  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: SidebarField
    private var answered: Int

    init(_ parent: SidebarField) {
      self.parent = parent
      answered = 0
    }

    func focusIfAsked(_ field: NSTextField) {
      if parent.focusRequest == 0 { answered = 0 }
      guard answered != parent.focusRequest, let window = field.window else { return }
      answered = parent.focusRequest
      DispatchQueue.main.async { [weak field] in
        guard let field else { return }
        window.makeFirstResponder(field)
      }
    }

    func report(_ isEditing: Bool) {
      DispatchQueue.main.async { [weak self] in self?.parent.onEditing(isEditing) }
    }

    func controlTextDidEndEditing(_ notification: Notification) { report(false) }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.text = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector)
      -> Bool
    {
      switch selector {
      case #selector(NSResponder.insertNewline(_:)): parent.onKey(.enter)
      case #selector(NSResponder.cancelOperation(_:)): parent.onKey(.escape)
      case #selector(NSResponder.moveUp(_:)): parent.onKey(.up)
      case #selector(NSResponder.moveDown(_:)): parent.onKey(.down)
      case #selector(NSResponder.insertTab(_:)): parent.onKey(.tab)
      case #selector(NSResponder.insertBacktab(_:)): parent.onKey(.backtab)
      default: false
      }
    }
  }
}

/// Gives the keyboard back when the workspace asks for it: after Esc, and when a tab or a pane is
/// chosen while a field of the sidebar has it.
struct SidebarKeyboardReturn: NSViewRepresentable {
  let request: Int

  final class Anchor: NSView { var answered: Int? }

  func makeNSView(context: Context) -> Anchor { Anchor() }

  func updateNSView(_ view: Anchor, context: Context) {
    guard view.answered != request else { return }
    let isFirst = view.answered == nil
    view.answered = request
    guard !isFirst else { return }
    // The terminals hear which of them is in front in the same update.
    DispatchQueue.main.async { [weak view] in KeyboardKeeper.giveBack(in: view?.window) }
  }
}
