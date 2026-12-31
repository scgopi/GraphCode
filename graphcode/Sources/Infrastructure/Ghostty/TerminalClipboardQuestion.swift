import AppKit
import GhosttyKit

/// A yes or no the person owes a terminal before text goes through the clipboard.
final class TerminalClipboardQuestion {
  enum Kind { case paste, write }

  enum Answer { case ask, refuse }

  let kind: Kind
  let text: String
  /// Takes the question off the screen when it was answered some other way.
  var dismiss: (() -> Void)?
  private var reply: ((Bool) -> Void)?

  init(kind: Kind, text: String, reply: @escaping (Bool) -> Void) {
    self.kind = kind
    self.text = text
    self.reply = reply
  }

  var isOpen: Bool { reply != nil }

  /// libghostty frees the request with its answer, so only the first one counts.
  func answer(_ yes: Bool) {
    guard let reply else { return }
    self.reply = nil
    reply(yes)
    dismiss?()
    dismiss = nil
  }

  /// What a request gets that libghostty will not serve by itself. A program that wants to
  /// read the clipboard is never asked about: the answer is no.
  static func answer(to request: ghostty_clipboard_request_e) -> Answer {
    switch request {
    case GHOSTTY_CLIPBOARD_REQUEST_PASTE, GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
      GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE:
      .ask
    default: .refuse
    }
  }

  // MARK: - On screen

  /// Tests swap in a recorder.
  static var present: (TerminalClipboardQuestion, NSWindow?) -> Void = { question, window in
    MainActor.assumeIsolated { question.presentSheet(on: window) }
  }

  private static let shownLimit = 20_000

  /// The text with everything that would not be seen made visible.
  static func shown(_ text: String) -> String {
    var shown = ""
    for scalar in text.unicodeScalars.prefix(shownLimit) {
      switch scalar.value {
      case 0x09, 0x0A, 0x200D: shown.unicodeScalars.append(scalar)
      case 0x0D: shown += "␍"
      case 0..<0x20: shown.unicodeScalars.append(Unicode.Scalar(0x2400 + scalar.value)!)
      case 0x7F: shown += "␡"
      default:
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
          shown += "<U+\(String(scalar.value, radix: 16, uppercase: true))>"
        default: shown.unicodeScalars.append(scalar)
        }
      }
    }
    let rest = text.unicodeScalars.count - shownLimit
    return rest > 0 ? shown + "\n\n… and \(rest) more characters that are not shown here" : shown
  }

  /// Said above the box, because text can lie below the part of it that is in sight.
  static func size(of text: String) -> String {
    var lines = text.split(omittingEmptySubsequences: false) { $0.isNewline }.count
    if text.last?.isNewline == true { lines -= 1 }
    let characters = text.unicodeScalars.count
    let count = { (number: Int) in number.formatted(.number.locale(Locale(identifier: "en_US"))) }
    let size =
      "\(count(lines)) \(lines == 1 ? "line" : "lines"), "
      + "\(count(characters)) \(characters == 1 ? "character" : "characters")"
    guard characters > shownLimit else { return size }
    return size + ", of which only the first \(count(shownLimit)) are shown"
  }

  @MainActor
  private func presentSheet(on window: NSWindow?) {
    guard let window else { return answer(false) }
    let alert = alert()
    dismiss = { [weak sheet = alert.window] in
      guard let sheet else { return }
      sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }
    alert.beginSheetModal(for: window) { [self] in answer($0 == .alertFirstButtonReturn) }
  }

  @MainActor
  func alert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    switch kind {
    case .paste:
      alert.messageText = "Paste this text into the terminal?"
      alert.informativeText =
        "It has line breaks or control characters, so the terminal may run it at once.\n"
        + Self.size(of: text) + "."
      alert.addButton(withTitle: "Paste")
    case .write:
      alert.messageText = "Let the program in this terminal change the clipboard?"
      alert.informativeText =
        "This text would replace what is on the clipboard now.\n" + Self.size(of: text) + "."
      alert.addButton(withTitle: "Allow")
    }
    let cancel = alert.addButton(withTitle: "Cancel")
    let box = Self.textView(Self.shown(text))
    if kind == .write {
      // The program picks the moment, so a Return meant for something else must not allow it.
      alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
      // A button has one key, and this one still has to answer to Escape.
      let escape = NSButton(
        title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
      escape.keyEquivalent = "\u{1B}"
      escape.isBordered = false
      escape.frame = .zero
      box.addSubview(escape)
    }
    alert.accessoryView = box
    return alert
  }

  @MainActor
  private static func textView(_ text: String) -> NSView {
    let scroll = NSTextView.scrollableTextView()
    scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 160)
    scroll.borderType = .bezelBorder
    if let view = scroll.documentView as? NSTextView {
      view.isEditable = false
      // Or it takes the keyboard from the buttons.
      view.isSelectable = false
      view.isRichText = false
      view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
      view.string = text
    }
    return scroll
  }
}
