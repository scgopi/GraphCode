import AppKit
import GhosttyKit
import Testing

@testable import graphcode

/// Copy, paste and what a program may do with the clipboard, against real terminals.
@MainActor
@Suite(.serialized)
final class TerminalClipboardTests {
  private let pasteboard = NSPasteboard.withUniqueName()
  private let systemPasteboard = GhosttyRuntime.pasteboard
  private let systemPresent = TerminalClipboardQuestion.present
  private var questions: [TerminalClipboardQuestion] = []
  private var windows: [NSWindow] = []

  init() {
    GhosttyRuntime.pasteboard = pasteboard
    TerminalClipboardQuestion.present = { [unowned self] question, _ in
      MainActor.assumeIsolated { self.questions.append(question) }
    }
  }

  isolated deinit {
    GhosttyRuntime.pasteboard = systemPasteboard
    TerminalClipboardQuestion.present = systemPresent
    pasteboard.releaseGlobally()
  }

  // MARK: - Helpers

  private func terminal(_ script: String) -> GhosttyTerminalNSView {
    let view = GhosttyTerminalNSView(
      command: ["/bin/sh", "-c", script], workingDirectory: nil, environment: [:])
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    windows.append(window)
    return view
  }

  /// Asks the terminal something and prints the answer it gets and whatever comes after it,
  /// control bytes spelled out.
  private func terminal(asking request: String) -> GhosttyTerminalNSView {
    terminal(
      "take() { dd bs=4096 count=1 2>/dev/null | od -An -c | tr -d ' \\n'; }; "
        + "stty -echo -icanon min 0 time 50; printf '\(request)'; answer=$(take); "
        + "stty time 5; rest=$(take); "
        + "printf 'ANSWER[%s]REST[%s]END' \"$answer\" \"$rest\"; exec cat")
  }

  private func put(_ text: String) {
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }

  private func shown(_ view: GhosttyTerminalNSView) -> String {
    (view.shownText ?? "").replacingOccurrences(of: "\n", with: "")
  }

  private func wait(_ seconds: Double = 20, until done: () -> Bool) async throws -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done() {
      if Date() > end { return false }
      try await Task.sleep(for: .milliseconds(20))
    }
    return true
  }

  private func press(
    _ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags = .command,
    on view: GhosttyTerminalNSView
  ) throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
        keyCode: code))
    view.keyDown(with: event)
  }

  private func paste(into view: GhosttyTerminalNSView) throws { try press("v", code: 9, on: view) }

  private func readyTerminal(_ setup: String = "") async throws -> GhosttyTerminalNSView {
    let view = terminal("\(setup) printf READY; exec cat")
    #expect(try await wait { shown(view).contains("READY") })
    return view
  }

  // MARK: - The person's own copy and paste

  @Test
  func anOrdinaryPasteArrivesWithoutAQuestion() async throws {
    let view = try await readyTerminal()
    put("grüße-42")
    try paste(into: view)
    #expect(try await wait { shown(view).contains("grüße-42") })
    #expect(questions.isEmpty)
  }

  @Test
  func aCopyReachesThePasteboard() async throws {
    let view = try await readyTerminal()
    for action in ["select_all", "copy_to_clipboard"] {
      #expect(ghostty_surface_binding_action(view.surface, action, UInt(action.utf8.count)))
    }
    #expect(try await wait { pasteboard.string(forType: .string)?.contains("READY") == true })
    #expect(questions.isEmpty)
  }

  private func mouse(
    _ type: NSEvent.EventType, _ x: CGFloat, on view: GhosttyTerminalNSView, clicks: Int = 1
  ) throws -> NSEvent {
    try #require(
      NSEvent.mouseEvent(
        with: type, location: NSPoint(x: x, y: view.bounds.height - 8), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
        eventNumber: 0, clickCount: clicks, pressure: 1))
  }

  @Test
  func selectingTextWithTheMouseCopiesIt() async throws {
    put("before")
    let view = try await readyTerminal("printf '\\033[2J\\033[Hselect-42 ';")
    view.mouseMoved(with: try mouse(.mouseMoved, 2, on: view))
    view.mouseDown(with: try mouse(.leftMouseDown, 2, on: view))
    view.mouseDragged(with: try mouse(.leftMouseDragged, 300, on: view))
    view.mouseUp(with: try mouse(.leftMouseUp, 300, on: view))
    #expect(
      try await wait(5) { pasteboard.string(forType: .string)?.contains("select-42") == true })
  }

  @Test
  func aMiddleClickPastes() async throws {
    let view = try await readyTerminal()
    put("middle-42")
    view.mouseMoved(with: try mouse(.mouseMoved, 40, on: view))
    let click = try mouse(.otherMouseDown, 40, on: view).cgEvent
    click?.setIntegerValueField(.mouseEventButtonNumber, value: 2)
    view.otherMouseDown(with: try #require(click.flatMap(NSEvent.init(cgEvent:))))
    #expect(try await wait(5) { shown(view).contains("middle-42") })
    #expect(questions.isEmpty)
  }

  /// A program can ask for a list of types in place of the pasted text. It would then read
  /// the clipboard itself, which is refused, and the paste would be lost.
  @Test
  func aPasteStaysAPasteWhenTheProgramAskedForPasteEvents() async throws {
    let view = try await readyTerminal("printf '\\033[?5522h';")
    put("event-42")
    try paste(into: view)
    #expect(try await wait(5) { shown(view).contains("event-42") })
    #expect(questions.isEmpty)
  }

  @Test
  func anUnsafePasteIsAskedAboutAlsoWithPasteEvents() async throws {
    let view = try await readyTerminal("printf '\\033[?5522h';")
    put("first-42\nsecond-42\n")
    try paste(into: view)
    try await Task.sleep(for: .milliseconds(500))
    #expect(!shown(view).contains("first-42"))
    try #require(questions.first).answer(true)
    #expect(try await wait { shown(view).contains("second-42") })
    #expect(questions.count == 1)
  }

  @Test
  func anUnsafePasteWaitsForAYes() async throws {
    let view = try await readyTerminal()
    put("first-42\nsecond-42\n")
    try paste(into: view)
    try await Task.sleep(for: .milliseconds(500))
    #expect(!shown(view).contains("first-42"))
    let question = try #require(questions.first)
    #expect(question.kind == .paste)
    #expect(question.text == "first-42\nsecond-42\n")

    put("changed-meanwhile")
    question.answer(true)
    #expect(try await wait { shown(view).contains("second-42") })
    #expect(!shown(view).contains("changed-meanwhile"))
    #expect(questions.count == 1)
  }

  @Test
  func anUnsafePasteIsDroppedAfterANo() async throws {
    let view = try await readyTerminal()
    put("first-42\nsecond-42\n")
    try paste(into: view)
    let question = try #require(questions.first)
    question.answer(false)
    question.answer(true)
    put("later-42")
    try paste(into: view)
    #expect(try await wait { shown(view).contains("later-42") })
    #expect(!shown(view).contains("first-42"))
  }

  @Test
  func closingTheTerminalAnswersItsQuestionWithNo() async throws {
    let store = TerminalSurfaceStore()
    let id = UUID()
    let view = store.surface(for: id) { terminal("printf READY; exec cat") }
    #expect(try await wait { shown(view).contains("READY") })
    put("first-42\nsecond-42\n")
    try paste(into: view)
    let question = try #require(questions.first)
    var dismissed = 0
    question.dismiss = { dismissed += 1 }
    store.retire([id])
    #expect(!question.isOpen)
    #expect(dismissed == 1)
    question.answer(true)
    #expect(dismissed == 1)
  }

  @Test
  func theEndOfTheProgramAnswersItsQuestionWithNo() async throws {
    let view = try await readyTerminal()
    put("first-42\nsecond-42\n")
    try paste(into: view)
    let question = try #require(questions.first)
    view.handleSurfaceClosed(processAlive: false)
    #expect(!question.isOpen)
  }

  @Test
  func aTerminalThatGoesAwayAnswersItsQuestionWithNo() async throws {
    var view: GhosttyTerminalNSView? = try await readyTerminal()
    put("first-42\nsecond-42\n")
    try autoreleasepool { try paste(into: #require(view)) }
    let question = try #require(questions.first)
    autoreleasepool {
      windows.last?.contentView = nil
      view = nil
    }
    #expect(try await wait { !question.isOpen })
  }

  // MARK: - Programs

  @Test
  func aProgramCannotReadTheClipboard() async throws {
    put("SECRET-42")
    let view = terminal(asking: "\\033]52;c;?\\007")
    #expect(try await wait { shown(view).contains("]END") })
    #expect(!shown(view).contains(Data("SECRET-42".utf8).base64EncodedString()))
    #expect(!shown(view).contains("SECRET-42"))
    // The empty answer, so the program does not wait for one.
    #expect(shown(view).contains("ANSWER[033]52;c;033\\]REST[]END"))
    #expect(questions.isEmpty)
  }

  @Test(arguments: ["text/plain", "."])
  func aProgramCannotReadTheClipboardByTheKittyProtocol(types: String) async throws {
    put("SECRET-42")
    let payload = Data(types.utf8).base64EncodedString()
    let view = terminal(asking: "\\033]5522;type=read;\(payload)\\033\\\\")
    #expect(try await wait { shown(view).contains("]END") })
    #expect(!shown(view).contains(Data("SECRET-42".utf8).base64EncodedString()))
    #expect(!shown(view).contains("SECRET-42"))
    #expect(shown(view).contains("status=EPERM"))
    #expect(questions.isEmpty)
  }

  /// A question on screen can let the main queue run while the person's key is being handled,
  /// and with it a request that a program sent before.
  @Test(arguments: ["text/plain", "."])
  func aProgramCannotReadTheClipboardDuringAKeyPress(types: String) async throws {
    put("SECRET-42")
    let payload = Data(types.utf8).base64EncodedString()
    let view = terminal(
      "stty -echo; printf READY; read go; printf '\\033]5522;type=read;\(payload)\\033\\\\'; "
        + "stty -icanon min 0 time 20; "
        + "printf 'GOT[%s]END' \"$(cat | od -An -c | tr -d ' \\n')\"; exec cat")
    #expect(try await wait { shown(view).contains("READY") })
    view.insertText("go", replacementRange: NSRange(location: NSNotFound, length: 0))
    try press("\r", code: 36, modifiers: [], on: view)
    // The request arrives and stays waiting, because the main thread is held here.
    Thread.sleep(forTimeInterval: 1)
    view.handlingInput { GhosttyRuntime.shared.tick() }
    #expect(try await wait { shown(view).contains("]END") })
    #expect(!shown(view).contains("SECRET-42"))
    #expect(!shown(view).contains(Data("SECRET-42".utf8).base64EncodedString()))
    #expect(shown(view).contains("status=EPERM"))
    #expect(questions.isEmpty)
  }

  @Test
  func aProgramStillWritesTheClipboard() async throws {
    let payload = Data("written-42".utf8).base64EncodedString()
    let view = terminal("printf '\\033]52;c;\(payload)\\007'; exec cat")
    #expect(try await wait { pasteboard.string(forType: .string) == "written-42" })
    #expect(questions.isEmpty)
    withExtendedLifetime(view) {}
  }

  @Test
  func aWriteThatNeedsAYesWaitsForIt() async throws {
    put("before")
    let view = try await readyTerminal()
    let text = "written-42 and more"
    func write() {
      "text/plain".withCString { mime in
        text.withCString { data in
          var content = ghostty_clipboard_content_s(mime: mime, data: data, len: 10)
          GhosttyRuntime.writeClipboard(
            Unmanaged.passUnretained(view).toOpaque(), content: &content, len: 1, confirm: true)
        }
      }
    }
    write()
    #expect(pasteboard.string(forType: .string) == "before")
    try #require(questions.first).answer(false)
    #expect(pasteboard.string(forType: .string) == "before")
    write()
    let question = try #require(questions.last)
    #expect(question.kind == .write)
    question.answer(true)
    #expect(pasteboard.string(forType: .string) == "written-42")
  }

  // MARK: - Rules

  @Test
  func onlyPastesAndWritesAreAskedAbout() {
    for request in [
      GHOSTTY_CLIPBOARD_REQUEST_PASTE, GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
      GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE,
    ] {
      #expect(TerminalClipboardQuestion.answer(to: request) == .ask)
    }
    for request in [
      GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ, GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ,
      GHOSTTY_CLIPBOARD_REQUEST_LIST, ghostty_clipboard_request_e(rawValue: 99),
    ] {
      #expect(TerminalClipboardQuestion.answer(to: request) == .refuse)
    }
  }

  @Test
  func theQuestionShowsWhatCannotBeSeen() {
    #expect(TerminalClipboardQuestion.shown("a\tb\nc") == "a\tb\nc")
    #expect(
      TerminalClipboardQuestion.shown("a\u{1B}[201~\r\u{202E}b\u{7F}")
        == "a␛[201~␍<U+202E>b␡")
    #expect(
      TerminalClipboardQuestion.shown(String(repeating: "x", count: 20_003))
        .hasSuffix("and 3 more characters that are not shown here"))
  }

  /// Text below the visible part of the box must not go unnoticed.
  @Test
  func theQuestionSaysHowMuchTextThereIs() {
    let hidden = "echo hi" + String(repeating: "\n", count: 51) + "rm -rf x\n"
    let alert = TerminalClipboardQuestion(kind: .paste, text: hidden) { _ in }.alert()
    #expect(alert.informativeText.contains("52 lines, 67 characters"))
    #expect(TerminalClipboardQuestion.size(of: "a") == "1 line, 1 character")
    #expect(TerminalClipboardQuestion.size(of: "a\r\nb\rc") == "3 lines, 6 characters")
    #expect(
      TerminalClipboardQuestion.size(of: String(repeating: "x", count: 20_003))
        == "1 line, 20,003 characters, of which only the first 20,000 are shown")
  }

  /// A program picks the moment of its write, so the person's next Return must not allow it.
  /// Return itself works in a key window only, and a test does not take the screen.
  @Test(arguments: [true, false])
  func returnAndEscapeOnTheQuestion(isPaste: Bool) async throws {
    var answers: [Bool] = []
    let question = TerminalClipboardQuestion(kind: isPaste ? .paste : .write, text: "x") {
      answers.append($0)
    }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.orderBack(nil)
    defer { window.close() }
    systemPresent(question, window)
    #expect(try await wait { window.attachedSheet != nil })
    let sheet = try #require(window.attachedSheet)
    #expect(sheet.defaultButtonCell?.title == (isPaste ? "Paste" : "Cancel"))
    #expect(!(sheet.firstResponder is NSTextView))
    let escape = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: sheet.windowNumber, context: nil, characters: "\u{1B}",
        charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
    #expect(sheet.performKeyEquivalent(with: escape))
    #expect(try await wait { !answers.isEmpty })
    #expect(answers == [false])
  }
}
