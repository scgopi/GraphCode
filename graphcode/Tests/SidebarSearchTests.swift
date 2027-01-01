import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit
import Testing

@testable import graphcode

@MainActor
@Suite
struct SidebarSearchTests {
  private let release = LoopNode(title: "Release")
  private let main = LoopNode(title: "Main")
  private let path = "/tmp/sidebar-\(UUID().uuidString)"

  private func graph() -> LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: path, name: "p"))
    for node in [main, LoopNode(title: "Next release"), release] { graph.nodes.append(node) }
    graph.mailroom = [
      post(1, release, "@Main: nothing to see"), post(2, main, "@Release: go on"),
      post(3, main, "the Café is open", topic: "RELEASE", note: true),
      post(4, main, String(repeating: "x ", count: 400) + "release", note: true),
      post(5, main, "@Main: other"),
      post(6, release, "@Main: receipt", written: false),
    ]
    return graph
  }

  private func post(
    _ id: Int, _ from: LoopNode, _ body: String, topic: String? = nil, note: Bool = false,
    written: Bool = true
  ) -> MailroomPost {
    MailroomPost(
      id: id, at: Date(), authorID: from.id, author: from.title, topic: topic, body: body,
      kind: note ? .notice : .letter, wasWritten: written)
  }

  private func find(_ text: String, _ filter: SidebarMailFilter = .all) -> SidebarFound {
    SidebarFound(
      SidebarQuery(text), graph: graph(), loop: main.id, filter: filter, hasMail: true)
  }

  @Test
  func namesSenderReceiverTopicAndTheWholeTextAreSearchedInAnyCase() {
    let found = find(" rElease ")
    #expect(found.loops.map(\.title) == ["Release", "Next release"])
    #expect(found.messages.map(\.id) == [4, 3, 2, 1])
    #expect(find("cafe").messages.map(\.id) == [3])
  }

  @Test
  func theListChosenHoldsInTheSearchAndTheRestIsStillCounted() {
    let found = find("release", .notes)
    #expect(found.messages.map(\.id) == [4, 3])
    #expect(found.allMessages == 4)
    #expect(!found.isNothing)
  }

  @Test
  func nothingFoundSaysWhatWasSearched() {
    let found = find("sidebard")
    #expect(found.isNothing)
    #expect(found.searched(in: "p") == "Searched 3 loops and 5 messages in p.")
    #expect(!SidebarQuery("  ").matches("a"))
  }

  @Test
  func aMatchDeepInAMessageIsShown() {
    let query = SidebarQuery("release")
    let text = String(repeating: "x", count: 500) + "release"
    #expect(query.excerpt(of: text) == "…" + String(repeating: "x", count: 30) + "release")
    #expect(query.excerpt(of: "a release") == "a release")
  }

  @Test
  func everyMatchIsMarkedAndNothingElse() {
    let pieces = SidebarQuery("ab").pieces(of: AttributedString("xabxABab"))
    #expect(pieces.map { String($0.text.characters) } == ["x", "ab", "x", "AB", "ab"])
    #expect(pieces.map(\.isMatch) == [false, true, false, true, true])
  }

  private func store(_ change: (inout LoopWorkspaceFeature.State) -> Void = { _ in })
    -> TestStoreOf<LoopWorkspaceFeature>
  {
    let graph = graph()
    var state = LoopWorkspaceFeature.State(
      node: graph.nodes[0], graph: graph,
      layout: .defaultLayout(forNode: graph.nodes[0].id), projectPath: path, projectName: "p")
    state.isRailVisible = true
    state.sidebar.filter = .all
    change(&state)
    let store = TestStore(initialState: state) { LoopWorkspaceFeature() }
    store.exhaustivity = .off
    return store
  }

  @Test
  func theArrowsMoveOverLoopsAndMailAndStopAtTheEnds() async {
    let store = store()
    await store.send(.sidebar(.search(.changed("release"))))
    let hits = store.state.sidebarFound.hits
    #expect(store.state.sidebar.search.choice == hits.first)
    await store.send(.sidebar(.search(.moved(-1))))
    #expect(store.state.sidebar.search.choice == hits.first)
    for _ in 0..<10 { await store.send(.sidebar(.search(.moved(1)))) }
    #expect(store.state.sidebar.search.choice == hits.last)
  }

  @Test
  func returnOpensALoopOrAMessageInPlace() async {
    let store = store()
    await store.send(.sidebar(.search(.changed("release"))))
    await store.send(.sidebar(.search(.chosenOpened)))
    await store.receive(\.railTargetTapped)
    await store.send(.sidebar(.search(.changed("cafe"))))
    await store.send(.sidebar(.search(.chosenOpened)))
    await store.receive(\.sidebar.messageTapped)
    #expect(store.state.sidebar.openMessage == 3)
    #expect(store.state.sidebar.search.text == "cafe")
    UserDefaults.standard.removeObject(forKey: SidebarStore.openedKey(path))
  }

  @Test
  func escClearsFirstAndThenGivesTheKeyboardBack() async {
    let store = store()
    await store.send(.sidebar(.search(.changed("release"))))
    let before = store.state.chatFocusRequests
    await store.send(.sidebar(.search(.left)))
    #expect(store.state.sidebar.search.text.isEmpty)
    #expect(store.state.chatFocusRequests == before)
    await store.send(.sidebar(.search(.left)))
    #expect(store.state.chatFocusRequests == before + 1)
  }

  @Test
  func theKeysBringAHiddenSidebarOnScreenAndNeverHideIt() async {
    let store = store { $0.isRailVisible = false }
    await store.send(.sidebar(.search(.asked)))
    await store.receive(\.railToggled)
    #expect(store.state.isRailVisible)
    #expect(store.state.sidebar.search.wantsKeyboard)
    await store.send(.sidebar(.search(.taken)))
    await store.send(.sidebar(.search(.asked)))
    #expect(store.state.isRailVisible)
  }
}
