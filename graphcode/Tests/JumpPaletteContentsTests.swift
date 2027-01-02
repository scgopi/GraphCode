import ComposableArchitecture
import Foundation
import GraphcodeKit
import IdentifiedCollections
import MailroomKit
import Testing

@testable import graphcode

/// ⌘K with what a loop was asked and what it answered, from the loop to the row.
@MainActor
@Suite
struct JumpPaletteContentsTests {
  private func graph(_ nodes: [LoopNode], mail: [String] = []) -> LoopGraph {
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/jump-contents", name: "garden"),
      nodes: IdentifiedArrayOf<LoopNode>(uniqueElements: nodes))
    graph.mailroom = mail.enumerated().map { index, body in
      MailroomPost(
        id: index + 1, at: Date(timeIntervalSince1970: Double(index)), authorID: nil,
        author: "Gate", topic: nil, body: body)
    }
    return graph
  }

  private func state(_ graph: LoopGraph, query: String) -> AppFeature.State {
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: graph))
    state.jumpQuery = query
    state.jumpChats = ChatAnswer(typed: query)
    return state
  }

  private func line(_ query: String, _ node: LoopNode) -> String? {
    JumpPalette.loops(query: query, graphs: [(graph([node]), "/g")], attention: []).shown.first?
      .line.map { "\($0.place.title): \($0.text)" }
  }

  @Test
  func everyPlaceOfALoopIsSearched() {
    var node = LoopNode(
      title: "Shed", firstInstruction: "Paint the fence", goal: GoalSpec(summary: "Dry the seeds"))
    node.resolution = LoopResolution(basis: .agentReported, detail: "The pump runs again")
    node.summary = LoopSummary(
      beats: [SummaryBeat(id: "1", at: Date(), pass: 1, kind: .thinking, text: "Raking the bed")],
      passes: [PassSummary(pass: 1, text: "Pruned the roses")])
    #expect(line("fence", node) == "First task: Paint the fence")
    #expect(line("seeds", node) == "Goal: Dry the seeds")
    #expect(line("pump", node) == "Result: The pump runs again")
    #expect(line("raking", node) == "Summary: Raking the bed")
    #expect(line("roses", node) == "Summary: Pruned the roses")
    #expect(line("shed", node) == nil)
  }

  @Test
  func theTaskOfATimedLoopIsItsFirstTask() {
    let node = LoopNode(title: "Shed", loopType: .timeBased, triggerPrompt: "Water the ferns")
    #expect(line("ferns", node) == "First task: Water the ferns")
  }

  @Test
  func loopsFoundByContentsAreCutAndMailStaysInView() async {
    let nodes = (0..<9).map { LoopNode(title: "Oak \($0)", firstInstruction: "Paint the fence") }
    let graph = graph(nodes, mail: ["The fence is wet"])
    let store = TestStore(initialState: state(graph, query: "fence")) { AppFeature() }
    store.exhaustivity = .off
    let rows = store.state.jumpRows
    #expect(rows.count == 8)
    #expect(rows[6] == .allLoops(9))
    #expect(rows[7].group == .mail)

    await store.send(.jumpSelectionMoved(6))
    await store.send(.jumpAllLoopsShown)
    #expect(store.state.jumpRows.count == 10)
    #expect(store.state.jumpSelection == 6)

    await store.send(.jumpQueryChanged("fenc"))
    #expect(store.state.jumpRows.contains(.allLoops(9)))
  }

  @Test
  func showAllGoesToTheFirstNewLoopAlsoAheadOfTheLoopsOfAProject() async {
    let asked = (0..<8).map { LoopNode(title: "Oak \($0)", firstInstruction: "The garden fence") }
    let graph = graph(asked + [LoopNode(title: "Zinnia")])
    let store = TestStore(initialState: state(graph, query: "garden")) { AppFeature() }
    store.exhaustivity = .off
    #expect(store.state.jumpRows.count == 8)
    await store.send(.jumpSelectionMoved(7))
    await store.send(.jumpAllLoopsShown)
    #expect(store.state.jumpSelection == 6)
  }

  @Test
  func aWordThatMailHasIsNoMistake() {
    let node = LoopNode(title: "Shed", firstInstruction: "Trim the hedge")
    #expect(state(graph([node]), query: "wedge").jumpRows.count == 1)
    let withMail = state(graph([node], mail: ["Use the wedge"]), query: "wedge").jumpRows
    #expect(withMail.map(\.group) == [.mail])
  }
}
