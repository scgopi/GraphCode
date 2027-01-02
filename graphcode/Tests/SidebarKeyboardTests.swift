import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Typing in the sidebar beside a real terminal: what is typed in a field arrives there and never
/// in the loop, and the terminal has the keyboard again afterwards.
@MainActor
@Suite(.serialized)
final class SidebarKeyboardTests {
  private let file = FileManager.default.temporaryDirectory
    .appendingPathComponent("sidebar-keys-\(UUID().uuidString)")
  private let surface = UUID()
  private var window = NSWindow()
  private let store: StoreOf<LoopWorkspaceFeature>

  @Observable
  final class Updates { var count = 0 }

  private let updates = Updates()

  private struct Beside: View {
    let updates: Updates
    let store: StoreOf<LoopWorkspaceFeature>
    let surface: UUID

    var body: some View {
      HStack(spacing: 0) {
        GhosttyTerminalView(
          surfaceID: surface, sessionName: "sidebar-keys-\(updates.count)",
          launchesClaudeCode: false,
          workingDirectory: nil, isActive: !store.isSideFocused, onProcessExited: { _ in })
        SidebarBenchView(store: store, width: 420)
      }
      .frame(width: 1000, height: 800)
    }
  }

  init() async throws {
    store = SidebarBench.store(SidebarBench.state(SidebarBench.graph()))
    let path = file.path
    // Registered first, so that the view shows this program and starts no session.
    _ = TerminalSurfaceStore.shared.surface(for: surface) {
      GhosttyTerminalNSView(
        command: ["/bin/sh", "-c", "stty raw -echo; : > '\(path)'; exec cat >> '\(path)'"],
        workingDirectory: nil, environment: [:])
    }
    window = SidebarBench.window(
      Beside(updates: updates, store: store, surface: surface), CGSize(width: 1000, height: 800))
    let window = window
    try #require(await eventually { FileManager.default.fileExists(atPath: path) })
    try #require(await eventually { window.firstResponder is GhosttyTerminalNSView })
  }

  isolated deinit {
    window.close()
    TerminalSurfaceStore.shared.retire([surface])
    try? FileManager.default.removeItem(at: file)
  }

  private var inTerminal: String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

  private func press(
    _ characters: String, code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []
  ) async throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: code))
    // Through the queue, where the app's monitors see it.
    NSApp.postEvent(event, atStart: false)
    let next = try #require(
      NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .default, dequeue: true))
    if flags.contains(.command), window.performKeyEquivalent(with: next) { return }
    window.sendEvent(next)
    await Task.yield()
  }

  private func type(_ text: String) async throws {
    for letter in text { try await press(String(letter)) }
  }

  private func escape() async throws { try await press("\u{1B}", code: 53) }

  /// A terminal takes the keyboard with every update of its view, one turn later.
  private func graphChanges() async throws {
    for _ in 0..<5 {
      updates.count += 1
      try await Task.sleep(for: .milliseconds(30))
    }
  }

  private var terminalHasIt: Bool { window.firstResponder is GhosttyTerminalNSView }

  @Test
  func searchKeepsTheKeyboardAndGivesItBack() async throws {
    try await type("before")
    #expect(await eventually { self.inTerminal == "before" })

    store.send(.sidebar(.search(.asked)))
    #expect(await eventually { KeyboardKeeper.holds(self.window.firstResponder) })
    try await type("rel")
    try await graphChanges()
    try await type("ease")
    #expect(await eventually { self.store.sidebar.search.text == "release" })
    #expect(KeyboardKeeper.holds(window.firstResponder))

    try await escape()
    #expect(store.sidebar.search.text.isEmpty)
    #expect(KeyboardKeeper.holds(window.firstResponder), "the first Esc only clears")
    try await escape()
    #expect(await eventually { self.terminalHasIt })
    try await type("after")
    #expect(await eventually { self.inTerminal == "beforeafter" })
  }

  @Test
  func theNoteKeepsTheKeyboardThroughTopicAndCancel() async throws {
    try await click(CGPoint(x: 700, y: 28))
    #expect(await eventually { self.store.sidebar.note.isOpen })
    #expect(await eventually { KeyboardKeeper.holds(self.window.firstResponder) })
    try await type("wait")
    try await graphChanges()
    try await press("\r", code: 36)
    try await type("for it")
    #expect(await eventually { self.store.sidebar.note.text == "wait\nfor it" })

    try await press("\t", code: 48)
    #expect(
      await eventually {
        KeyboardKeeper.holds(self.window.firstResponder)
          && !(self.window.firstResponder is NodComposerTextView.ComposerTextView)
      })
    try await type("ci")
    try await graphChanges()
    #expect(await eventually { self.store.sidebar.note.topic == "ci" })
    #expect(store.sidebar.note.text == "wait\nfor it")

    try await escape()
    #expect(await eventually { self.terminalHasIt })
    try await type("x")
    #expect(await eventually { self.inTerminal == "x" })
    #expect(store.sidebar.note.text == "wait\nfor it", "closing keeps the text")
  }

  @Test
  func commandArrowsMoveTheCaretInTheField() async throws {
    store.send(.sidebar(.search(.asked)))
    #expect(await eventually { KeyboardKeeper.holds(self.window.firstResponder) })
    try await type("bc")
    try await press("\u{F702}", code: 123, [.command, .numericPad, .function])
    try await type("a")
    try await press("\u{F703}", code: 124, [.command, .numericPad, .function])
    try await type("d")
    #expect(await eventually { self.store.sidebar.search.text == "abcd" })
    #expect(inTerminal.isEmpty)
  }

  @Test
  func aClickOnAMessageLeavesTheTerminalTheKeyboard() async throws {
    try await click(CGPoint(x: 760, y: 330))
    #expect(await eventually { self.store.sidebar.openMessage != nil })
    try await graphChanges()
    #expect(await eventually { self.terminalHasIt })
    try await type("y")
    #expect(await eventually { self.inTerminal == "y" })
  }

  @Test
  func commandCCopiesWhatWasSelectedLast() async throws {
    let (board, done) = ownClipboard()
    defer { done() }
    let message = try await openMessage()
    try await drag(message, from: CGPoint(x: 2, y: 10), to: CGPoint(x: 150, y: 10))
    let chosen = selected(message)
    try #require(chosen.count > 5)
    #expect(terminalHasIt, "selecting never takes the keyboard")
    try await type("typed")
    #expect(await eventually { self.inTerminal == "typed" }, "letters go on to the loop at once")
    try await graphChanges()
    try await press("c", code: 8, .command)
    #expect(board.string(forType: .string) == chosen)
    try await press("\u{3}", code: 8, .control)
    #expect(await eventually { self.inTerminal == "typed\u{3}" }, "⌃C is the loop's alone")
    #expect(selected(message) == chosen)
    #expect(store.sidebar.openMessage != nil, "a drag does not fold the message")

    let terminal = try #require(window.firstResponder as? GhosttyTerminalNSView)
    try await drag(terminal, from: CGPoint(x: 4, y: 12), to: CGPoint(x: 60, y: 12))
    #expect(selected(message).isEmpty, "the newer selection is the terminal's")
    board.clearContents()
    try await press("c", code: 8, .command)
    let copied = try #require(board.string(forType: .string))
    #expect(copied == terminal.shownText && copied != chosen, "copied \(copied)")

    try await drag(message, from: CGPoint(x: 2, y: 10), to: CGPoint(x: 150, y: 10))
    board.clearContents()
    try await press("c", code: 8, .command)
    #expect(board.string(forType: .string) == chosen, "and back, though the terminal still has one")
    #expect(inTerminal == "typed\u{3}")

    try await press("a", code: 0, .command)
    #expect(selected(message).isEmpty, "all of the terminal is selected now")
  }

  @Test
  func aMessageInAHiddenTabDoesNotAnswer() throws {
    let (board, done) = ownClipboard()
    defer { done() }
    let text = SidebarMessageTextView.make()
    text.show("Until you decide, I build nothing.", marks: [], color: .clear)
    text.setSelectedRange(NSRange(location: 0, length: 5))
    let tab = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
    tab.addSubview(text)
    let copy = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
        context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false,
        keyCode: 8))
    tab.alphaValue = 0
    #expect(!text.performKeyEquivalent(with: copy))
    #expect(board.string(forType: .string) == nil)
    tab.alphaValue = 1
    #expect(text.performKeyEquivalent(with: copy))
    #expect(board.string(forType: .string) == "Until")
  }

  @Test
  func aClickOnTheTextEndsASelectionAndTheNextOneFolds() async throws {
    let message = try await openMessage()
    try await drag(message, from: CGPoint(x: 2, y: 10), to: CGPoint(x: 150, y: 10))
    try #require(!selected(message).isEmpty)
    try await drag(message, from: CGPoint(x: 40, y: 10), to: nil)
    #expect(selected(message).isEmpty)
    #expect(store.sidebar.openMessage != nil)
    try await drag(message, from: CGPoint(x: 40, y: 10), to: nil)
    #expect(store.sidebar.openMessage == nil)
  }

  @Test
  func besideNodCommandCCopiesTheMessageAndTypingGoesToTheBox() async throws {
    let (board, done) = ownClipboard()
    defer { done() }
    _ = try await showNod()
    let message = try await openMessage()
    try await drag(message, from: CGPoint(x: 2, y: 10), to: CGPoint(x: 150, y: 10))
    let chosen = selected(message)
    try #require(chosen.count > 5)
    try await type("hi")
    let box = try #require(window.firstResponder as? NodComposerTextView.ComposerTextView)
    #expect(box.string == "hi")
    try await press("c", code: 8, .command)
    #expect(board.string(forType: .string) == chosen)

    try await press("\u{F702}", code: 123, [.shift, .numericPad, .function])
    #expect(box.selectedRange().length == 1)
    #expect(selected(message).isEmpty, "the newer selection is in the box")
    board.clearContents()
    try await press("c", code: 8, .command)
    #expect(board.string(forType: .string) == nil, "the message no longer answers")
  }

  private func ownClipboard() -> (NSPasteboard, () -> Void) {
    let board = NSPasteboard(name: NSPasteboard.Name("graphcode-test-\(UUID().uuidString)"))
    let (sidebar, terminal) = (SidebarClipboard.board, GhosttyRuntime.pasteboard)
    SidebarClipboard.board = board
    GhosttyRuntime.pasteboard = board
    return (
      board,
      {
        SidebarClipboard.board = sidebar
        GhosttyRuntime.pasteboard = terminal
        board.releaseGlobally()
      }
    )
  }

  private func openMessage() async throws -> SidebarMessageTextView {
    try await click(CGPoint(x: window.frame.width - 240, y: 330))
    let isThere = await eventually {
      (self.window.contentView?.firstMessageText?.bounds.width ?? 0) > 200
    }
    #expect(isThere)
    return try #require(window.contentView?.firstMessageText)
  }

  private func selected(_ view: NSTextView) -> String {
    (view.string as NSString).substring(with: view.selectedRange())
  }

  /// Through the app's own queue, as from a real mouse. With no end it is a click.
  private func drag(_ view: NSView, from start: CGPoint, to end: CGPoint?) async throws {
    func event(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
      let y = view.isFlipped ? point.y : view.bounds.height - point.y
      return try #require(
        NSEvent.mouseEvent(
          with: kind, location: view.convert(CGPoint(x: point.x, y: y), to: nil),
          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
          pressure: kind == .leftMouseUp ? 0 : 1))
    }
    var events = [try event(.leftMouseDown, start)]
    if let end {
      for step in 1...5 {
        let part = CGFloat(step) / 5
        events.append(
          try event(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * part, y: start.y)))
      }
    }
    events.append(try event(.leftMouseUp, end ?? start))
    for event in events { NSApp.postEvent(event, atStart: false) }
    while let next = NSApp.nextEvent(
      matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp], until: nil, inMode: .default,
      dequeue: true)
    {
      NSApp.sendEvent(next)
    }
    // Two drags in one place are no double click.
    try await Task.sleep(for: .milliseconds(700))
  }

  @Test
  func besideNodTheMessageBoxGetsTheKeyboardBack() async throws {
    let nod = try await showNod()
    let hasBox = { [window] in Self.hasBox(window) }

    nod.send(.sidebar(.search(.asked)))
    #expect(await eventually { KeyboardKeeper.holds(self.window.firstResponder) })
    try await type("release")
    #expect(await eventually { nod.sidebar.search.text == "release" })
    try await escape()
    try await escape()
    #expect(await eventually(hasBox))
    try await type("hi")
    #expect(nod.sidebar.search.text.isEmpty)
    #expect((window.firstResponder as? NSTextView)?.string == "hi")
  }

  private static func hasBox(_ window: NSWindow) -> Bool {
    (window.firstResponder as? NodComposerTextView.ComposerTextView)?.keepsKeyboard == false
  }

  private func showNod() async throws -> StoreOf<LoopWorkspaceFeature> {
    var state = SidebarBench.state(SidebarBench.graph())
    var chat = NodChatFeature.State(
      nodeID: state.node.id, stateDirectory: URL(fileURLWithPath: "/tmp/none"),
      loopTitle: "Monetization", loopType: .goalBased, goal: "Every paid route enforces the cap")
    chat.transcript = NodLog.monetization.transcript
    state.nodChat = chat
    let nod = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = .replaying(NodLog.monetization.records)
      $0.continuousClock = ContinuousClock()
    }
    window.close()
    window = SidebarBench.window(BesideNod(store: nod), CGSize(width: 1100, height: 800))
    nod.send(.sidebar(.keyboardLeft))
    let isReady = await eventually { Self.hasBox(self.window) }
    #expect(isReady)
    return nod
  }

  private struct BesideNod: View {
    let store: StoreOf<LoopWorkspaceFeature>

    var body: some View {
      HStack(spacing: 0) {
        if let chat = store.scope(state: \.nodChat, action: \.nodChat) {
          NodChatPaneView(store: chat, projectName: "graphcode")
            .environment(
              \.nodPaneFocus,
              NodPaneFocus(isActive: !store.isSideFocused, request: store.chatFocusRequests))
        }
        SidebarBenchView(store: store, width: 420)
      }
      .frame(width: 1100, height: 800)
    }
  }

  private func click(_ point: CGPoint) async throws {
    func event(_ kind: NSEvent.EventType) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: kind, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
    }
    let up = try event(.leftMouseUp)
    window.sendEvent(try event(.leftMouseDown))
    window.sendEvent(up)
    try await Task.sleep(for: .milliseconds(100))
  }
}

extension NSView {
  fileprivate var firstMessageText: SidebarMessageTextView? {
    if let text = self as? SidebarMessageTextView { return text }
    for child in subviews {
      if let found = child.firstMessageText { return found }
    }
    return nil
  }
}
