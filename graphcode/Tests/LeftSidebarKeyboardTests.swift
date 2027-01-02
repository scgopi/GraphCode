import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// The keys of the sidebar on the left beside a real terminal.
@MainActor
@Suite(.serialized)
final class LeftSidebarKeyboardTests {
  private let file = FileManager.default.temporaryDirectory
    .appendingPathComponent("left-keys-\(UUID().uuidString)")
  private let surface = UUID()
  private var window = NSWindow()
  private let sent = Sent()
  private let store: StoreOf<AppFeature>

  @MainActor
  private final class Sent { var opened: [SidebarItem] = [] }

  private struct Beside: View {
    let store: StoreOf<AppFeature>
    let surface: UUID

    var body: some View {
      HStack(spacing: 0) {
        AppSidebarView(store: store, offersCodespaces: false).frame(width: 280)
        GhosttyTerminalView(
          surfaceID: surface, sessionName: "left-keys", launchesClaudeCode: false,
          workingDirectory: nil, isActive: store.detailSelection == nil, onProcessExited: { _ in })
      }
      .frame(width: 1000, height: 800)
    }
  }

  init() async throws {
    let sent = sent
    var state = LeftSidebarBench.state()
    state.sidebar.folds.openLoops = []
    store = Store(initialState: state) {
      Reduce<AppFeature.State, AppFeature.Action> { state, action in
        MainActor.assumeIsolated {
          switch action {
          case .projectHeaderTapped(let path):
            sent.opened.append(.folder(path))
            state.detailSelection = .project(path)
          case .projects(.element(let path, .nodeTapped(let id))):
            sent.opened.append(.loop(id, in: path))
          case .sidebar(.folderToggled(let path)):
            state.sidebar.folds.folders.formSymmetricDifference([path])
          case .sidebar(.loopToggled(let id)):
            state.sidebar.folds.openLoops.formSymmetricDifference([id])
          default: break
          }
        }
        return .none
      }
    }
    let path = file.path
    _ = TerminalSurfaceStore.shared.surface(for: surface) {
      GhosttyTerminalNSView(
        command: ["/bin/sh", "-c", "stty raw -echo; : > '\(path)'; exec cat >> '\(path)'"],
        workingDirectory: nil, environment: [:])
    }
    window = SidebarBench.window(
      Beside(store: store, surface: surface), CGSize(width: 1000, height: 800))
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

  private func key(
    _ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []
  ) throws -> NSEvent {
    try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: code))
  }

  private func arrow(_ code: UInt16) async throws {
    let letters: [UInt16: String] = [
      123: "\u{F702}", 124: "\u{F703}", 125: "\u{F701}", 126: "\u{F700}",
    ]
    window.sendEvent(try key(letters[code] ?? "", code, [.numericPad, .function]))
    try await Task.sleep(for: .milliseconds(60))
  }

  private func click(_ point: CGPoint) async throws {
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      window.sendEvent(
        try #require(
          NSEvent.mouseEvent(
            with: kind, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
    }
    try await Task.sleep(for: .milliseconds(100))
  }

  @Test func theTerminalKeepsItsArrows() async throws {
    try await arrow(125)
    try await arrow(126)
    #expect(await eventually { self.inTerminal.filter { $0 == "\u{1B}" }.count == 2 })
    #expect(sent.opened.isEmpty)
  }

  /// A menu's keys reach it only if the terminal lets them go.
  @Test func theTerminalLetsTheMenusKeysGo() throws {
    let terminal = try #require(window.firstResponder as? GhosttyTerminalNSView)
    for event in [
      try key("N", 45, [.command, .shift]), try key("1", 18, [.command, .control]),
      try key("2", 19, [.command, .control]), try key("k", 40, [.command]),
    ] {
      #expect(!terminal.performKeyEquivalent(with: event), "\(event)")
    }
    #expect(inTerminal.isEmpty)
  }

  @Test func theMenusHaveTheKeysOnce() throws {
    func all(_ menu: NSMenu) -> [NSMenuItem] {
      menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) }
    }
    let items = all(try #require(NSApp.mainMenu))
    for (key, flags) in [
      ("n", NSEvent.ModifierFlags([.command, .shift])), ("1", [.command, .control]),
      ("2", [.command, .control]),
    ] {
      let having = items.filter { item in
        let isUpper = item.keyEquivalent != item.keyEquivalent.lowercased()
        let itsFlags = item.keyEquivalentModifierMask.union(isUpper ? .shift : [])
        return item.keyEquivalent.lowercased() == key && itsFlags == flags
      }
      #expect(having.count == 1, "\(key): \(having.map(\.title))")
    }
  }

  @Test func arrowsMoveAndOnlyReturnOpens() async throws {
    // The folder graphcode: below the tabs, the two commands, Graph and the heading.
    try await click(CGPoint(x: 90, y: 800 - 38 - 90 - 40 - 15))
    #expect(sent.opened == [.folder("/tmp/left/graphcode")])
    #expect(!(window.firstResponder is GhosttyTerminalNSView))
    try await arrow(125)
    try await arrow(125)
    #expect(sent.opened.count == 1, "moving opens nothing")
    window.sendEvent(try key("\r", 36))
    let second = store.projects[1].graph.nodes[1].id
    #expect(await eventually { self.sent.opened.last == .loop(second, in: "/tmp/left/graphcode") })

    try await arrow(123)
    try await arrow(123)
    #expect(await eventually { self.store.sidebar.folds.folders.contains("/tmp/left/graphcode") })
    try await arrow(124)
    #expect(await eventually { !self.store.sidebar.folds.folders.contains("/tmp/left/graphcode") })
    #expect(inTerminal.isEmpty)
  }
}
