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
    static let sidebar: CGFloat = 248
    var sidebar = Self.sidebar
    var host: HostStatus?
    /// Not a constant: with one, macOS 26 shows the window's title again.
    @State var columns = NavigationSplitViewVisibility.all
    var waiting = 0

    var body: some View {
      NavigationSplitView(columnVisibility: $columns) {
        List { Text("Notes") }
          .modifier(
            SidebarTitleRow(columns: $columns) {
              SidebarTabsPill(tab: .code, waiting: [.chats]) { _ in }
            }
          )
          .navigationSplitViewColumnWidth(sidebar)
      } detail: {
        LoopWorkspaceView(store: store, host: host, waitingLoops: waiting)
      }
      .toolbar {
        TitleRowMiddle(waiting: 0) {}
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
    isAlone: Bool = false, host: HostStatus? = nil, hidesSidebar: Bool = false, waiting: Int = 0,
    sidebar: CGFloat = Root.sidebar,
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
      : NSHostingController(
        rootView: Root(
          store: store, sidebar: sidebar, host: host,
          columns: hidesSidebar ? .detailOnly : .all, waiting: waiting))
    let window = NodWindowSettlesTests.CountingWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    // Also with the loop alone: a window without a title bar cannot hold the loop's toolbar.
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    // `.hiddenTitleBar` in the app. A title that is shown takes its room from the title row.
    window.titleVisibility = .hidden
    // The app is always dark. A Mac set to light draws a white title row, and no word shows on it.
    window.appearance = NSAppearance(named: .darkAqua)
    window.alphaValue = 0
    window.setFrame(NSRect(origin: .zero, size: size), display: false)
    window.orderBack(nil)
    let bench = Bench(window: window, view: controller.view, store: store)
    try await bench.settle()
    guard isAlone else { return bench }
    // `size` is the loop's own here. How high its title row is depends on the macOS version.
    let titleRow = window.frame.height - window.contentLayoutRect.height
    window.setFrame(
      NSRect(x: 0, y: 0, width: size.width, height: size.height + titleRow), display: false)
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

    #expect(bench.window.contentLayoutRect.size == size)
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

  /// A case for each link: the time limit is for one case, and a slow Mac needs 4 seconds for a link.
  @Test(arguments: Beside.allCases, Target.allCases)
  func aLinkDoesNotMakeTheWindowGrow(_ beside: Beside, _ target: Target) async throws {
    let size = CGSize(width: 1500, height: 800)
    let root = try folder()
    let address = try write(target, in: root)
    let log = Self.answer("Read [the notes](\(address)).")
    let bench = try await open(log, in: root, beside: beside, size: size)
    defer { bench.window.close() }
    #expect(bench.window.frame.size == size, "before \(target)")
    try await click("the notes", bench)
    try await waitForThePanel(target, beside, bench)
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
    #expect(bench.window.contentLayoutRect.size == size)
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

extension NodWindowSizeTests {
  /// A busy Mac may need longer than `click` waits. Late is no fault, and never is one.
  private func waitForThePanel(_ target: Target, _ beside: Beside, _ bench: Bench) async throws {
    func hasCome() -> Bool {
      let shown = bench.store.layout.side.selectedTab?.kind
      switch target {
      case .outside, .missing, .picture: return true
      case .changed: return shown == .diff && bench.store.sideDiff?.files.count == 1
      case .web: return shown == .browser
      case .folder: return shown == .files
      default: return shown == .files && bench.store.sideFiles?.page?.content != nil
      }
    }
    guard !hasCome() else { return }
    let clicked = ContinuousClock.now
    while !hasCome(), ContinuousClock.now - clicked < .seconds(10) { try await bench.settle(50) }
    let waited = ContinuousClock.now - clicked
    if hasCome() {
      print("The panel for \(target) beside \(beside) was late by \(waited)")
    } else {
      Issue.record("the panel for \(target) beside \(beside) never came, in \(waited)")
    }
  }
}

// MARK: The bar in the title row

extension NodWindowSizeTests {
  enum Loop: CaseIterable { case nod, terminal }

  /// What does not fit in the title row goes into the » menu, the loop's name first of all.
  /// Each window has five rows in three sizes, and GitHub's Mac once took 34 s for that.
  @Test(
    .timeLimit(.minutes(3)),
    arguments: [
      (640.0, "Notes"), (766, "SearchContents"), (820, "Notes"),
      (1100, "Move every invoice from the old billing service"),
      (1500, "Move every invoice from the old billing service to the new one, and check each sum"),
    ], Loop.allCases)
  func theBarOverALoopStaysInTheTitleRow(_ window: (Double, String), _ loop: Loop) async throws {
    for hidesSidebar in [false, true] {
      for waiting in [0, 3, 12] {
        try await checkTheBar(
          TitleRowCase(loop: loop, hidesSidebar: hidesSidebar, waiting: waiting),
          width: window.0, title: window.1)
      }
    }
    // The least the sidebar can be. Ten more, as 820 and 1100 would leave exactly what one more
    // button needs, and macOS 26 then has a point less.
    try await checkTheBar(
      TitleRowCase(loop: loop, hidesSidebar: false, sidebar: LeftSidebarStyle.least, waiting: 12),
      width: window.0 + 10, title: window.1)
  }

  private struct TitleRowCase {
    var loop: Loop
    var hidesSidebar: Bool
    var sidebar = Root.sidebar
    var waiting: Int

    var name: String {
      "\(loop)-\(hidesSidebar ? "no-sidebar" : "sidebar-\(Int(sidebar))")-\(waiting)-waiting"
    }

    func buttons(at width: CGFloat) -> Int {
      LoopBarButton.shown(
        in: .init(
          hasSidePanel: loop == .nod, showsChat: loop == .nod, hasLoopPanel: loop == .terminal),
        pane: width - (hidesSidebar ? 0 : sidebar), leading: hidesSidebar ? 0 : sidebar,
        waiting: waiting
      ).count
    }
  }

  private func checkTheBar(_ row: TitleRowCase, width: Double, title: String) async throws {
    let away = "ssh://dev@build-box/srv/app"
    // A terminal of a machine that is away has the bar of any terminal, and starts nothing.
    let host =
      row.loop == .terminal
      ? HostStatus(
        host: "ssh://dev@build-box", state: .away(since: Date(), reason: "cannot be reached"),
        projects: [.init(path: away, asOf: Date())]) : nil
    let bench = try await open(
      Self.answer("Done."), in: folder(), size: CGSize(width: width, height: 700), host: host,
      hidesSidebar: row.hidesSidebar, waiting: row.waiting, sidebar: row.sidebar
    ) {
      $0.node.title = title
      guard row.loop == .terminal else { return }
      $0.node.backend = .claudeCode
      $0.node.state = .running
      $0.nodChat = nil
      $0.projectPath = away
      // Wired to another loop it has the panel's button too, the most a bar can have.
      $0.graph.edges = [LoopEdge(from: $0.node.id, to: UUID(), kind: .handoff)]
      $0.isRailVisible = false
    }
    defer { bench.window.close() }
    #expect(bench.window.titleVisibility == .hidden, "as in the app, or the title takes room")
    // Wider and back too: the bar has to take the new width, and give it back.
    for (step, wide) in [("opened", width), ("wider", width + 300), ("back", width)] {
      let size = CGSize(width: wide, height: 700)
      bench.window.setFrame(NSRect(origin: .zero, size: size), display: false)
      var problems: [String] = []
      var report = ""
      for _ in 0..<8 {
        try await bench.settle(200)
        bench.window.layoutIfNeeded()
        bench.window.display()
        (problems, report) = try titleRow(of: bench.window, row)
        if problems.isEmpty { break }
      }
      try saveWindow(bench.window, "\(row.name)-\(Int(width))-\(step)")
      if !problems.isEmpty,
        let png = try picture(of: bench.window).representation(using: .png, properties: [:])
      {
        Attachment.record(png, named: "title-row-\(row.name)-\(Int(width))-\(step).png")
      }
      #expect(problems.isEmpty, "\(row.name) at \(Int(wide)), \(step): \(problems) \(report)")
      #expect(bench.window.frame.size == size)
    }
  }

  /// What is wrong with the title row, and where each of its items is.
  private func titleRow(
    of window: NSWindow, _ row: TitleRowCase
  ) throws -> (problems: [String], report: String) {
    let toolbar = try #require(window.toolbar, "the window has a title row")
    let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
    let width = window.frame.width
    let start = row.hidesSidebar ? 0 : row.sidebar
    var problems: [String] = []
    var report: [String] = []
    var bars: [CGRect] = []
    var chip = CGRect.null
    var buttons: [CGRect] = []
    // A space has no view, and the sidebar's own button stands before the bar.
    for item in toolbar.items {
      guard let view = item.view else {
        report.append(item.itemIdentifier.rawValue)
        continue
      }
      let isHidden = !visible.contains(item.itemIdentifier)
      if isHidden { problems.append("in the » menu") }
      let frame = view.convert(view.bounds, to: nil)
      report.append("\(Int(frame.minX)) to \(Int(frame.maxX))\(isHidden ? " hidden" : "")")
      if item.isNavigational {
        bars.append(frame)
      } else if toolbar.centeredItemIdentifiers.contains(item.itemIdentifier) {
        continue
      } else if isHidden || frame.minX >= row.sidebar {
        buttons.append(frame)
      }
    }
    buttons.sort { $0.minX < $1.minX }
    if row.waiting > 0, !buttons.isEmpty { chip = buttons.removeFirst() }
    guard let bar = bars.first, let first = buttons.first, let last = buttons.last else {
      return (problems + ["not all are there"], report.joined(separator: " | "))
    }
    if buttons.count != row.buttons(at: width) { problems.append("not all buttons are there") }
    let all = [bar] + (row.waiting > 0 ? [chip] : []) + buttons
    if all.contains(where: { $0.width < 1 }) { problems.append("one has no width") }
    // Buttons side by side share one glass, and on macOS 26 their frames reach 2 points into
    // each other. What they show stands in the middle of 36.
    if zip(all, all.dropFirst()).contains(where: {
      $0.maxX > $1.minX + (buttons.contains($0) ? 3 : 1)
    }) {
      problems.append("one over the other")
    }
    if row.waiting > 0, !(4...28).contains(first.minX - chip.maxX) {
      problems.append("the chip is not beside the buttons")
    }
    if bar.minX < start { problems.append("cut on the left") }
    if last.maxX > width { problems.append("cut on the right") }
    // The bar takes what the rest leaves: one of an earlier width would fit as well. What
    // `LoopTopBarRoom` keeps free is the gap macOS needs, and the sidebar's buttons where
    // there are any.
    let next = row.waiting > 0 ? chip : first
    let kept: CGFloat
    if #available(macOS 27.0, *) {
      kept = 90
    } else {
      kept = 130 + 8 * CGFloat(buttons.count) + (row.hidesSidebar ? 132 : 0)
    }
    if next.minX - bar.maxX > kept {
      problems.append("the bar leaves room unused")
    }
    let reach = row.hidesSidebar ? LoopTopBarRoom.overhang(leading: 0) : 0
    if next.minX - bar.maxX < reach + 8 { problems.append("the last words touch what follows") }
    problems += try drawn(in: window, bar: bar, reach: reach, chip: chip, button: first)
    return (problems, report.joined(separator: " | "))
  }

  /// An item's frame says nothing of words that are wider than it, so this looks at the pixels.
  private func drawn(
    in window: NSWindow, bar: CGRect, reach: CGFloat, chip: CGRect, button: CGRect
  ) throws -> [String] {
    let picture = try picture(of: window)
    let scale = CGFloat(picture.pixelsWide) / window.frame.width
    let centre = window.frame.height - bar.midY
    func hasWords(_ from: CGFloat, _ to: CGFloat) -> Bool {
      guard from < to else { return false }
      return stride(from: from, to: to, by: 0.5).contains { x in
        stride(from: centre - 6, to: centre + 6, by: 0.5).contains { y in
          let color = picture.colorAt(x: Int(x * scale), y: Int(y * scale))?
            .usingColorSpace(.deviceRGB)
          return (color?.brightnessComponent ?? 0) * (color?.alphaComponent ?? 0) > 0.45
        }
      }
    }
    var found: [String] = []
    if !hasWords(bar.minX, bar.maxX) { found.append("the bar is empty") }
    if hasWords(bar.maxX + reach + 2, min(chip.minX, button.minX) - 2)
      || hasWords(max(bar.maxX, chip.maxX) + 2, button.minX - 2)
    {
      found.append("words outside the bar")
    }
    return found
  }

  private func picture(of window: NSWindow) throws -> NSBitmapImageRep {
    let all = try #require(window.contentView?.superview)
    let picture = try #require(all.bitmapImageRepForCachingDisplay(in: all.bounds))
    all.cacheDisplay(in: all.bounds, to: picture)
    return picture
  }

  private func saveWindow(_ window: NSWindow, _ name: String) throws {
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try picture(of: window).representation(using: .png, properties: [:])?
      .write(to: folder.appendingPathComponent("title-row-\(name).png"))
  }
}
