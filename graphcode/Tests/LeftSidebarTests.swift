import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import Testing

@testable import graphcode

/// What the two lists say, as values.
@MainActor
@Suite
struct LeftSidebarListTests {
  typealias Bench = LeftSidebarBench

  private func row(_ title: String, in list: CodeList) throws -> CodeList.Loop {
    try #require(
      (list.projects + list.otherComputers).flatMap(\.loops).first { $0.title == title })
  }

  private func only(_ node: LoopNode, now: Date = Bench.now) throws -> CodeList.Loop {
    var state = AppFeature.State()
    state.projects = [Bench.folder("one", [(node, nil)])]
    return try #require(Bench.list(state, now: now).projects.first?.loops.first)
  }

  @Test func loopsStandUnderTheirParentsInTheOrderOfTheFolder() {
    let list = Bench.list(Bench.state())
    #expect(list.graph?.name == "Overview")
    #expect(list.projects.map(\.name) == ["graphcode", "looping", "supacode"])
    #expect(
      list.projects[0].loops.suffix(5).map { "\($0.depth) \($0.title)" } == [
        "1 NodTidyTests", "1 OneTopBar", "2 LinuxAgyFlake", "1 SidebarMail", "1 SearchContents",
      ])
  }

  private static let ages: [(Double, String)] = [
    (30, "now"), (60, "1m"), (3_540, "59m"), (3_600, "1h"), (86_000, "23h"), (450_000, "5d"),
    (10_368_000, "120d"), (-5, "now"),
  ]

  @Test(arguments: ages)
  func theTimeHasOneUnit(_ seconds: Double, _ words: String) {
    #expect(CodeList.age(seconds) == words)
  }

  private static let looks: [(LoopState, LoopTopBarContent.Tone, CodeList.Loop.Ending)] = [
    (.idle, .quiet, .age("2h")), (.stopped, .quiet, .age("2h")), (.waiting, .working, .age("2h")),
    (.succeeded, .good, .age("2h")), (.failed, .bad, .word("Failed")),
    (.stalled, .bad, .word("Stalled")),
  ]

  @Test(arguments: looks)
  func aDotAndAWordForEachState(
    _ state: LoopState, _ tone: LoopTopBarContent.Tone, _ ending: CodeList.Loop.Ending
  ) throws {
    let row = try only(Bench.loop("A", state, hours: 2))
    #expect(row.tone == tone)
    #expect(row.ending == ending)
    #expect(!row.state.isEmpty)
  }

  @Test func oneThatAsksSaysSoInPlaceOfTheTime() throws {
    let row = try only(Bench.loop("A", hours: 2, asks: true))
    #expect(row.tone == .attention)
    #expect(row.ending == .needsYou)
    #expect(row.spoken == "A, \(row.type.displayName), Needs you")
    #expect(row.tip.contains("needs you"))
  }

  @Test func aLoopThatWaitsItsTurnAsksNothingAndAStuckOneDoes() throws {
    for (before, ending) in [
      (LoopState.running, CodeList.Loop.Ending.age("1h")), (.failed, .needsYou),
    ] {
      var state = AppFeature.State()
      state.projects = [
        Bench.folder(
          "one",
          [
            (Bench.loop("First", before, hours: 2), nil),
            (Bench.loop("Next", .blocked, hours: 1), nil),
          ])
      ]
      let ids = state.projects[0].graph.nodes.map(\.id)
      state.projects[0].graph.edges.append(LoopEdge(from: ids[0], to: ids[1], kind: .handoff))
      state.sidebar.folds.openLoops = Set(ids)
      let next = try row("Next", in: Bench.list(state))
      #expect(next.ending == ending, "after one that is \(before)")
      #expect(next.tone == (ending == .needsYou ? .attention : .quiet))
    }
  }

  @Test func whatIsFoldedStillSaysThatSomethingInItNeedsYou() throws {
    var state = Bench.state()
    state.sidebar.folds.openLoops = []
    var list = Bench.list(state)
    let parent = try row("NodChatImprovements (2)", in: list)
    #expect(parent.isFolded)
    #expect(parent.ending == .needsYou)
    #expect(try row("UsageTelemetry", in: list).ending == .age("5d"))

    state.sidebar.folds.folders.insert("/tmp/left/graphcode")
    list = Bench.list(state)
    #expect(list.projects[0].needsYou)
    #expect(list.projects[0].loops.isEmpty)
    #expect(list.projects[1].loopCount == 2)
    #expect(!list.projects[1].needsYou)
  }

  @Test func eachTypeHasASquareOfItsOwnAndIsSaidByName() throws {
    #expect(Set(LoopType.allCases.map(\.square)).count == LoopType.allCases.count)
    for type in LoopType.allCases {
      var node = Bench.loop("A", hours: 2)
      node.loopType = type
      let row = try only(node)
      #expect(row.type == type)
      #expect(row.spoken.hasPrefix("A, \(type.displayName), "))
      #expect(row.tip.contains(type.displayName))
    }
  }

  @Test func aLoopThatReadsTheMailroomHasTheEnvelope() throws {
    let list = Bench.list(Bench.state())
    let release = try row("Release", in: list)
    #expect(release.watching == "Watching the Mailroom")
    #expect(release.spoken.hasSuffix("Watching the Mailroom"))
    #expect(try row("NodeClipboard", in: list).watching == nil)

    var node = Bench.loop("A", hours: 1)
    node.mailroomWatch = MailroomWatch(topic: "release")
    #expect(try only(node).watching == "Watching the Mailroom · topic release")
  }

  @Test func loopsInARingAreShownOnce() {
    var state = AppFeature.State()
    state.projects = [
      Bench.folder("one", [(Bench.loop("A", hours: 1), nil), (Bench.loop("B", hours: 1), "A")])
    ]
    let ids = state.projects[0].graph.nodes.map(\.id)
    state.projects[0].graph.edges.append(LoopEdge(from: ids[1], to: ids[0]))
    state.sidebar.folds.openLoops = Set(ids)
    #expect(Bench.list(state).projects[0].loops.map(\.title).sorted() == ["A", "B"])
  }

  @Test func aComputerThatIsAwaySaysSinceWhen() throws {
    let path = "ssh://dev@build-box/srv/app"
    var state = AppFeature.State()
    state.projects = [Bench.folder("website", [(Bench.loop("A", hours: 1), nil)], path: path)]
    state.projects[0].host = HostStatus(
      host: "ssh://dev@build-box",
      state: .away(since: Bench.now.addingTimeInterval(-3600), reason: "cannot be reached"),
      waitingMessages: 2, projects: [.init(path: path, asOf: Bench.now)])
    let folder = try #require(Bench.list(state).otherComputers.first)
    #expect(folder.note?.hasPrefix("Away since ") == true)
    #expect(folder.note(isNarrow: true) == "Away")
    #expect(folder.awayReason != nil)
    #expect(folder.waitingMessages == 2)
    #expect(folder.glyph == "network.slash")
    #expect(folder.loops[0].awayReason != nil)
  }

  @Test func theArrowsGoThroughWhatIsOnScreen() throws {
    var state = Bench.state()
    state.sidebar.folds.openLoops = []
    var items = Bench.list(state).items
    #expect(items.prefix(3) == [.new, .search, .folder(LoopGraphScope.globalPath)])
    #expect(items.last == .folder("/tmp/left/supacode"))
    #expect(SidebarMark.next(after: nil, in: items, by: 1) == .new)
    #expect(SidebarMark.next(after: .new, in: items, by: -1) == .new)
    #expect(SidebarMark.next(after: .new, in: items, by: 1) == .search)
    #expect(SidebarMark.next(after: items.last, in: items, by: 1) == items.last)

    state.sidebar.folds.groups = [.projects]
    items = Bench.list(state).items
    #expect(items == [.new, .search, .folder(LoopGraphScope.globalPath)])
  }

  @Test func aLeftArrowGoesUpFromALoopWithNothingToFold() throws {
    let folder = Bench.list(Bench.state()).projects[0]
    func loop(_ title: String) throws -> CodeList.Loop {
      try #require(folder.loops.first { $0.title == title })
    }
    let parent = try loop("OneTopBar")
    #expect(
      SidebarMark.above(try loop("LinuxAgyFlake"), in: folder)
        == .loop(parent.id, in: folder.path))
    #expect(SidebarMark.above(try loop("Release"), in: folder) == .folder(folder.path))
  }

  @Test func chatsAreRecentsWithTheNewestOnTop() {
    let list = SidebarChats(
      IdentifiedArray(uniqueElements: Bench.chats.reversed()), open: nil, showsAll: false)
    #expect(list.recents.map(\.title) == Bench.chats.map(\.title))
    #expect(list.recents[0].terminalAgent == "Claude Code")
    #expect(list.recents[1].terminalAgent == nil)
    #expect(!list.hasMore)
  }

  @Test func thirtyChatsFirstAndNeverWithoutTheOpenOne() {
    let chats = IdentifiedArray(
      uniqueElements: (0..<500).map {
        QuickChat(title: "\($0)", createdAt: Bench.now.addingTimeInterval(-Double($0)))
      })
    #expect(SidebarChats(chats, open: nil, showsAll: false).recents.count == 30)
    #expect(SidebarChats(chats, open: nil, showsAll: false).hasMore)
    #expect(SidebarChats(chats, open: nil, showsAll: true).recents.count == 500)
    #expect(SidebarChats(chats, open: chats[44].id, showsAll: false).recents.count == 45)
  }

  // MARK: Dragging

  @Test func aLoopIsPutBetweenTwoOthersOnlyAtTheTopOfItsFolder() throws {
    let state = Bench.state()
    let project = state.projects[1]
    let roots = SidebarReorder.roots(project)
    let list = Bench.list(state).projects[0]
    let release = try #require(list.loops.first { $0.title == "Release" })
    let clipboard = try #require(list.loops.first { $0.title == "NodeClipboard" })
    let parent = try #require(list.loops.first { $0.title == "UsageTelemetry" })
    let child = try #require(list.loops.first { $0.title == "UsageCounts" })
    func mark(_ id: UUID, _ over: CodeList.Loop, _ y: CGFloat, path: String = project.id)
      -> SidebarDropMark?
    {
      SidebarReorder.mark(
        LoopDragPayload(projectPath: path, nodeID: id), over: over, at: y, roots: roots)
    }
    #expect(mark(release.id, clipboard, 2) == .before)
    #expect(mark(release.id, clipboard, 26) == .after)
    #expect(mark(release.id, clipboard, 14) == nil, "the middle takes the loop under it")
    #expect(mark(release.id, parent, 26) == nil, "its child is the next line")
    #expect(mark(release.id, child, 2) == nil)
    #expect(mark(child.id, release, 2) == nil)
    #expect(mark(release.id, release, 2) == nil)
    #expect(mark(release.id, clipboard, 2, path: "/tmp/other") == nil)

    let after = SidebarReorder.moving(release.id, .after, clipboard.id, in: roots)
    #expect(after.firstIndex(of: release.id) == 2)
    #expect(Set(after) == Set(roots))
    #expect(
      SidebarReorder.moving(clipboard.id, .before, release.id, in: roots).first == clipboard.id)
  }

  @Test func aLoopOfTheGraphStaysThere() {
    let highlight = LoopDropPlanner.highlight(
      for: LoopDragPayload(projectPath: LoopGraphScope.globalPath, nodeID: UUID()),
      onto: .folder("/tmp/left/graphcode"), move: true, in: Bench.graphcode.graph)
    #expect(highlight == .refused)
  }

  // MARK: The menu that adds a folder

  @Test func theMenuOffersWhatItDidAndNoFolderThatIsOpen() {
    var state = Bench.state()
    state.welcome.recentProjects = [
      ProjectRef(path: "/tmp/left/graphcode", name: "graphcode"),
      ProjectRef(path: "/tmp/HSA-2026", name: "HSA-2026"),
    ]
    let menu = AddFolderMenu(state, offersCodespaces: true, forNewLoop: false)
    #expect(
      menu.parts.map { $0.items.map(\.title) } == [
        [
          "Open folder…", "Clone repository…", "Add remote repository…", "Add codespace…",
        ], ["HSA-2026"],
      ])
    #expect(menu.parts.map(\.title) == [nil, "Recent"])
    let without = AddFolderMenu(state, offersCodespaces: false, forNewLoop: false)
    #expect(!without.parts[0].items.map(\.choice).contains(.codespace))
    let asked = AddFolderMenu(state, offersCodespaces: false, forNewLoop: true)
    #expect(asked.parts[0].title == "New loop in")
    #expect(asked.parts[0].items.map(\.title) == ["graphcode", "looping", "supacode"])
  }

  @Test func aChosenEntryRuns() throws {
    var chosen: [AddFolderMenu.Choice] = []
    let menu = AddFolderMenu(AppFeature.State(), offersCodespaces: true, forNewLoop: true)
      .menu { chosen.append($0) }
    for index in menu.items.indices { menu.performActionForItem(at: index) }
    #expect(chosen == [.openFolder, .clone, .remote, .codespace])
  }
}

/// The tab, what each had open last, and the folds.
@MainActor
@Suite
struct LeftSidebarTabTests {
  typealias Bench = LeftSidebarBench

  private final class Saved: @unchecked Sendable {
    var all: [(tab: SidebarTab, folds: SidebarFolds)] = []
  }

  private let saved = Saved()
  private let path = "/tmp/left/graphcode"

  private func makeStore(
    _ state: AppFeature.State, tab: SidebarTab = .code
  ) -> TestStore<AppFeature.State, AppFeature.Action> {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("left-sidebar-\(UUID())", isDirectory: true)
    let saved = saved
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.quickChatStore = QuickChatStore(baseDirectory: folder)
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.loopHistoryStore = LoopHistoryStore(baseDirectory: folder)
      $0.orchestratorClient.send = { _ in }
      $0.gitClient.listWorktrees = { _ in [] }
      $0.sidebarMemory = SidebarMemory(
        load: { (tab, SidebarFolds()) }, save: { saved.all.append(($0, $1)) })
    }
    store.exhaustivity = .off
    return store
  }

  @Test func eachTabOpensWhatItHadLast() async throws {
    let state = Bench.state()
    let loop = try #require(state.projects[1].graph.nodes.first { $0.title == "Release" })
    let chat = try #require(state.quickChats.first)
    let store = makeStore(state)
    await store.send(.projects(.element(id: path, action: .nodeTapped(loop.id))))
    #expect(store.state.sidebarTab == .code)

    await store.send(.sidebar(.tabTapped(.chats)))
    await store.receive(\.quickChatsTapped)
    #expect(store.state.openLoop == nil)
    await store.send(.quickChatTapped(chat.id))

    await store.send(.sidebar(.tabTapped(.code)))
    await store.skipReceivedActions()
    #expect(store.state.openLoop?.node.id == loop.id)
    await store.send(.sidebar(.tabTapped(.chats)))
    await store.skipReceivedActions()
    #expect(store.state.openLoop?.node.id == chat.id)
    #expect(store.state.sidebarTab == .chats)
    #expect(saved.all.last?.tab == .chats)
  }

  @Test func theTabFollowsWhatIsOpenedElsewhere() async throws {
    let state = Bench.state()
    let loop = try #require(state.projects[1].graph.nodes.first)
    let chat = try #require(state.quickChats.first)
    let store = makeStore(state)
    await store.send(.projects(.element(id: path, action: .nodeTapped(loop.id))))
    await store.send(.quickChatTapped(chat.id))
    #expect(store.state.sidebarTab == .chats)
    await store.send(.historyBackTapped)
    #expect(store.state.openLoop?.node.id == loop.id)
    #expect(store.state.sidebarTab == .code)
    await store.send(.historyForwardTapped)
    #expect(store.state.sidebarTab == .chats)
    await store.send(.reviewAttentionTapped)
    await store.skipReceivedActions()
    #expect(store.state.sidebarTab == .code)
  }

  @Test func whatIsGoneIsNotOpened() async throws {
    var state = Bench.state()
    let store = makeStore(state)
    await store.send(.sidebar(.tabTapped(.chats)))
    await store.skipReceivedActions()
    await store.send(.sidebar(.tabTapped(.code)))
    await store.receive(\.projectHeaderTapped)
    #expect(store.state.selectedProjectPath == LoopGraphScope.globalPath)

    state.projects = []
    state.sidebar.tab = .chats
    state.sidebar.last[.code] = .loop(UUID(), in: path)
    state.detailSelection = .quickChats
    let empty = makeStore(state)
    await empty.send(.sidebar(.tabTapped(.code)))
    #expect(empty.state.detailSelection == nil)
    #expect(empty.state.sidebarTab == .code)
  }

  @Test func theNewNamesKeepWhatIsSaved() {
    #expect(SidebarTab.allCases.map(\.title) == ["Chats", "Graphs"])
    #expect(SidebarTab.allCases.map(\.rawValue) == ["chats", "code"])
    #expect(LoopGraph(scope: .global).project.name == "Graph")
    #expect(LoopGraph(scope: .global).project.shownName == "Overview")
    #expect(ProjectRef(path: "/tmp/Graph", name: "Graph").shownName == "Graph")
  }

  @Test func aStartOpensTheTabOfLastTime() async {
    var state = AppFeature.State()
    state.sidebar.tab = .code
    let store = makeStore(state, tab: .chats)
    store.dependencies.orchestratorClient.connect = { AsyncStream { $0.finish() } }
    await store.send(.task)
    #expect(store.state.sidebarTab == .chats)
    #expect(store.state.detailSelection == .quickChats)
    // The Graph arrives with every start and must not take the window.
    let graph = LoopGraph(
      project: ProjectRef(path: LoopGraphScope.globalPath, name: "Graph"))
    await store.send(.daemonEvent(.graphChanged(graph)))
    #expect(store.state.sidebarTab == .chats)
    #expect(store.state.detailSelection == .quickChats)
    await store.skipInFlightEffects()
  }

  @Test func newIsALoopOrAChatAsTheTabSays() async throws {
    let store = makeStore(Bench.state())
    await store.send(.projectHeaderTapped(LoopGraphScope.globalPath))
    await store.send(.sidebar(.newTapped))
    #expect(store.state.sidebar.addMenuRequests == 1)

    await store.send(.projectHeaderTapped(path))
    await store.send(.sidebar(.newTapped))
    await store.skipReceivedActions()
    #expect(store.state.sidebar.addMenuRequests == 1)
    #expect(store.state.projects[id: path]?.showingNewNodeForm == true)

    let before = store.state.quickChats.count
    await store.send(.sidebar(.tabTapped(.chats)))
    await store.skipReceivedActions()
    await store.send(.sidebar(.newTapped))
    await store.skipReceivedActions()
    #expect(store.state.quickChats.count == before, "a chat is made by its first message")
    #expect(store.state.openLoop == nil && store.state.detailSelection == .quickChats)
  }

  @Test func aLoopPutUnderAParentUnfoldsItAndOldOnesStay() async throws {
    var state = Bench.state()
    state.sidebar.folds.openLoops = []
    let store = makeStore(state)
    var graph = state.projects[1].graph
    let parent = try #require(graph.nodes.first { $0.title == "OneTopBar" })
    let top = try #require(graph.nodes.first { $0.title == "NodChatImprovements (2)" })
    let child = Bench.loop("New", hours: 0)
    graph.nodes.append(child)
    await store.send(.daemonEvent(.graphChanged(graph)))
    await store.skipReceivedActions()
    #expect(store.state.sidebar.folds.openLoops.isEmpty)
    graph.edges.append(LoopEdge(from: parent.id, to: child.id))
    await store.send(.daemonEvent(.graphChanged(graph)))
    await store.skipReceivedActions()
    #expect(store.state.sidebar.folds.openLoops == [parent.id, top.id])

    let other = Bench.folder(
      "later", [(Bench.loop("A", hours: 1), nil), (Bench.loop("B", hours: 1), "A")])
    await store.send(.daemonEvent(.graphChanged(other.graph)))
    #expect(store.state.sidebar.folds.openLoops == [parent.id, top.id])
  }

  @Test func theFoldsAreKeptAndReadAgain() async throws {
    let name = "left-sidebar-\(UUID())"
    let defaults = { @Sendable in UserDefaults(suiteName: name) ?? .standard }
    let memory = SidebarMemory.stored(
      in: defaults, workspace: ".graphcode")
    defer { UserDefaults.standard.removePersistentDomain(forName: name) }
    #expect(memory.load().tab == .code)
    let folds = SidebarFolds(
      folders: ["/tmp/a"], groups: [.otherComputers], openLoops: [UUID(), UUID()])
    memory.save(.chats, folds)
    #expect(memory.load().tab == .chats)
    #expect(memory.load().folds == folds)
    let other = SidebarMemory.stored(
      in: defaults, workspace: ".graphcode-two")
    #expect(other.load().tab == .code)

    let store = makeStore(Bench.state())
    await store.send(.sidebar(.folderToggled(path)))
    await store.send(.sidebar(.groupToggled(.projects)))
    #expect(saved.all.last?.folds.folders.contains(path) == true)
    #expect(saved.all.last?.folds.groups == [.projects])
    await store.send(.sidebar(.folderToggled(path)))
    #expect(saved.all.last?.folds.folders.contains(path) == false)
  }
}
