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
    if flags.contains(.command), window.performKeyEquivalent(with: event) { return }
    window.sendEvent(event)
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
  func besideNodTheMessageBoxGetsTheKeyboardBack() async throws {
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
    let hasBox = { [window] in
      (window.firstResponder as? NodComposerTextView.ComposerTextView)?.keepsKeyboard == false
    }
    #expect(await eventually(hasBox))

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
