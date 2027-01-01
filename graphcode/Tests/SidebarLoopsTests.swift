import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@Suite
struct SidebarLoopsTests {
  private func graph(
    _ node: LoopNode, children: [LoopNode] = [], parents: [LoopNode] = [],
    edge: (LoopNode) -> LoopEdge? = { _ in nil }
  ) -> LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"))
    for each in [node] + parents + children { graph.nodes.append(each) }
    for parent in parents { graph.edges.append(LoopEdge(from: parent.id, to: node.id)) }
    for child in children {
      graph.edges.append(edge(child) ?? LoopEdge(from: node.id, to: child.id))
    }
    return graph
  }

  private func loop(_ title: String, _ state: LoopState = .running, createdBy: UUID? = nil)
    -> LoopNode
  {
    LoopNode(title: title, loopType: .goalBased, state: state, createdBy: createdBy)
  }

  @Test
  func aLoopThatOnlyStartsOthersHasChildLoops() {
    let node = loop("Main")
    let loops = SidebarLoops(
      node: node, graph: graph(node, children: [loop("A"), loop("B", .succeeded)]))

    #expect(loops.title == "Child loops")
    #expect(loops.count == "2, 1 running")
    #expect(loops.rows.map(\.title) == ["A", "B"])
  }

  @Test
  func aRunningLoopHasOnlyItsDotAndEveryOtherStateIsAWord() {
    let node = loop("Main")
    let all: [LoopState] = [.running, .succeeded, .failed, .stopped, .waiting, .awaitingInput]
    let loops = SidebarLoops(
      node: node, graph: graph(node, children: all.map { loop("\($0)", $0) }))
    let words = Dictionary(uniqueKeysWithValues: loops.rows.map { ($0.title, $0.words.full) })

    #expect(words["running"] == .some(nil))
    #expect(words["succeeded"] == "Done")
    #expect(words["failed"] == "Failed")
    #expect(words["stopped"] == "Stopped")
    #expect(words["waiting"] == "Waiting")
    #expect(words["awaitingInput"] == "Needs you")
    #expect(loops.rows.allSatisfy { $0.spoken.contains($0.state) })
  }

  @Test
  func whoNeedsYouComesFirstAndTheRestKeepsItsOrder() {
    let node = loop("Main")
    let children = [loop("A"), loop("B", .awaitingInput), loop("C"), loop("D", .blocked)]
    let loops = SidebarLoops(node: node, graph: graph(node, children: children))
    #expect(loops.rows.map(\.title) == ["B", "D", "A", "C"])
  }

  @Test(arguments: [(6, 6), (7, 5), (9, 5)])
  func moreThanSixShowFive(_ count: Int, _ shown: Int) {
    let node = loop("Main")
    let loops = SidebarLoops(
      node: node, graph: graph(node, children: (0..<count).map { loop("\($0)") }))
    #expect(loops.shown(all: false).count == shown)
    #expect(loops.shown(all: true).count == count)
  }

  @Test
  func theLoopItCameFromSaysSoAndAnotherOneDoesNot() {
    let parent = loop("Parent")
    let other = loop("Other")
    let node = loop("Main", createdBy: parent.id)
    let loops = SidebarLoops(
      node: node, graph: graph(node, children: [loop("Child")], parents: [parent, other]))

    #expect(loops.title == "Connected loops")
    #expect(loops.count == "3")
    #expect(loops.rows.map(\.note) == ["Started this loop", "Hands on to this loop", nil])
  }

  @Test
  func onlyWhatIsDifferentIsSaidOfAWire() {
    let node = loop("Main")
    let later = loop("Later", .idle)
    let failure = loop("Failure")
    let refused = loop("Refused", .idle)
    let plain = loop("Plain")
    let graph = graph(node, children: [later, failure, refused, plain]) { child in
      var edge = LoopEdge(from: node.id, to: child.id)
      if child.id == failure.id { edge.condition = .onFailure }
      if child.id == refused.id { edge.spawnRefusal = "no" }
      return edge
    }
    let rows = SidebarLoops(node: node, graph: graph).rows
    #expect(
      rows.map(\.words.full) == [
        "Starts when this is done", "On failure", "Not started, idle", nil,
      ])
    #expect(rows[2].words.short == "Idle")
  }

  @Test
  func twoWiresToOneLoopAreOneRow() {
    let node = loop("Main")
    let child = loop("A")
    var graph = graph(node, children: [child])
    graph.edges.append(LoopEdge(from: node.id, to: child.id))
    #expect(SidebarLoops(node: node, graph: graph).rows.count == 1)
  }

  // MARK: Passes

  private func measured(_ values: [Double], _ direction: MetricDirection) -> LoopNode {
    LoopNode(
      title: "M", loopType: .goalBased,
      goal: GoalSpec(summary: "s", metricCommand: "m", metricDirection: direction),
      metricHistory: values.map { MetricSample(value: $0, recordedAt: Date()) })
  }

  @Test
  func onePassIsNoTrend() {
    #expect(SidebarPasses(node: measured([1], .maximize)) == nil)
  }

  @Test
  func theLastSevenAreBarsAndAllOfThemCount() throws {
    let passes = try #require(
      SidebarPasses(node: measured([1, 2, 3, 60, 61, 62, 63, 64, 64, 68], .maximize)))
    #expect(passes.count == 10)
    #expect(passes.bars.count == 7)
    #expect(passes.bars.last == 1)
    #expect(passes.last == "68")
    #expect(passes.change == "up 4 in this pass")
  }

  @Test
  func aHigherBarIsBetterAlsoWhenLessIsBetter() throws {
    let passes = try #require(SidebarPasses(node: measured([10, 6], .minimize)))
    #expect(passes.bars == [0, 1])
    #expect(passes.change == "down 4 in this pass")
  }
}
