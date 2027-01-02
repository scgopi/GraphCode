import AppKit
import ComposableArchitecture
import SwiftUI
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// How the page looks, and what is said of it.
@Suite(.serialized)
@MainActor
struct NewLoopPageLookTests {
  typealias Bench = LeftSidebarBench

  enum Picture: String, CaseIterable {
    case goal31 = "31-new-loop-goal"
    case main = "x-new-loop-main"
    case goalMore = "x-new-loop-goal-more"
    case timed = "x-new-loop-timed"
    case turn = "x-new-loop-turn"
    case composite = "x-new-loop-composite"
    case template = "x-new-loop-template"
    case narrow = "x-new-loop-narrow"
    case narrowest = "x-new-loop-640"
  }

  private func state(_ picture: Picture) -> AppFeature.State {
    var app = Bench.state()
    let path = "/tmp/left/graphcode"
    guard var form = app.projects[id: path] else { return app }
    form.showingNewNodeForm = true
    form.draftBackend = .claudeCode
    form.draftModelTier = .standard
    form.draftWorktree = .newBranch
    switch picture {
    case .goal31, .goalMore, .template, .narrow, .narrowest:
      form.draftLoopType = .goalBased
      form.draftGoal = "Make the link test stable on the Mac"
      form.draftDoneWhen = "The test passes 20 times in a row"
      form.draftPredicate = "make test ONLY=SidebarLinkTests"
      form.isMetricExpanded = picture == .goalMore
      form.draftMetric = picture == .goalMore ? "scripts/count-failures.sh" : ""
    case .main: form.draftLoopType = .sketch
    case .timed:
      form.draftLoopType = .timeBased
      form.draftTimedTask = "Read the new crash reports"
    case .turn:
      form.draftLoopType = .turnBased
      form.draftFirstInstruction = "Write the email to the beta testers"
    case .composite:
      form.draftLoopType = .composite
      form.draftTitle = "Nightly sweep"
    }
    if picture == .template {
      ProjectFeature().applyTemplate(
        &form,
        PromptTemplate(
          name: "Stable test", body: "Make {test} stable on the Mac", shape: .goalBased,
          settings: TemplateSettings(doneCheck: "make test ONLY={test}")))
    }
    app.projects[id: path] = form
    return app
  }

  private func window(
    _ picture: Picture, _ change: (inout ProjectFeature.State) -> Void = { _ in }
  ) -> NSWindow {
    var app = state(picture)
    if var form = app.projects[id: "/tmp/left/graphcode"] {
      change(&form)
      app.projects[id: form.id] = form
    }
    let store = Store(initialState: app) { AppFeature() }
    let size = CGSize(
      width: picture == .narrow ? 760 : picture == .narrowest ? 640 : 1440, height: 900)
    let page: StoreOf<ProjectFeature>? = store.scope(
      state: \.projects[id: "/tmp/left/graphcode"], action: \.projects[id: "/tmp/left/graphcode"])
    return SidebarBench.window(
      HStack(spacing: 0) {
        AppSidebarView(store: store, offersCodespaces: false).frame(width: 280)
        if let page {
          NodeDraftForm(
            store: page,
            folders: [.init(path: "/tmp/left/graphcode", name: "graphcode")])
        }
      }
      .frame(width: size.width, height: size.height), size)
  }

  @Test(arguments: Picture.allCases)
  func draw(_ picture: Picture) async throws {
    let window = window(picture)
    defer { window.close() }
    let host = try #require(window.contentView)
    for _ in 0..<5 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let size = window.frame.size
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(NodSetupRenderTests.distinctColours(rep) > 3)
    let folder = NodSetupRenderTests.directory.appending(path: "left-sidebar")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appending(path: "\(picture.rawValue).png"))
  }

  private static let words: [(Picture, [String])] = [
    (
      .goalMore,
      ["Done when", "Check", "Measured by", "Token budget", "Name", "Branch: New branch"]
    ),
    (.timed, ["Repeat: Every hour", "Folder: graphcode"]),
    (.turn, ["Pause: After every step", "You check for"]),
    (.composite, ["Name of the group", "Schedule: Daily", "Time", "Create and open"]),
    (.main, ["Agent: Claude Code", "Model: Standard", "Attach a picture", "Start"]),
  ]

  @Test(.needsUnlockedScreen, arguments: words)
  func everyFieldIsThereAndHasAName(_ picture: Picture, _ expected: [String]) async throws {
    let window = window(picture)
    defer { window.close() }
    let words = try await SidebarBench.spoken(window)
    for word in expected + LoopType.allCases.map(\.displayName) {
      #expect(words.contains(word), "\(word) is not in \(words)")
    }
  }

  /// What today's window says in special cases, and what must not be there.
  struct Case: CustomTestStringConvertible {
    let testDescription: String
    var picture = Picture.goal31
    var says: [String] = []
    var saysNot: [String] = []
    var change: @Sendable (inout ProjectFeature.State) -> Void = { _ in }
  }

  nonisolated private static let cases: [Case] = [
    Case(testDescription: "test of the check", says: ["Test"]),
    Case(
      testDescription: "no check, no test", saysNot: ["Test"],
      change: { $0.draftPredicate = "" }),
    Case(
      testDescription: "result of the check",
      says: [ProjectFeature.DoneCheckOutcome(passed: false, duration: 2).summary],
      change: { $0.doneCheckOutcome = .init(passed: false, duration: 2) }),
    Case(
      testDescription: "higher or lower", picture: .goalMore,
      says: ["Better is: Lower is better"], change: { $0.draftMetricDirection = .minimize }),
    Case(
      testDescription: "own interval", picture: .timed, says: ["Every", "Stop after"],
      change: { $0.draftInterval = .custom }),
    Case(
      testDescription: "started by GraphCode", picture: .timed, saysNot: ["Stop after"],
      change: { $0.draftUsesHeartbeat = true }),
    Case(
      testDescription: "an agent without a schedule", picture: .timed,
      says: ["GraphCode, as this agent keeps no schedule of its own"],
      change: { $0.draftBackend = .codex }),
    Case(
      testDescription: "pause before writing", picture: .turn,
      says: ["Pause: Only before it writes files"],
      change: { $0.draftPausesBeforeWritesOnly = true }),
    Case(
      testDescription: "nothing written", says: ["Write the task first"],
      change: {
        $0.draftGoal = ""
        $0.draftDoneWhen = ""
      }),
    Case(
      testDescription: "group without a name", picture: .composite,
      says: ["Name the group first"], change: { $0.draftTitle = "" }),
    Case(
      testDescription: "tokens to fill", picture: .template, says: ["Fill in {test} first"]),
    Case(
      testDescription: "what Create does",
      says: [
        "Starts now in a new worktree, works toward the goal, and resolves itself when the done "
          + "check passes."
      ]),
    Case(
      testDescription: "pictures on their way", says: ["Copying the pictures…"],
      change: { $0.draftAttachments.isUploading = true }),
    Case(
      testDescription: "under another loop",
      says: ["It belongs to another loop here"],
      change: { $0.draftParentNodeID = $0.graph.nodes.first?.id }),
  ]

  @Test(.needsUnlockedScreen, arguments: cases)
  func theSpecialCasesAreThereToo(_ special: Case) async throws {
    let window = window(special.picture, special.change)
    defer { window.close() }
    let words = try await SidebarBench.spoken(window)
    for word in special.says { #expect(words.contains(word), "\(word) is not in \(words)") }
    for word in special.saysNot { #expect(!words.contains(word), "\(word)") }
  }

  @Test(
    .needsUnlockedScreen, arguments: [LoopGraphScope.globalPath, "ssh://dev@build-box/srv/website"])
  func aBranchIsOfferedOnlyForAFolderOnThisMac(_ path: String) async throws {
    var form = ProjectFeature.State(graph: LoopGraph(project: ProjectRef(path: path, name: "Away")))
    form.showingNewNodeForm = true
    form.draftLoopType = .goalBased
    form.draftBackend = .claudeCode
    let size = CGSize(width: 900, height: 700)
    let window = SidebarBench.window(
      NodeDraftForm(store: Store(initialState: form) { EmptyReducer() })
        .frame(width: size.width, height: size.height), size)
    defer { window.close() }
    let words = try await SidebarBench.spoken(window)
    #expect(words.contains { $0 == "Folder: Away" || $0 == "Folder: Graph" }, "\(words)")
    #expect(!words.contains { $0.hasPrefix("Branch") }, "\(words)")
  }

  /// The box has the keyboard as soon as the page is there. Return creates, Escape puts aside.
  @Test(arguments: [true, false])
  func theKeysOfTheBox(_ isReturn: Bool) async throws {
    let sent = LockIsolated<[String]>([])
    var form = ProjectFeature.State(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/left/graphcode", name: "graphcode")))
    form.showingNewNodeForm = true
    form.draftLoopType = .goalBased
    form.draftBackend = .claudeCode
    form.draftGoal = "Make the link test stable"
    let store = Store(initialState: form) {
      Reduce<ProjectFeature.State, ProjectFeature.Action> { _, action in
        switch action {
        case .createNodeConfirmed: sent.withValue { $0.append("create") }
        case .newNodeFormPutAside: sent.withValue { $0.append("aside") }
        default: break
        }
        return .none
      }
    }
    let size = CGSize(width: 900, height: 700)
    let window = SidebarBench.window(
      NodeDraftForm(store: store).frame(width: size.width, height: size.height), size)
    defer { window.close() }
    for _ in 0..<5 {
      window.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(80))
    }
    let box = try #require(window.firstResponder as? NSTextView)
    #expect(box.string == "Make the link test stable")
    let key = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: isReturn ? "\r" : "\u{1b}",
        charactersIgnoringModifiers: isReturn ? "\r" : "\u{1b}", isARepeat: false,
        keyCode: isReturn ? 36 : 53))
    window.sendEvent(key)
    try await Task.sleep(for: .milliseconds(80))
    #expect(sent.value == [isReturn ? "create" : "aside"])
  }

  @Test(.needsUnlockedScreen, arguments: Picture.allCases)
  func nodIsNotNamedWhileItIsOff(_ picture: Picture) async throws {
    try await NodRuntimeLocator.$rampHere.withValue(false) {
      let window = window(picture) {
        $0.graph.nodes = []
        $0.draftBackend = .claudeCode
      }
      defer { window.close() }
      let page = try await SidebarBench.spoken(window)
      let loops = Set(Bench.state().projects.flatMap(\.graph.nodes).map(\.title))
      let words = page.filter { word in !loops.contains { word.contains($0) } }
      #expect(!words.contains { $0.contains("Nod") }, "\(words)")
    }
  }

  @Test func theKeysOfTheTypesAreAsBefore() {
    #expect(LoopType.allCases.map { LoopTypeChips.key($0).character } == ["1", "2", "3", "4", "5"])
  }
}
