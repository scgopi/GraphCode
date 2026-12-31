import ComposableArchitecture
import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// How many loops a graph takes: 100 unfinished ones, and 300 in all where a loop asks.
@Suite
struct LoopLimitTests {
  private static let finished: [LoopState] = [.succeeded, .failed, .stalled, .stopped]

  private func loops(unfinished: Int, finished: Int = 0) -> [LoopNode] {
    (0..<unfinished).map { LoopNode(title: "Open\($0)", state: .idle) }
      + (0..<finished).map {
        LoopNode(title: "Done\($0)", state: Self.finished[$0 % Self.finished.count])
      }
  }

  private func graph(_ nodes: [LoopNode], _ edges: [LoopEdge] = []) -> LoopGraph {
    LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"),
      nodes: IdentifiedArray(uniqueElements: nodes),
      edges: IdentifiedArray(uniqueElements: edges))
  }

  /// The refusal, or nil when the loop was made.
  private func create(in store: GraphStore, by creator: UUID? = nil) async -> String? {
    let answer = await store.handle(
      .createNode(
        NodeDraft(
          title: "New", loopType: .turnBased, checkDescription: "?", firstInstruction: "Work",
          createdBy: creator)))
    guard case .rejected(let message, _) = answer else { return nil }
    return message
  }

  @Test func onlyUnfinishedLoopsCount() async throws {
    let store = GraphStore(graph: graph(loops(unfinished: 99, finished: 250)))
    #expect(await create(in: store) == nil)
    let refusal = try #require(await create(in: store))
    #expect(refusal.contains("100 unfinished loops (limit 100)"))
    #expect(refusal.contains("Stop or remove some first; finished loops do not count"))
    #expect(await store.graph.nodes.count == 350)
  }

  @Test func aFinishedLoopWorksAgainInAFullGraph() async throws {
    let done = LoopNode(
      title: "Done", loopType: .goalBased, goal: GoalSpec(summary: "First"), state: .succeeded)
    let store = GraphStore(graph: graph(loops(unfinished: 100) + [done]))
    #expect(await create(in: store) != nil)
    await store.handle(.updateNode(done.id, update: NodeUpdate(goalSummary: "Second")))
    #expect(await store.graph.nodes[id: done.id]?.state == .running)
  }

  /// Each new loop is made by the one before it, which then ends: never two unfinished ones.
  @Test func loopsThatMakeOneShortLoopAfterAnotherComeToAnEnd() async throws {
    let first = LoopNode(title: "First", state: .idle)
    let store = GraphStore(graph: graph([first]))
    var last = first.id
    var refusal: String?
    for _ in 0..<400 where refusal == nil {
      refusal = await create(in: store, by: last)
      if refusal == nil {
        await store.handle(.nodeCheckApproved(last))
        last = try #require(await store.graph.nodes.last?.id)
      }
    }
    #expect(await store.graph.nodes.count == 300)
    #expect(try #require(refusal).contains("300 loops with the finished ones"))
    #expect(await create(in: store) == nil)
  }

  @Test func aGraphOverBothLimitsGoesOnAsBefore() async throws {
    let nodes = loops(unfinished: 130, finished: 300)
    let store = GraphStore(graph: graph(nodes))
    #expect(await create(in: store) != nil)
    await store.handle(.renameNode(nodes[0].id, title: "Renamed"))
    await store.handle(.nodeCheckApproved(nodes[1].id))
    let now = await store.graph
    #expect(now.nodes.count == 430)
    #expect(now.nodes[id: nodes[0].id]?.title == "Renamed")
    #expect(now.nodes[id: nodes[1].id]?.state == .succeeded)
  }

  @Test(arguments: [(100, 0), (50, 250)])
  func aRefusedSpawnSaysSoAndIsNotTriedAgain(unfinished: Int, finished: Int) async throws {
    var nodes = loops(unfinished: unfinished, finished: finished)
    nodes[0].title = "Trigger"
    let edge = LoopEdge(from: nodes[0].id, to: nodes[1].id, kind: .spawn)
    // The trigger finishes by this, so there has to be one more.
    let extra = LoopNode(title: "Extra", state: .idle)
    let notes = LockIsolated<[String]>([])
    let store = GraphStore(
      graph: graph(nodes + [extra], [edge]),
      onAppendMemory: { id, note in if id == nodes[0].id { notes.withValue { $0.append(note) } } })
    await store.handle(.nodeCheckApproved(nodes[0].id))
    await store.handle(.nodeCheckApproved(nodes[0].id))

    let now = await store.graph
    #expect(now.nodes.count == nodes.count + 1)
    #expect(now.edges[id: edge.id]?.fireCount == 1)
    #expect(now.edges[id: edge.id]?.spawnRefusal?.isEmpty == false)
    #expect(notes.value.filter { $0.hasPrefix("did not start another Open1") }.count == 1)
    let saved = try JSONDecoder().decode(LoopGraph.self, from: JSONEncoder().encode(now))
    #expect(saved.edges[id: edge.id]?.spawnRefusal == now.edges[id: edge.id]?.spawnRefusal)
  }

  @Test func aSpawnThatWorksTakesTheWordBack() async throws {
    let trigger = LoopNode(title: "Trigger", state: .idle)
    let template = LoopNode(title: "Worker", checkDescription: "?")
    var edge = LoopEdge(
      from: trigger.id, to: template.id, kind: .spawn, cycleGuard: CycleGuard(maxIterations: 3),
      fireCount: 1)
    edge.spawnRefusal = "full"
    let store = GraphStore(graph: graph([trigger, template], [edge]))
    await store.handle(.nodeCheckApproved(trigger.id))
    #expect(await store.graph.nodes.count == 3)
    #expect(await store.graph.edges[id: edge.id]?.spawnRefusal == nil)
  }

  @Test func aSpawnIntoAnotherProjectComesFromALoop() async throws {
    let trigger = LoopNode(title: "Trigger", state: .idle)
    let template = LoopNode(title: "Worker", checkDescription: "?")
    let drafts = LockIsolated<[NodeDraft]>([])
    let store = GraphStore(
      graph: graph(
        [trigger, template],
        [
          LoopEdge(
            from: trigger.id, to: template.id, kind: .spawn, spawnTargetProjectPath: "/tmp/other")
        ]),
      onSpawnIntoProject: { _, draft in drafts.withValue { $0.append(draft) } })
    await store.handle(.nodeCheckApproved(trigger.id))
    #expect(drafts.value.map(\.createdBy) == [trigger.id])
  }

  @Test func anImportCountsOnlyWhatIsUnfinished() async throws {
    func bring(_ arriving: [LoopNode], into nodes: [LoopNode]) async -> Int {
      let store = GraphStore(graph: graph(nodes))
      await store.handle(
        .importNodes(
          GraphImportRequest(snapshot: graph(arriving), memoryByNodeID: [:], asChildOf: nil)))
      return await store.graph.nodes.count - nodes.count
    }
    #expect(await bring(loops(unfinished: 1, finished: 40), into: loops(unfinished: 99)) == 41)
    #expect(await bring(loops(unfinished: 2, finished: 40), into: loops(unfinished: 99)) == 0)
    #expect(await bring(loops(unfinished: 0, finished: 5), into: loops(unfinished: 120)) == 5)
  }
}
