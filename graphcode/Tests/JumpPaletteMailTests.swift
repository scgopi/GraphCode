import ComposableArchitecture
import Foundation
import GraphcodeKit
import IdentifiedCollections
import MailroomKit
import Testing

@testable import graphcode

@MainActor
@Suite
struct JumpPaletteMailTests {
  private let writer = LoopNode(title: "Writer", state: .running)
  private let reader = LoopNode(title: "Reader", state: .running)

  private func graph(_ name: String, _ ages: [Double], body: String = "the release")
    -> LoopGraph
  {
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/jump-\(name)", name: name),
      nodes: IdentifiedArrayOf<LoopNode>(uniqueElements: [reader, writer]))
    graph.mailroom = ages.enumerated().map { index, age in
      MailroomPost(
        id: index + 1, at: Date(timeIntervalSinceNow: -age), authorID: writer.id,
        author: writer.title, topic: "direct", body: "@Reader: \(body)", kind: .letter,
        wasWritten: true)
    }
    return graph
  }

  @Test
  func mailOfAllProjectsIsFoundNewestFirst() {
    let mail = JumpPalette.mail(
      query: "RELEASE",
      graphs: [(graph("a", [30, 10]), "/a"), (graph("b", [20]), "/b")])
    #expect(mail.map(\.projectName) == ["a", "b", "a"])
    #expect(JumpPalette.mail(query: " ", graphs: [(graph("a", [1]), "/a")]).isEmpty)
  }

  @Test
  func fourMessagesAreShownAndOneRowForTheRest() {
    let mail = JumpPalette.mail(
      query: "release", graphs: [(graph("a", [1, 2, 3, 4, 5]), "/a")])
    let rows = JumpPalette.rows(loops: .init(), mail: mail, showsAllMail: false)
    #expect(rows.count == 5)
    #expect(rows.last == .allMail(5))
    #expect(JumpPalette.rows(loops: .init(), mail: mail, showsAllMail: true).count == 5)
    #expect(
      JumpPalette.rows(loops: .init(), mail: Array(mail.prefix(4)), showsAllMail: false).count == 4)
  }

  @Test
  func todayHasATimeAndAnEarlierDayItsName() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = Date(timeIntervalSince1970: 1_798_848_000 - 86_400 + 15 * 3600)
    var graph = graph("looping", [0])
    graph.mailroom[0] = MailroomPost(
      id: 1, at: now.addingTimeInterval(-3600), authorID: writer.id, author: "Writer",
      topic: nil, body: "release")
    func when() -> String? {
      JumpPalette.mail(query: "release", graphs: [(graph, "/a")]).first?
        .when(now: now, calendar: calendar)
    }
    #expect(when() == "looping, 14:00")
  }

  private func app(_ open: Int?) -> (AppFeature.State, LoopGraph, LoopGraph) {
    let first = graph("a", [10])
    let second = graph("b", [5])
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: first))
    state.projects.append(ProjectFeature.State(graph: second))
    if let open {
      state.openLoop = LoopWorkspaceFeature.State(
        node: first.nodes[open], graph: first,
        layout: .defaultLayout(forNode: first.nodes[open].id),
        projectPath: first.project.path, projectName: "a")
    }
    return (state, first, second)
  }

  @Test
  func aMessageOfTheOpenProjectLeavesTheLoopOpenAndShowsIt() async throws {
    let (state, first, _) = app(0)
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(
        baseDirectory: FileManager.default.temporaryDirectory
          .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true))
    }
    store.exhaustivity = .off
    let mail = try #require(
      JumpPalette.mail(query: "release", graphs: [(first, first.project.path)]).first)
    await store.send(.jumpMailSelected(mail))
    await store.receive(\.openLoop.sidebar.messageShown)
    #expect(store.state.openLoop?.id == first.nodes[0].id)
    #expect(store.state.openLoop?.sidebar.openMessage == 1)
    UserDefaults.standard.removeObject(forKey: SidebarStore.openedKey(first.project.path))
  }

  @Test
  func aMessageOfAnotherProjectOpensWhoWroteIt() async throws {
    let (state, _, second) = app(0)
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(
        baseDirectory: FileManager.default.temporaryDirectory
          .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true))
    }
    store.exhaustivity = .off
    let mail = try #require(
      JumpPalette.mail(query: "release", graphs: [(second, second.project.path)]).first)
    await store.send(.jumpMailSelected(mail))
    await store.receive(\.openLoop.sidebar.messageShown)
    #expect(store.state.openLoop?.projectPath == second.project.path)
    #expect(store.state.openLoop?.id == second.nodes[1].id)
    UserDefaults.standard.removeObject(forKey: SidebarStore.openedKey(second.project.path))
  }

  @Test
  func aWriterThatCannotBeOpenedIsPassedOver() {
    var graph = graph("a", [1])
    graph.nodes[1].state = .blocked
    graph.nodes[1].loopType = .goalBased
    let message = SidebarMessage.all(in: graph)[0]
    #expect(JumpPalette.host(of: message, in: graph)?.title == "Reader")
  }
}
