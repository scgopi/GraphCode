import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// A pane that wants more room because the window grew makes it grow again, and AppKit ends
/// the app after a few hundred rounds.
@MainActor
@Suite(.serialized)
struct NodWindowSettlesTests {
  final class CountingWindow: ReleasingWindow {
    static let most = 40
    var passes = 0
    var resizes = 0

    /// AppKit's closing animation waits for the display. While that is off it never ends and
    /// holds a thread, and 64 of them stop every later test.
    override var animationBehavior: NSWindow.AnimationBehavior {
      get { .none }
      set {}
    }

    override func updateConstraintsIfNeeded() {
      passes += 1
      super.updateConstraintsIfNeeded()
    }

    /// The sizes in a test hold on a screen of any size: macOS fits a window to its screen when
    /// it is shown, and the runners have one of 1024 by 768.
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    /// Past `most` the window stays as it is, so that a fault is a failed test and not the end
    /// of the test host.
    override func setFrame(_ frame: NSRect, display: Bool) {
      if frame.size != self.frame.size { resizes += 1 }
      if resizes <= Self.most { super.setFrame(frame, display: display) }
    }
  }

  @MainActor
  @Observable
  final class Choice {
    var loop: StoreOf<LoopWorkspaceFeature>?
  }

  private struct Root: View {
    let choice: Choice

    var body: some View {
      NavigationSplitView {
        List { Text("Notes") }.navigationSplitViewColumnWidth(248)
      } detail: {
        if let loop = choice.loop { LoopWorkspaceView(store: loop) } else { Text("Choose a loop") }
      }
      .toolbar {
        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
      }
      .environment(\.colorScheme, .dark)
    }
  }

  enum Chat: CaseIterable { case answered, signedOut, lostHost }

  private func loop(_ root: URL, _ kind: Chat) -> StoreOf<LoopWorkspaceFeature> {
    let node = LoopNode(title: "Notes", loopType: .turnBased, checkDescription: "", backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: root.path,
      projectName: "billing")
    var log = NodLog(startingAt: Date().addingTimeInterval(-90))
    log.session()
    log.user("Hello", id: "u1")
    log.turn(1)
    if kind != .signedOut {
      log.say("Read [the notes](notes.md).", turn: 1, id: "a1")
    } else {
      log.failure("signInExpired", "You are not signed in.")
    }
    log.endTurn(1)
    var chat = NodChatFeature.State(
      nodeID: node.id, stateDirectory: root, loopTitle: node.title, loopType: .turnBased)
    chat.transcript = log.transcript
    chat.directory = root.path
    if kind == .lostHost {
      chat.hosted = NodHostedLoop(projectPath: "ssh://dev@build-box/srv/app", nodeID: node.id)
      chat.hostAway = "the connection was lost"
    }
    state.nodChat = chat
    return Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.sideChatClient = SideChatClient(
        start: { _ in }, stop: { _ in }, finish: { _ in }, isRunning: { _ in false },
        discard: { _ in })
      $0.sideFileClient = .liveValue
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: root)
      $0.orchestratorClient.send = { _ in }
      $0.continuousClock = ContinuousClock()
      $0.date = .init { Date() }
    }
  }

  private func open(_ size: CGSize, _ choice: Choice) async throws -> CountingWindow {
    let window = CountingWindow(
      contentViewController: NSHostingController(rootView: Root(choice: choice)))
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.alphaValue = 0
    window.setFrame(NSRect(origin: .zero, size: size), display: false)
    // Only a window on the screen goes through AppKit's own rounds.
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(400))
    #expect(window.frame.size == size)
    return window
  }

  private func take(_ name: String, in window: CountingWindow, _ step: () -> Void) async throws {
    window.resizes = 0
    withAnimation(.easeOut(duration: 0.2)) { step() }
    try await Task.sleep(for: .milliseconds(900))
    // On GitHub's Macs the first web page of a process still had layout passes after that; why
    // is not known. What never rests is found all the same.
    var resizes = 0
    for _ in 0..<30 {
      window.passes = 0
      resizes = window.resizes
      try await Task.sleep(for: .milliseconds(300))
      if window.passes <= 10 { break }
    }
    #expect(window.passes <= 10, "\(name): \(window.passes) passes at rest")
    #expect(window.resizes == resizes, "\(name): still resized at rest")
  }

  private func steps(_ store: StoreOf<LoopWorkspaceFeature>, _ notes: URL) throws
    -> [(String, () -> Void)]
  {
    let web = try #require(URL(string: "http://127.0.0.1:9/"))
    return [
      ("a web page", { store.send(.side(.linkOpened(.page(web)))) }),
      (
        "a file",
        { store.send(.side(.linkOpened(.file(path: notes.path, lines: nil, section: nil)))) }
      ),
      ("the wide panel", { store.send(.side(.widened)) }),
      ("no panel", { store.send(.side(.toggled)) }),
      ("a side chat", { store.send(.side(.latestChatOpened)) }),
    ]
  }

  private func folder() throws -> (root: URL, notes: URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("window-settles-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let notes = root.appendingPathComponent("notes.md")
    try Data(NodDesignFixtures.everything.utf8).write(to: notes)
    return (root, notes)
  }

  @Test(arguments: [640.0, 900, 1300, 1900], Chat.allCases)
  func choosingALoopAndOpeningSomethingBesideItSettles(_ width: Double, _ kind: Chat)
    async throws
  {
    let (root, notes) = try folder()
    let choice = Choice()
    let size = CGSize(width: width, height: 480)
    let window = try await open(size, choice)
    defer { window.close() }
    let store = loop(root, kind)
    for (name, step) in [("the loop", { choice.loop = store })] + (try steps(store, notes)) {
      try await take(name, in: window, step)
      #expect(window.resizes == 0, "\(name): resized \(window.resizes) times")
      #expect(window.frame.size == size, "\(name): \(window.frame.size)")
    }
  }

  /// With the display on the animations end by themselves, so this looks at the setting too.
  @Test
  func closedWindowsLeaveNoAnimationBehind() async throws {
    let before = try Self.animations()
    for _ in 0..<3 {
      let window = try await open(CGSize(width: 640, height: 480), Choice())
      #expect(window.animationBehavior == .none)
      window.close()
    }
    try await Task.sleep(for: .seconds(1))
    #expect(try Self.animations() <= before)
  }

  @Test
  func aClosedWindowLetsGoOfWhatItShows() async throws {
    let (root, _) = try folder()
    let choice = Choice()
    weak var shown: NSView?
    do {
      let window = try await open(CGSize(width: 900, height: 480), choice)
      try await take("the loop", in: window) { choice.loop = loop(root, .answered) }
      shown = window.contentView
      #expect(shown != nil)
      window.close()
    }
    for _ in 0..<50 where shown != nil { try await Task.sleep(for: .milliseconds(100)) }
    #expect(shown == nil)
  }

  /// The threads of this process that wait for an AppKit animation.
  private static func animations() throws -> Int {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
    defer { try? FileManager.default.removeItem(at: file) }
    let sample = Process()
    sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
    sample.arguments = ["\(getpid())", "1", "-file", file.path]
    sample.standardOutput = FileHandle.nullDevice
    sample.standardError = FileHandle.nullDevice
    try sample.run()
    sample.waitUntilExit()
    return try String(contentsOf: file, encoding: .utf8)
      .components(separatedBy: "[NSAnimation _runBlocking]").count - 1
  }

  @Test(arguments: Chat.allCases)
  func aWindowLowerThanThePaneGrowsOnceAndStays(_ kind: Chat) async throws {
    let (root, notes) = try folder()
    let choice = Choice()
    let window = try await open(CGSize(width: 900, height: 300), choice)
    defer { window.close() }
    let store = loop(root, kind)
    try await take("the loop", in: window) { choice.loop = store }
    #expect(window.resizes <= 1, "resized \(window.resizes) times")
    // AppKit counts the band of the title and the toolbar twice in a window's least height.
    let band = window.frame.height - window.contentLayoutRect.height
    let size = window.frame.size
    #expect(size.width == 900)
    #expect(size.height <= 320 + 2 * band, "\(size)")
    for (name, step) in try steps(store, notes) {
      try await take(name, in: window, step)
      #expect(window.resizes == 0, "\(name): resized \(window.resizes) times")
      #expect(window.frame.size == size, "\(name): \(window.frame.size)")
    }
  }
}
