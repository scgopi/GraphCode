import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import Testing

@testable import graphcode

@Suite
struct SidebarMailTests {
  private let release = LoopNode(title: "Release")
  private let main = LoopNode(title: "Main")

  private func graph(_ posts: [MailroomPost], more: [LoopNode] = []) -> LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"))
    for node in [main, release] + more { graph.nodes.append(node) }
    graph.mailroom = posts
    return graph
  }

  private func letter(
    _ id: Int, from: LoopNode?, _ body: String, written: Bool = true, at: Date = Date()
  ) -> MailroomPost {
    MailroomPost(
      id: id, at: at, authorID: from?.id, author: from?.title ?? "a human", topic: "direct",
      body: body, kind: .letter, wasWritten: written)
  }

  private func note(_ id: Int, from: LoopNode?, _ body: String, topic: String? = nil)
    -> MailroomPost
  {
    MailroomPost(
      id: id, at: Date(), authorID: from?.id, author: from?.title ?? "a human", topic: topic,
      body: body)
  }

  private func message(_ post: MailroomPost, more: [LoopNode] = []) -> SidebarMessage {
    SidebarMessage.all(in: graph([post], more: more))[0]
  }

  @Test
  func aLettersReceiverIsReadFromItsStartAndLeftOutOfItsText() {
    let message = message(letter(1, from: release, "@Main: it is green: all of it"))
    #expect(message.receiver == .loop(name: "Main", id: main.id))
    #expect(message.text == "it is green: all of it")
    #expect(message.receiverName(seenFrom: main.id) == "this loop")
    #expect(message.receiverName(seenFrom: release.id) == "Main")
  }

  @Test
  func aNameWithAColonIsReadWhole() {
    let odd = LoopNode(title: "Main: part 2")
    let message = message(letter(1, from: release, "@Main: part 2: go"), more: [odd])
    #expect(message.receiver == .loop(name: "Main: part 2", id: odd.id))
    #expect(message.text == "go")
  }

  @Test(arguments: [
    ("@Gone: hello", SidebarMessage.Receiver.loop(name: "Gone", id: nil), "hello"),
    ("@all: hello", .everyone, "hello"), ("hello", .unknown, "hello"), ("@", .unknown, "@"),
    ("@Main hello", .unknown, "@Main hello"),
  ])
  func otherStartsLoseNothing(
    _ body: String, _ receiver: SidebarMessage.Receiver, _ text: String
  ) {
    let message = message(letter(1, from: release, body))
    #expect(message.receiver == receiver)
    #expect(message.text == text)
  }

  @Test
  func aNoteIsForAllLoopsAlsoWhenItBeginsLikeALetter() {
    let message = message(note(1, from: release, "@Main: not a letter", topic: "build"))
    #expect(message.receiver == .everyone)
    #expect(message.text == "@Main: not a letter")
    #expect(message.receiverName(seenFrom: main.id) == "all loops, build")
  }

  @Test
  func twoLoopsOfOneNameAreNotGuessedApart() {
    let message = message(
      letter(1, from: release, "@Main: hello"), more: [LoopNode(title: "Main")])
    #expect(message.receiver == .loop(name: "Main", id: nil))
    #expect(message.counterpart(of: release.id, in: graph([])) == nil)
  }

  @Test
  func thePersonIsYouAndTheirOwnWordsAreNeverNew() {
    let message = message(note(5, from: nil, "only when green"))
    #expect(message.sender == "You")
    #expect(!SidebarState().isNew(message, seen: nil))
  }

  @Test
  func openGoesToWhereItCameFromOrWhereItWent() {
    let graph = graph([
      letter(1, from: release, "@Main: a"), letter(2, from: main, "@Release: b"),
      letter(3, from: nil, "@Main: c"), note(4, from: main, "d"),
    ])
    let all = SidebarMessage.all(in: graph).reversed()
    #expect(
      all.map { $0.counterpart(of: main.id, in: graph)?.title } == ["Release", "Release", nil, nil])
  }

  @Test
  func theThreeListsHoldWhatTheySay() {
    let third = LoopNode(title: "Third")
    let graph = graph(
      [
        letter(1, from: release, "@Main: a"), letter(2, from: main, "@Third: b"),
        letter(3, from: release, "@Third: c"), note(4, from: release, "d"),
        note(5, from: main, "e"), letter(6, from: nil, "@all: f"),
      ], more: [third])
    func ids(_ filter: SidebarMailFilter) -> [Int] {
      SidebarMessage.all(in: graph).filter { $0.passes(filter, loop: main.id) }.map(\.id)
    }
    #expect(ids(.all) == [6, 5, 4, 3, 2, 1])
    #expect(ids(.thisLoop) == [6, 5, 2, 1])
    #expect(ids(.notes) == [5, 4])
  }

  @Test
  func theDaysAreNamedOnce() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = Date(timeIntervalSince1970: 1_798_848_000 + 15 * 3600)
    let ages: [Double] = [1, 2, 20, 72, 24 * 40]
    let posts = ages.enumerated().map { index, hours in
      letter(
        ages.count - index, from: release, "@Main: x", at: now.addingTimeInterval(-hours * 3600))
    }
    let messages = SidebarMessage.all(in: graph(posts.reversed()))
    let rows = SidebarMailRow.rows(messages, now: now, calendar: calendar)
    let days = rows.compactMap { row -> String? in
      if case .day(let name, _) = row { return name }
      return nil
    }
    #expect(days == ["Today", "Yesterday", "Dec 30, 2026", "Nov 23, 2026"])
    #expect(Set(rows.map(\.id)).count == rows.count)
  }

  @Test
  func nothingInAMessageIsReadAsMarkup() {
    let odd = LoopNode(title: "[click](https://evil.example)")
    let message = message(letter(1, from: odd, "@Main: **x** https://evil.example"), more: [odd])
    let title = SidebarMessageWords.title(message, seenFrom: nil)
    #expect(String(title.characters) == "[click](https://evil.example) to Main")
    #expect(title.runs.allSatisfy { $0.link == nil })
    #expect(message.text == "**x** https://evil.example")
  }

  // MARK: The note

  @Test
  func aNoteSaysWhatIsLeftOnlyNearTheEnd() {
    #expect(SidebarNote(text: String(repeating: "a", count: 903)).countWords == nil)
    #expect(SidebarNote(text: String(repeating: "a", count: 904)).countWords == "120 left")
    #expect(SidebarNote(text: String(repeating: "é", count: 512)).countWords == "0 left")
    let long = SidebarNote(text: String(repeating: "a", count: 1030))
    #expect(long.countWords == "6 too many")
    #expect(!long.canPost)
    #expect(!SidebarNote(text: " \n").canPost)
  }

  @Test
  func aTopicIsCutToWhatTheBoardTakes() {
    let topic = SidebarNote.fitting(topic: String(repeating: "é", count: 40))
    #expect(topic.utf8.count == 64)
  }
}

/// New or not, and the note, as the sidebar keeps them over loops and restarts.
@MainActor
@Suite
struct SidebarStateTests {
  private let path = "/tmp/sidebar-\(UUID().uuidString)"

  private func graph(_ ids: ClosedRange<Int>) -> LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: path, name: "p"))
    graph.nodes.append(LoopNode(title: "A"))
    graph.nodes.append(LoopNode(title: "B"))
    graph.mailroom = ids.map {
      MailroomPost(
        id: $0, at: Date(), authorID: nil, author: "Peer", topic: nil, body: "n\($0)")
    }
    return graph
  }

  private func workspace(_ graph: LoopGraph, _ index: Int = 0) -> LoopWorkspaceFeature.State {
    var state = LoopWorkspaceFeature.State(
      node: graph.nodes[index], graph: graph,
      layout: .defaultLayout(forNode: graph.nodes[index].id), projectPath: path,
      projectName: "p")
    state.isRailVisible = true
    state.seenMailroomPostID = LoopWorkspaceRail.loadSeenMailroomPost(forProjectPath: path)
    state.sidebar.load(projectPath: path)
    return state
  }

  private func store(_ state: LoopWorkspaceFeature.State) -> TestStoreOf<LoopWorkspaceFeature> {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    let store = TestStore(initialState: state) {
      LoopWorkspaceFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
    }
    store.exhaustivity = .off
    return store
  }

  private func new(_ state: LoopWorkspaceFeature.State) -> [Int] {
    SidebarMessage.all(in: state.graph)
      .filter { state.sidebar.isNew($0, seen: state.seenMailroomPostID) }.map(\.id)
  }

  private func forget() {
    for key in [
      LoopWorkspaceRail.seenMailroomPostDefaultsKey(forProjectPath: path),
      SidebarStore.openedKey(path), SidebarStore.noteKey(path),
    ] { UserDefaults.standard.removeObject(forKey: key) }
  }

  @Test
  func openingAMessageTakesItsDotAndNoOther() async {
    defer { forget() }
    let store = store(workspace(graph(1...4)))
    await store.send(.sidebar(.messageTapped(2)))
    #expect(new(store.state) == [4, 3, 1])
    #expect(store.state.sidebar.openMessage == 2)

    await store.send(.sidebar(.messageTapped(2)))
    #expect(store.state.sidebar.openMessage == nil)
    #expect(new(store.state) == [4, 3, 1], "folding it does not make it new again")
  }

  @Test
  func whatWasOpenedIsStillKnownAfterARestart() async {
    defer { forget() }
    let store = store(workspace(graph(1...4)))
    await store.send(.sidebar(.messageTapped(4)))
    #expect(new(workspace(graph(1...5))) == [5, 3, 2, 1])
  }

  @Test
  func markAllReadClearsEveryDotAndLaterMailIsNew() async {
    defer { forget() }
    let store = store(workspace(graph(1...4)))
    await store.send(.sidebar(.messageTapped(2)))
    await store.send(.sidebar(.allMarkedRead))
    #expect(new(store.state).isEmpty)
    #expect(new(workspace(graph(1...6))) == [6, 5])
    #expect(SidebarStore.loadOpened(path).isEmpty)
  }

  @Test
  func aNoteStaysUntilItIsPosted() async {
    defer { forget() }
    let store = store(workspace(graph(1...1)))
    await store.send(.sidebar(.noteOpened))
    await store.send(.sidebar(.noteChanged("wait for")))
    await store.send(.sidebar(.noteTopicChanged("release")))
    let before = store.state.chatFocusRequests
    await store.send(.sidebar(.noteClosed))
    #expect(!store.state.sidebar.note.isOpen)
    #expect(store.state.chatFocusRequests == before + 1, "the terminal gets the keyboard back")

    let later = workspace(graph(1...1), 1)
    #expect(later.sidebar.note.text == "wait for")
    #expect(later.sidebar.note.topic == "release")
  }

  @Test
  func aNoteThatDidNotArriveKeepsItsText() async {
    defer { forget() }
    var state = workspace(graph(1...1))
    state.sidebar.note = SidebarNote(text: "x")
    state.sidebar.note.isOpen = true
    state.noteAnswered("x", arrived: false)
    #expect(state.sidebar.note.text == "x")
    #expect(state.sidebar.note.hasFailed)
    state.noteAnswered("x", arrived: true)
    #expect(state.sidebar.note == SidebarNote())
  }

  @Test
  func whatWasTypedWhileANoteWasSentIsKept() {
    var state = workspace(graph(1...1))
    state.sidebar.note = SidebarNote(text: "first and more")
    state.noteAnswered("first", arrived: true)
    #expect(state.sidebar.note.text == "first and more")
  }

  @Test
  func aMessageFromQuickSearchOpensTheSidebarAndLeavesAFilterThatHidesIt() async {
    defer { forget() }
    let kept = SidebarStore.loadFilter()
    defer { SidebarStore.save(kept) }
    var state = workspace(graph(1...3))
    state.isRailVisible = false
    state.sidebar.filter = .thisLoop
    let store = store(state)
    await store.send(.sidebar(.messageShown(2)))
    await store.receive(\.railToggled)
    #expect(store.state.isRailVisible)
    #expect(store.state.sidebar.filter == .all)
    #expect(store.state.sidebar.openMessage == 2)
    #expect(store.state.sidebar.jumps == 1)
  }

  // MARK: Leaving the loop

  private func app(_ open: LoopWorkspaceFeature.State, _ graph: LoopGraph) -> AppFeature.State {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: graph))
    state.openLoop = open
    return state
  }

  @Test
  func goingStraightToAnotherLoopClearsTheDots() async {
    defer { forget() }
    let graph = graph(1...4)
    let store = TestStore(initialState: app(workspace(graph), graph)) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(
        baseDirectory: FileManager.default.temporaryDirectory
          .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true))
    }
    store.exhaustivity = .off
    await store.send(.projects(.element(id: path, action: .nodeTapped(graph.nodes[1].id))))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.openLoop?.id == graph.nodes[1].id)
    #expect(store.state.openLoop?.seenMailroomPostID == 4)
    #expect(LoopWorkspaceRail.loadSeenMailroomPost(forProjectPath: path) == 4)
  }

  @Test
  func goingToTheGraphClearsThemAndAHiddenSidebarDoesNot() async {
    for isVisible in [true, false] {
      forget()
      let graph = graph(1...4)
      var open = workspace(graph)
      open.isRailVisible = isVisible
      let store = TestStore(initialState: app(open, graph)) { AppFeature() }
      store.exhaustivity = .off
      await store.send(.openLoop(.showInGraphTapped))
      #expect(store.state.openLoop == nil)
      let seen = LoopWorkspaceRail.loadSeenMailroomPost(forProjectPath: path)
      #expect(seen == (isVisible ? 4 : nil))
    }
    forget()
  }
}
