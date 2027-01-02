import AppKit

/// A field beside a terminal that a person types in. A terminal takes the keyboard back from
/// whatever has it, one turn after it lost it and with every update of its view, but never from
/// one of these.
@MainActor
protocol KeepsKeyboard: AnyObject {
  var keepsKeyboard: Bool { get }
}

@MainActor
enum KeyboardKeeper {
  static func holds(_ responder: NSResponder?) -> Bool {
    if let keeper = responder as? KeepsKeyboard { return keeper.keepsKeyboard }
    // A text field types through the window's shared editor, which names it as its delegate.
    guard let editor = responder as? NSText, editor.isFieldEditor else { return false }
    return (editor.delegate as? KeepsKeyboard)?.keepsKeyboard == true
  }

  /// Gives the keyboard from such a field to the terminal in front. With none, a chat takes it
  /// for its message box itself. A field that is gone by now left the keyboard to the window.
  static func giveBack(in window: NSWindow?) {
    guard let window, holds(window.firstResponder) || window.firstResponder === window
    else { return }
    window.makeFirstResponder(window.contentView.flatMap(activeTerminal))
  }

  private static func activeTerminal(in view: NSView) -> GhosttyTerminalNSView? {
    if let terminal = view as? GhosttyTerminalNSView {
      return terminal.isActive && terminal.isVisible ? terminal : nil
    }
    for child in view.subviews {
      if let found = activeTerminal(in: child) { return found }
    }
    return nil
  }
}
