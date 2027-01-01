import AppKit
import ComposableArchitecture
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Nothing a Nod chat shows may make the window larger. PNGs are written only when
/// `/tmp/nod-chat-renders` exists, as in `NodChatRenderTests`.
@MainActor
@Suite(.serialized)
struct NodWindowSizeTests {
  enum Beside: String, CaseIterable {
    case nothing, panel, widePanel, sideChat
    var hasPanel: Bool { self == .panel || self == .widePanel }
  }

  /// The app's window: on main before the repair a pane alone in its window did not grow for
  /// every chat that grew in this one.
  private struct Root: View {
    let store: StoreOf<LoopWorkspaceFeature>

    var body: some View {
      NavigationSplitView {
        List { Text("Notes") }.navigationSplitViewColumnWidth(248)
      } detail: {
        LoopWorkspaceView(store: store)
      }
      .toolbar {
        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
      }
      .environment(\.colorScheme, .dark)
    }
  }

  private struct Bench {
    let window: NSWindow
    let view: NSView
    let store: StoreOf<LoopWorkspaceFeature>

    @MainActor
    func settle(_ milliseconds: Int = 400) async throws {
      for _ in 0..<(milliseconds / 50) {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
      }
      view.layoutSubtreeIfNeeded()
    }
  }

  private func chat(_ id: UUID, _ root: URL, _ log: NodLog? = nil) -> NodChatFeature.State {
    var chat = NodChatFeature.State(
      nodeID: id, stateDirectory: root, loopTitle: "Notes", loopType: .turnBased)
    chat.transcript = log?.transcript ?? NodTranscript()
    chat.directory = root.path
    return chat
  }

  private func open(
    _ log: NodLog, in root: URL, beside: Beside = .nothing, size: CGSize,
    isAlone: Bool = false,
    change: (inout LoopWorkspaceFeature.State) -> Void = { _ in }
  ) async throws -> Bench {
    let node = LoopNode(title: "Notes", loopType: .turnBased, checkDescription: "", backend: .nod)
    var state = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: root.path,
      projectName: "billing")
    state.nodChat = chat(node.id, root, log)
    let tab = SidePanelTab(kind: beside == .sideChat ? .chat : .diff, startedAt: Date())
    switch beside {
    case .nothing: break
    case .panel, .widePanel:
      state.layout.side = SidePanel(tabs: [tab], selectedTabID: tab.id, isVisible: true)
      state.layout.side.width = beside == .widePanel ? SidePanel.widest : nil
    case .sideChat:
      state.layout.side.splitChat = tab
      var other = chat(tab.id, root)
      other.side = NodSideContext(knowsUpTo: Date())
      state.sideChats = [other]
    }
    change(&state)
    let store = Store(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.sideChatClient = SideChatClient(
        start: { _ in }, stop: { _ in }, finish: { _ in }, isRunning: { _ in false },
        discard: { _ in })
      $0.sideFileClient = .liveValue
      $0.sideDiffClient = SideDiffClient { _, _ in Self.longDiff }
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: root)
      $0.orchestratorClient.send = { _ in }
      $0.continuousClock = ContinuousClock()
      $0.date = .init { Date() }
    }
    let controller: NSViewController =
      isAlone
      ? NSHostingController(
        rootView: LoopWorkspaceView(store: store).environment(\.colorScheme, .dark))
      : NSHostingController(rootView: Root(store: store))
    let window = NodWindowSettlesTests.CountingWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    if isAlone {
      window.styleMask = .borderless
    } else {
      window.styleMask.insert(.fullSizeContentView)
      window.titlebarAppearsTransparent = true
    }
    window.alphaValue = 0
    window.setFrame(NSRect(origin: .zero, size: size), display: false)
    window.orderBack(nil)
    let bench = Bench(window: window, view: controller.view, store: store)
    try await bench.settle()
    return bench
  }

  private func folder() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("window-size-\(UUID())/billing", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent(Self.deep), withIntermediateDirectories: true)
    return root
  }

  private nonisolated static var longDiff: [SideDiffFile] {
    SideDiffParser.files(
      from: """
        diff --git a/changed.md b/changed.md
        --- a/changed.md
        +++ b/changed.md
        @@ -1,1 +1,1 @@
        -\(String(repeating: "old ", count: 900))
        +\(String(repeating: "new ", count: 900))
        """)
  }

  private static let deep = (1...9).map { "a-rather-long-folder-name-\($0)" }
    .joined(separator: "/")

  private static var notSignedIn: NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-90))
    log.session(model: "default", engine: "codex")
    log.user("Hello! Which model are you?", id: "u1")
    log.turn(1)
    log.failure(
      "signInExpired",
      "You are not signed in to ChatGPT in GraphCode. Sign in under Settings › Agents, "
        + "then send your message again.")
    log.endTurn(1)
    return log
  }

  private func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
    (view as? View).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
  }

  private func save(_ bench: Bench, _ name: String) throws {
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    let rep = try #require(bench.view.bitmapImageRepForCachingDisplay(in: bench.view.bounds))
    bench.view.cacheDisplay(in: bench.view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?
      .write(to: folder.appendingPathComponent("window-\(name).png"))
  }

  // MARK: Cards over the message box

  @Test(arguments: Beside.allCases)
  func askingToSignInDoesNotMakeTheWindowGrow(_ beside: Beside) async throws {
    let size = CGSize(width: 1500, height: 800)
    let bench = try await open(Self.notSignedIn, in: folder(), beside: beside, size: size)
    defer { bench.window.close() }
    #expect(bench.window.frame.size == size, "the notice")
    bench.store.send(.nodChat(.signInTapped))
    try await bench.settle()
    #expect(bench.window.frame.size == size, "the sign-in screen")
  }

  enum Card: String, CaseIterable { case signIn, outside, missing, sendError, lostHost }

  @Test(
    arguments: Card.allCases, [CGSize(width: 380, height: 330), CGSize(width: 1100, height: 360)])
  func aCardLeavesTheMessageBoxInViewAndScrolls(_ card: Card, _ size: CGSize) async throws {
    let root = try folder()
    var log = Self.notSignedIn
    if card != .signIn {
      let place =
        card == .missing
        ? root.path + "/nowhere.md"
        : root.deletingLastPathComponent().path + "/" + Self.deep + "/out.md"
      if card == .outside {
        let file = URL(fileURLWithPath: place)
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# Out".utf8).write(to: file)
      }
      log = Self.answer("Read [the notes](\(place)).")
    }
    let bench = try await open(log, in: root, size: size, isAlone: true) { state in
      if card == .sendError { state.nodChat?.sendError = "The message could not be sent." }
      if card == .lostHost {
        state.nodChat?.hosted = NodHostedLoop(
          projectPath: "ssh://dev@build-box/srv/app", nodeID: UUID())
        state.nodChat?.hostAway = "the connection was lost"
      }
    }
    defer { bench.window.close() }
    if card == .outside || card == .missing { try await click("the notes", bench) }
    try save(bench, "card-\(card)-\(Int(size.width))")

    #expect(bench.window.frame.size == size)
    let scrolls = views(NSScrollView.self, in: bench.view)
    let box = try #require(scrolls.first { $0 is NodComposerTextView.ComposerScrollView })
    let boxFrame = box.convert(box.bounds, to: nil)
    #expect(bench.view.frame.contains(boxFrame), "the message box is in view: \(boxFrame)")
    let above = try #require(
      scrolls.filter { scroll in
        let frame = scroll.convert(scroll.bounds, to: nil)
        return !(scroll is NodComposerTextView.ComposerScrollView) && frame.minY >= boxFrame.maxY
      }.min { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY })
    let frame = above.convert(above.bounds, to: nil)
    #expect(bench.view.frame.contains(frame), "the card is in view: \(frame)")
    #expect(frame.height >= 16)
    let whole = try #require(above.documentView)
    #expect(!(whole is NSTableView), "a card stands over the message box, not the messages")
    whole.scroll(NSPoint(x: 0, y: whole.isFlipped ? whole.bounds.maxY : 0))
    try await bench.settle(100)
    let end = whole.isFlipped ? above.documentVisibleRect.maxY : above.documentVisibleRect.minY
    #expect(abs(end - (whole.isFlipped ? whole.bounds.maxY : 0)) < 2, "its end can be reached")
    #expect(whole.frame.width <= above.frame.width + 1, "nothing is cut at the side")
    try save(bench, "card-\(card)-\(Int(size.width))-end")
  }

  // MARK: Links

  private static func answer(_ text: String) -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-90))
    log.session()
    log.user("Where?", id: "u1")
    log.turn(1)
    log.hunk(
      "h1", turn: 1, file: "changed.md", header: "@@ -1,1 +1,1 @@",
      diff: "- " + String(repeating: "old ", count: 900), added: 0, removed: 1, auto: true)
    log.say(text, turn: 1, id: "a1")
    log.endTurn(1)
    return log
  }

  private func click(_ words: String, _ bench: Bench) async throws {
    let text = try #require(
      views(NodTextView.self, in: bench.view).first { $0.string.contains(words) },
      "the answer is on screen")
    let place = (text.string as NSString).range(of: words).location
    let link = try #require(text.textStorage?.attribute(.link, at: place, effectiveRange: nil))
    text.clicked(onLink: link, at: place)
    try await bench.settle(600)
  }

  enum Target: String, CaseIterable {
    case page, line, longLine, code, table, large, source, deep, longName, changed, outside
    case missing, picture, folder, web
  }

  private func write(_ target: Target, in root: URL) throws -> String {
    func file(_ name: String, _ text: String) throws -> String {
      try Data(text.utf8).write(to: root.appendingPathComponent(name))
      return root.path + "/" + name
    }
    let heads = (1...40).map { "Column number \($0)" }.joined(separator: " | ")
    switch target {
    case .page: return try file("page.md", NodDesignFixtures.everything)
    case .line: return try file("page.md", NodDesignFixtures.everything) + ":20"
    case .longLine: return try file("long.md", String(repeating: "word", count: 5000))
    case .code:
      return try file("code.md", "```\n" + String(repeating: "x = 1; ", count: 3000) + "\n```\n")
    case .table:
      return try file(
        "table.md",
        "| \(heads) |\n|" + String(repeating: "---|", count: 40) + "\n"
          + String(repeating: "| \(heads) |\n", count: 40))
    case .large:
      return try file("large.md", (1...3000).map { "Line \($0)." }.joined(separator: "\n\n"))
    case .source: return try file("app.swift", String(repeating: "let x = 1 // abc ", count: 900))
    case .deep: return try file(Self.deep + "/deep.md", "# Deep")
    case .longName: return try file(String(repeating: "long-name-", count: 20) + ".md", "# Hi")
    case .changed: return try file("changed.md", "# Changed")
    case .outside: return try file("../outside.md", "# Out")
    case .missing: return root.path + "/nowhere.md"
    case .folder: return "file://" + root.path + "/a-rather-long-folder-name-1"
    case .web: return "http://127.0.0.1:9/" + String(repeating: "long-", count: 60)
    case .picture:
      let picture = try #require(
        NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 5000, pixelsHigh: 4000, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0))
      try picture.representation(using: .png, properties: [:])?
        .write(to: root.appendingPathComponent("big.png"))
      return root.path + "/big.png"
    }
  }

  @Test(arguments: Beside.allCases)
  func aLinkDoesNotMakeTheWindowGrow(_ beside: Beside) async throws {
    let size = CGSize(width: 1500, height: 800)
    for target in Target.allCases {
      let root = try folder()
      let address = try write(target, in: root)
      let log = Self.answer("Read [the notes](\(address)).")
      let bench = try await open(log, in: root, beside: beside, size: size)
      #expect(bench.window.frame.size == size, "before \(target)")
      try await click("the notes", bench)
      #expect(bench.window.frame.size == size, "\(target)")
      let shown =
        bench.store.layout.side.isVisible ? bench.store.layout.side.selectedTab?.kind : nil
      switch target {
      case .outside, .missing, .picture: #expect(shown == (beside.hasPanel ? .diff : nil))
      case .changed:
        #expect(shown == .diff)
        #expect(bench.store.sideDiff?.files.count == 1)
      case .web: #expect(shown == .browser)
      case .folder: #expect(shown == .files)
      default:
        #expect(shown == .files, "\(target)")
        guard case .text? = bench.store.sideFiles?.page?.content else {
          Issue.record("\(target) was not read")
          break
        }
      }
      if beside == .nothing { try save(bench, "link-\(target)") }
      bench.window.close()
    }
  }

  @Test
  func theChatMakesRoomForWhatOpensBesideIt() async throws {
    let size = CGSize(width: 1300, height: 800)
    let bench = try await open(Self.answer("Done."), in: folder(), size: size)
    defer { bench.window.close() }
    for action in [
      SidePanelAction.opened(.files), .widened, .toggled, .latestChatOpened, .newChatOpened,
    ] {
      bench.store.send(.side(action))
      try await bench.settle()
      #expect(bench.window.frame.size == size, "\(action)")
      for box in views(NodComposerTextView.ComposerScrollView.self, in: bench.view) {
        let frame = box.convert(box.bounds, to: nil)
        #expect(bench.view.frame.contains(frame), "a box is cut after \(action): \(frame)")
      }
    }
  }

  @Test
  func settingsDoNotGrow() async throws {
    try await NodEngine.$offeredOverride.withValue(NodEngine.allCases) {
      let box = NodSetupRenderTests.Box()
      box.settings.engine = .codex
      let model = NodChatGPTTests.setup(.notSignedIn, box: box)
      await model.checkPrograms()
      let controller = NSHostingController(
        rootView: NodSettingsPane(
          settings: Binding(get: { box.settings }, set: { box.settings = $0 }), setup: model,
          mcpServers: [.graphcode]
        ).frame(minWidth: 460, maxWidth: .infinity, minHeight: 520))
      let window = NSWindow(contentViewController: controller)
      window.isReleasedWhenClosed = false
      window.styleMask = .borderless
      window.setFrame(NSRect(x: 0, y: 0, width: 640, height: 600), display: false)
      try await Task.sleep(for: .milliseconds(400))
      controller.view.layoutSubtreeIfNeeded()
      #expect(window.frame.size == CGSize(width: 640, height: 600))
      window.close()
    }
  }
}

extension NodWindowSizeTests {
  /// Wide enough for both, and so narrow that the panel covers the chat.
  @Test(arguments: [1300, 640])
  func aSecondSideChatIsATabAndHasTheKeyboard(_ width: Int) async throws {
    let size = CGSize(width: width, height: 760)
    var asked = NodLog(startingAt: Date())
    asked.session()
    asked.user("Why cents and not dollars?", id: "s1")
    asked.turn(1)
    asked.say("Cents are whole numbers, so nothing is lost by rounding.", turn: 1, id: "a1")
    asked.endTurn(1)
    let bench = try await open(
      Self.answer("The cap is counted in cents now."), in: folder(), beside: .sideChat, size: size,
      isAlone: true
    ) { state in
      state.isSideFocused = true
      guard let first = state.layout.side.splitChat?.id else { return }
      state.sideChats[id: first]?.transcript = asked.transcript
      state.sideChats[id: first]?.draft = "And what about yen?"
    }
    defer { bench.window.close() }
    let first = try #require(bench.store.splitChat?.id)
    try await bench.settle()
    try save(bench, "one-side-chat-\(width)")

    bench.store.send(.side(.newChatOpened))
    try await bench.settle()
    try save(bench, "second-side-chat-\(width)")
    #expect(bench.window.frame.size == size)
    #expect(bench.store.layout.side.tabs.count == 2)
    let second = try #require(bench.store.layout.side.selectedTabID)
    #expect(
      await eventually {
        bench.view.layoutSubtreeIfNeeded()
        return bench.window.firstResponder is NSTextView
      })
    let box = try #require(bench.window.firstResponder as? NSTextView)
    box.insertText("Here", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(bench.store.sideChats[id: second]?.draft == "Here")
    #expect(bench.store.sideChats[id: first]?.draft == "And what about yen?")

    bench.store.send(.side(.tabSelected(first)))
    try await bench.settle()
    try save(bench, "back-to-the-first-\(width)")
    #expect(bench.store.sideChats[id: first]?.transcript == asked.transcript)
  }
}

// MARK: The bar in the title row

extension NodWindowSizeTests {
  /// What does not fit in the title row goes into the » menu, the loop's name first of all.
  @Test(arguments: [
    (640.0, "Notes"), (820, "Notes"), (1100, "Move every invoice from the old billing service"),
    (1500, "Move every invoice from the old billing service to the new one, and check each sum"),
  ])
  func theBarOverALoopStaysInTheTitleRow(_ width: Double, _ title: String) async throws {
    let size = CGSize(width: width, height: 700)
    let bench = try await open(Self.answer("Done."), in: folder(), size: size) {
      $0.node.title = title
    }
    defer { bench.window.close() }
    let saysWhatIsHidden = try await canSayWhatIsHidden()
    // Wider and back too: the bar has to take the new width, and give it back.
    for wide in [width, width + 300, width] {
      let size = CGSize(width: wide, height: 700)
      bench.window.setFrame(NSRect(origin: .zero, size: size), display: false)
      var trace: [String] = []
      var problems: [String] = []
      for push in TitleRowPush.allCases {
        try await lay(out: bench, push)
        let row = try titleRow(of: bench.window)
        problems = row.problems(width: wide, saysWhatIsHidden: saysWhatIsHidden)
        trace.append("\(push): \(row.report)")
        if problems.isEmpty { break }
      }
      if wide == width {
        try? saveFullWindow(bench.window, "before-\(Int(wide))")
      }
      #expect(problems.isEmpty, "at \(Int(wide)): \(problems) \(trace.joined(separator: " || "))")
      #expect(bench.window.frame.size == size)
    }
  }

  /// `Bench.settle` lays out the content alone. The title row is in the view around it, which
  /// AppKit lays out as it draws, and a machine whose display is off does not draw. Each of
  /// these asks for more than the one before.
  private enum TitleRowPush: CaseIterable { case layout, everyView, display, onScreen }

  private func lay(out bench: Bench, _ push: TitleRowPush) async throws {
    func mark(_ view: NSView) {
      view.needsLayout = true
      view.needsUpdateConstraints = true
      view.subviews.forEach(mark)
    }
    if push == .onScreen {
      bench.window.alphaValue = 1
      bench.window.orderFrontRegardless()
    }
    for _ in 0..<6 {
      bench.view.layoutSubtreeIfNeeded()
      if push != .layout, let frame = bench.window.contentView?.superview { mark(frame) }
      bench.window.layoutIfNeeded()
      if push == .display || push == .onScreen { bench.window.display() }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  /// Whether `visibleItems` can be believed here. With the display off it may leave out every
  /// item, one that surely fits too.
  private func canSayWhatIsHidden() async throws -> Bool {
    let view = NavigationStack { Color.clear.frame(width: 600, height: 300) }
      .toolbar { ToolbarItem(placement: .primaryAction) { Button("One") {} } }
    let window = NodWindowSettlesTests.CountingWindow(
      contentViewController: NSHostingController(rootView: view))
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.setFrame(NSRect(x: 0, y: 0, width: 600, height: 300), display: false)
    window.orderBack(nil)
    defer { window.close() }
    for _ in 0..<6 {
      window.layoutIfNeeded()
      window.display()
      try await Task.sleep(for: .milliseconds(50))
    }
    return try titleRow(of: window).hidden == 0
  }

  private struct TitleRow {
    var hidden = 0
    /// From left to right.
    var frames: [CGRect] = []
    /// Where each item is, so that a failure on a machine nobody sees says what is wrong.
    var report = ""

    func problems(width: CGFloat, saysWhatIsHidden: Bool) -> [String] {
      var found: [String] = []
      if saysWhatIsHidden, hidden > 0 { found.append("in the » menu") }
      if frames.count < 3 { found.append("not all are there") }
      if frames.contains(where: { $0.width < 1 }) { found.append("one has no width") }
      if zip(frames, frames.dropFirst()).contains(where: { $0.maxX > $1.minX + 1 }) {
        found.append("one over the other")
      }
      if (frames.first?.minX ?? -1) < 0 { found.append("cut on the left") }
      if (frames.last?.maxX ?? .infinity) > width { found.append("cut on the right") }
      // The bar takes what the buttons leave: one of an earlier width would fit as well.
      let wide = frames.filter { $0.width > 20 }
      if let bar = wide.first, let button = wide.dropFirst().first, button.minX - bar.maxX > 150 {
        found.append("the bar leaves room unused")
      }
      return found
    }
  }

  private func titleRow(of window: NSWindow) throws -> TitleRow {
    let toolbar = try #require(window.toolbar, "the window has a title row")
    let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
    func place(_ view: NSView?) -> CGRect? { view.map { $0.convert($0.bounds, to: nil) } }
    func words(_ frame: CGRect?) -> String {
      frame.map { "\(Int($0.minX)) to \(Int($0.maxX))" } ?? "none"
    }
    var row = TitleRow()
    var places: [String] = []
    let centered = toolbar.centeredItemIdentifiers
    for item in toolbar.items {
      let isHidden = !visible.contains(item.itemIdentifier)
      if isHidden { row.hidden += 1 }
      if let frame = place(item.view) { row.frames.append(frame) }
      let flags = [
        isHidden ? "HIDDEN" : nil,
        centered.contains(item.itemIdentifier) ? "CENTERED" : nil,
        item.isNavigational ? "NAV" : nil,
      ].compactMap { $0 }.joined(separator: ",")
      places.append(
        "\(item.itemIdentifier.rawValue) [\(flags)] \(words(place(item.view)))"
          + " in \(words(place(item.view?.superview)))")
    }
    row.frames.sort { $0.minX < $1.minX }
    row.report = places.joined(separator: " | ")
    return row
  }

  private func saveFullWindow(_ window: NSWindow, _ name: String) throws {
    guard let dir = ProcessInfo.processInfo.environment["GRAPHCODE_BAR_PICTURES"], !dir.isEmpty
    else { return }
    let folder = URL(fileURLWithPath: dir, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let target = window.contentView?.superview ?? window.contentView!
    window.alphaValue = 1
    window.orderFrontRegardless()
    window.layoutIfNeeded()
    window.display()
    guard let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
    target.cacheDisplay(in: target.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?
      .write(to: folder.appendingPathComponent("\(name).png"))
  }
}
