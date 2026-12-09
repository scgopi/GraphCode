import AppKit
import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

private func loop(_ title: String, createdBy: UUID? = nil) -> LoopNode {
  LoopNode(
    title: title, loopType: .goalBased, goal: GoalSpec(summary: title), createdBy: createdBy)
}

/// Moving a loop under a different parent re-wires its parent edge — `LoopGraph+Rewire`.
@Suite
struct EdgeRewireGraphTests {
  @Test
  func aRewiredEdgeKeepsItsIdSpecAndFireCount() throws {
    let (lead, other, worker) = (loop("Lead"), loop("Other"), loop("Worker"))
    let spec = EdgeSpec(kind: .message, condition: .onSuccess)
    let edge = LoopEdge(from: lead.id, to: worker.id, spec: spec, fireCount: 1)
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [lead, other, worker], edges: [edge])

    #expect(graph.rewireEdge(edge.id, expectedFrom: lead.id, newFrom: other.id) == nil)

    let moved = try #require(graph.edges[id: edge.id])
    #expect(moved.from == other.id)
    #expect(moved.to == worker.id)
    #expect(moved.spec == spec)
    #expect(moved.fireCount == 1)
    #expect(graph.edges.count == 1)
  }

  @Test
  func aLoopCannotBeItsOwnParent() {
    let (lead, worker) = (loop("Lead"), loop("Worker"))
    let edge = LoopEdge(from: lead.id, to: worker.id)
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [lead, worker], edges: [edge])
    #expect(graph.rewireEdge(edge.id, newFrom: worker.id) == .selfParent)
    #expect(graph.edges[id: edge.id]?.from == lead.id)
  }

  @Test
  func aLoopCannotMoveUnderItsOwnDescendant() {
    // Lead → Worker → Helper, and Helper's custody child Scout.
    let (lead, worker, helper) = (loop("Lead"), loop("Worker"), loop("Helper"))
    let scout = loop("Scout", createdBy: helper.id)
    let parentEdge = LoopEdge(from: lead.id, to: worker.id)
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [lead, worker, helper, scout],
      edges: [parentEdge, LoopEdge(from: worker.id, to: helper.id)])

    #expect(graph.subtree(of: worker.id) == [worker.id, helper.id, scout.id])
    #expect(graph.rewireEdge(parentEdge.id, newFrom: helper.id) == .cycle)
    #expect(graph.rewireEdge(parentEdge.id, newFrom: scout.id) == .cycle)
    #expect(graph.reparentRefusal(of: worker.id, under: scout.id) == .cycle)
    #expect(graph.edges[id: parentEdge.id]?.from == lead.id)
  }

  @Test
  func aGuardedBackEdgeMayCloseACycle() {
    // Plan → Build → Review, and Review's guarded retry back to Plan.
    let (plan, build, review) = (loop("Plan"), loop("Build"), loop("Review"))
    let retry = LoopEdge(
      from: review.id, to: plan.id, spec: EdgeSpec(cycleGuard: CycleGuard(maxIterations: 3)))
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [plan, build, review],
      edges: [
        LoopEdge(from: plan.id, to: build.id), LoopEdge(from: build.id, to: review.id), retry,
      ])
    #expect(graph.rewireEdge(retry.id, newFrom: build.id) == nil)
    #expect(graph.edges[id: retry.id]?.from == build.id)
  }

  @Test
  func aStaleOrDuplicateMoveIsRefused() {
    let (lead, other, worker) = (loop("Lead"), loop("Other"), loop("Worker"))
    let edge = LoopEdge(from: lead.id, to: worker.id)
    let existing = LoopEdge(from: other.id, to: worker.id)
    var graph = LoopGraph(
      project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [lead, other, worker],
      edges: [edge, existing])
    #expect(graph.rewireEdge(edge.id, expectedFrom: other.id, newFrom: other.id) == .edgeChanged)
    #expect(graph.rewireEdge(edge.id, newFrom: other.id) == .duplicate(.handoff))
    #expect(graph.rewireEdge(UUID(), newFrom: other.id) == .noSuchEdge)
  }
}

/// `GraphCommand.retargetEdge` against a real `GraphStore`.
@Suite
struct EdgeRewireStoreTests {
  private func store(titles: [String]) async -> (GraphStore, [LoopNode]) {
    let store = GraphStore()
    for title in titles {
      await store.handle(
        .createNode(
          NodeDraft(
            title: title, loopType: .turnBased, checkDescription: "?",
            firstInstruction: "Work")))
    }
    return (store, Array(await store.graph.nodes))
  }

  @Test
  func retargetingMovesTheEdgeAndKeepsTheTargetWaiting() async throws {
    let (store, nodes) = await store(titles: ["Lead", "Other", "Worker"])
    await store.handle(.createEdge(from: nodes[0].id, to: nodes[2].id, spec: EdgeSpec()))
    let edge = try #require(await store.graph.edges.first)
    #expect(await store.graph.nodes[id: nodes[2].id]?.state == .blocked)

    let result = await store.handle(
      .retargetEdge(id: edge.id, expectedFrom: nodes[0].id, newFrom: nodes[1].id))

    guard case .applied(let graph) = result else {
      return #expect(Bool(false), "expected the move to apply, got \(result)")
    }
    #expect(graph.edges.count == 1)
    #expect(graph.edges[id: edge.id]?.from == nodes[1].id)
    #expect(graph.edges[id: edge.id]?.to == nodes[2].id)
    // The new parent hasn't finished either, so the worker still waits — on it now.
    #expect(graph.nodes[id: nodes[2].id]?.state == .blocked)
  }

  @Test
  func retargetingIntoTheOwnSubtreeIsRejectedAndChangesNothing() async throws {
    let (store, nodes) = await store(titles: ["Lead", "Worker", "Helper"])
    await store.handle(.createEdge(from: nodes[0].id, to: nodes[1].id, spec: EdgeSpec()))
    await store.handle(.createEdge(from: nodes[1].id, to: nodes[2].id, spec: EdgeSpec()))
    let before = await store.graph
    let edge = try #require(before.edges.first { $0.to == nodes[1].id })

    let cycle = await store.handle(
      .retargetEdge(id: edge.id, expectedFrom: nodes[0].id, newFrom: nodes[2].id))
    let selfParent = await store.handle(
      .retargetEdge(id: edge.id, expectedFrom: nodes[0].id, newFrom: nodes[1].id))

    guard case .rejected(let message, _) = cycle, case .rejected = selfParent else {
      return #expect(Bool(false), "expected both moves refused, got \(cycle), \(selfParent)")
    }
    #expect(message == EdgeRewireRefusal.cycle.message)
    #expect(await store.graph.edges == before.edges)
  }

  @Test
  func retargetEdgeRoundTripsOnTheWire() throws {
    let command = DaemonCommand.graphCommand(
      projectPath: "/tmp/p",
      command: .subGraphCommand(
        nodeID: UUID(), command: .retargetEdge(id: UUID(), expectedFrom: UUID(), newFrom: UUID())))
    let data = try JSONEncoder().encode(command)
    #expect(try JSONDecoder().decode(DaemonCommand.self, from: data) == command)
  }
}

private actor CommandLog {
  var commands: [DaemonCommand] = []
  var cleared: [NodeClipboard.CutMarker] = []
  func append(_ command: DaemonCommand) { commands.append(command) }
  func clear(_ cut: NodeClipboard.CutMarker) { cleared.append(cut) }
}

/// The canvas half: edge drops, Cut Loop, cut-aware paste and cross-folder moves.
@Suite
@MainActor
struct EdgeRewireFeatureTests {
  private static let project = ProjectRef(path: "/tmp/edge-rewire", name: "edge-rewire")
  private let lead = loop("Lead")
  private let other = loop("Other")
  private let worker = loop("Worker")
  private let helper = loop("Helper")
  private let parentEdge: LoopEdge
  private let graph: LoopGraph

  init() {
    parentEdge = LoopEdge(from: lead.id, to: worker.id, spec: EdgeSpec(kind: .handoff))
    graph = LoopGraph(
      project: Self.project, nodes: [lead, other, worker, helper],
      edges: [parentEdge, LoopEdge(from: worker.id, to: helper.id)])
  }

  private func store(
    _ log: CommandLog, marker: NodeClipboard.CutMarker? = nil
  ) -> TestStoreOf<ProjectFeature> {
    let store = TestStore(initialState: ProjectFeature.State(graph: graph)) {
      ProjectFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { await log.append($0) }
      $0.nodeClipboard = NodeClipboardClient(
        cutMarker: { marker }, clearCut: { await log.clear($0) })
    }
    store.exhaustivity = .off
    return store
  }

  private func command(_ command: GraphCommand) -> DaemonCommand {
    .graphCommand(projectPath: Self.project.path, command: command)
  }

  @Test
  func droppingAnArrowheadOnACardRewiresTheEdge() async {
    let log = CommandLog()
    let store = store(log)
    await store.send(.rewire(.edgeDropped(edgeID: parentEdge.id, onto: other.id)))
    await store.finish()
    #expect(
      await log.commands == [
        command(.retargetEdge(id: parentEdge.id, expectedFrom: lead.id, newFrom: other.id))
      ])
    #expect(store.state.rewire.notice == nil)
  }

  @Test
  func droppingIntoTheOwnSubtreeIsRefusedOutLoud() async {
    let log = CommandLog()
    let store = store(log)
    await store.send(.rewire(.edgeDropped(edgeID: parentEdge.id, onto: helper.id)))
    await store.finish()
    #expect(await log.commands.isEmpty)
    #expect(store.state.rewire.notice?.isRefusal == true)
    #expect(store.state.rewire.notice?.text.contains("“Helper” is inside “Worker”") == true)
  }

  @Test
  func reparentRequestedMovesALoopOrGivesARootOne() async {
    let log = CommandLog()
    let store = store(log)
    await store.send(.reparentRequested(nodeID: worker.id, newParent: other.id))
    await store.send(.reparentRequested(nodeID: lead.id, newParent: other.id))
    await store.send(.reparentRequested(nodeID: helper.id, newParent: nil))
    await store.send(.reparentRequested(nodeID: worker.id, newParent: worker.id))
    await store.finish()
    #expect(
      await log.commands == [
        command(.retargetEdge(id: parentEdge.id, expectedFrom: lead.id, newFrom: other.id)),
        command(.createEdge(from: other.id, to: lead.id, spec: EdgeSpec())),
        command(.deleteEdge(graph.parentEdge(of: helper.id)?.id ?? UUID())),
      ])
    #expect(store.state.rewire.notice?.text == "A loop can’t be its own parent.")
  }

  @Test
  func cutMarksTheSubtreeAndCancelBringsItBack() async {
    let log = CommandLog()
    let store = store(log)
    let marker = NodeClipboard.CutMarker(projectPath: Self.project.path, nodeID: worker.id)

    await store.send(.rewire(.cutEdgeRequested(parentEdge.id)))
    #expect(store.state.rewire.cut?.nodeID == worker.id)
    #expect(store.state.rewire.cut?.edgeID == parentEdge.id)
    #expect(store.state.rewire.cut?.subtree == [worker.id, helper.id])
    // The bundle goes to the clipboard as a tray transfer, like Copy Loop.
    await store.receive(\.transfer)
    await store.finish()

    await store.send(.rewire(.cancelCutTapped))
    await store.finish()
    #expect(store.state.rewire.cut == nil)
    #expect(await log.cleared == [marker])
    // Cutting changed nothing in the daemon, so cancelling has nothing to restore there.
    #expect(await log.commands.isEmpty)
  }

  @Test
  func cuttingACardPicksItsParentEdge() async {
    let store = store(CommandLog())
    await store.send(.rewire(.cutNodeRequested(worker.id)))
    #expect(store.state.rewire.cut?.edgeID == parentEdge.id)
    await store.send(.rewire(.cutNodeRequested(lead.id)))
    #expect(store.state.rewire.cut?.edgeID == nil)
    #expect(store.state.rewire.cut?.subtree == [lead.id, worker.id, helper.id])
  }

  @Test
  func pastingASameFolderCutRewiresWithoutImporting() async {
    let log = CommandLog()
    let marker = NodeClipboard.CutMarker(projectPath: Self.project.path, nodeID: worker.id)
    let store = store(log, marker: marker)
    await store.send(.rewire(.cutNodeRequested(worker.id)))

    await store.send(.pasteLoopsRequested(asChildOf: other.id))
    await store.receive(\.rewire)
    await store.finish()

    #expect(
      await log.commands == [
        command(.retargetEdge(id: parentEdge.id, expectedFrom: lead.id, newFrom: other.id))
      ])
    #expect(store.state.rewire.cut == nil)
    #expect(await log.cleared == [marker])
  }

  @Test
  func pastingACutIntoItsOwnSubtreeIsRefusedAndKeepsTheCut() async {
    let log = CommandLog()
    let marker = NodeClipboard.CutMarker(projectPath: Self.project.path, nodeID: worker.id)
    let store = store(log, marker: marker)
    await store.send(.rewire(.cutNodeRequested(worker.id)))

    await store.send(
      .rewire(.pasteResolved(asChildOf: helper.id, folderLevel: false, cut: marker)))
    await store.finish()

    #expect(await log.commands.isEmpty)
    #expect(store.state.rewire.cut?.nodeID == worker.id)
    #expect(store.state.rewire.notice?.isRefusal == true)
  }

  @Test
  func pastingACutOnTheBackgroundDetachesIt() async {
    let log = CommandLog()
    let marker = NodeClipboard.CutMarker(projectPath: Self.project.path, nodeID: worker.id)
    let store = store(log, marker: marker)
    await store.send(.rewire(.pasteResolved(asChildOf: nil, folderLevel: false, cut: marker)))
    await store.finish()
    #expect(await log.commands == [command(.deleteEdge(parentEdge.id))])
  }

  @Test
  func aCrossFolderMoveDeletesTheSourceOnlyOnceTheImportLands() async {
    let log = CommandLog()
    let store = store(log)
    let imported = loop("Worker")
    let plan = ProjectFeature.MovePlan(
      sourcePath: "/tmp/elsewhere", sourceNodeIDs: [UUID(), UUID()],
      importedNodeIDs: [imported.id])

    await store.send(.rewire(.moveImportSent(plan)))
    await store.finish()
    #expect(await log.commands.isEmpty)
    #expect(store.state.rewire.pendingMove == plan)

    // An unrelated broadcast — the import hasn't arrived — still deletes nothing.
    await store.send(.daemonEvent(.graphChanged(graph)))
    await store.finish()
    #expect(await log.commands.isEmpty)

    var landed = graph
    landed.nodes.append(imported)
    await store.send(.daemonEvent(.graphChanged(landed)))
    await store.finish()

    #expect(
      await log.commands
        == plan.sourceNodeIDs.map {
          .graphCommand(projectPath: "/tmp/elsewhere", command: .deleteNode($0))
        })
    #expect(store.state.rewire.pendingMove == nil)
    #expect(store.state.rewire.notice?.text == "Moved 1 loop from elsewhere.")
  }

  @Test
  func aCutLoopDeletedElsewhereClearsTheCut() async {
    let store = store(CommandLog())
    await store.send(.rewire(.cutNodeRequested(worker.id)))
    var gone = graph
    gone.nodes.remove(id: worker.id)
    await store.send(.daemonEvent(.graphChanged(gone)))
    #expect(store.state.rewire.cut == nil)
  }
}

/// The cut marker rides beside the clipboard zip without hiding it from a plain paste.
@Suite
@MainActor
struct CutMarkerPasteboardTests {
  @Test
  func aCutCarriesItsMarkerAndStillPastesAsAZip() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("cut-marker-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let zip = try #require(NodeClipboard.freshZipURL(named: "Worker", under: root))
    try Data("zip".utf8).write(to: zip)
    let board = NSPasteboard(name: NSPasteboard.Name("graphcode.test.\(UUID().uuidString)"))
    let cut = NodeClipboard.CutMarker(projectPath: "/tmp/source", nodeID: UUID())

    #expect(NodeClipboard.place(zip, cut: cut, on: board))
    #expect(NodeClipboard.bundleURL(on: board)?.lastPathComponent == "Worker.zip")
    #expect(NodeClipboard.cutMarker(on: board) == cut)

    NodeClipboard.clearCut(
      NodeClipboard.CutMarker(projectPath: "/tmp/x", nodeID: UUID()), on: board)
    #expect(NodeClipboard.cutMarker(on: board) == cut)
    NodeClipboard.clearCut(cut, on: board)
    #expect(NodeClipboard.bundleURL(on: board) == nil)

    #expect(NodeClipboard.place(zip, on: board))
    #expect(NodeClipboard.cutMarker(on: board) == nil)
  }
}

/// A cut pasted into another folder rides the transfer tray as a move.
@Suite
@MainActor
struct CutMoveThroughTheTrayTests {
  @Test
  func aCutIsCopiedOutAndMovedIn() {
    let cut = NodeClipboard.CutMarker(projectPath: "/tmp/a", nodeID: UUID())
    #expect(ProjectFeature.BundleDestination.cut(cut).verb == .copy)
    #expect(ProjectFeature.BundleSource.cut(cut).verb == .move)
    #expect(ProjectFeature.BundleSource.cut(cut).cut == cut)
    #expect(ProjectFeature.BundleSource.clipboard.cut == nil)
  }

  @Test
  func aLandedMoveAsksTheTargetToDeleteTheSource() async {
    let target = ProjectRef(path: "/tmp/move-target", name: "move-target")
    let landed = TransferLanded(
      projectPath: target.path, nodeIDs: [UUID()], sourceProject: "/tmp/move-source",
      sourceNodeIDs: [UUID()])
    let move = TransferTrayFeature.Transfer(
      job: TransferJob(verb: .move, subject: "Worker") { _ in .landed(landed) })
    let paste = TransferTrayFeature.Transfer(
      job: TransferJob(verb: .paste, subject: "Worker") { _ in .landed(landed) })
    var state = AppFeature.State()
    state.projects.append(ProjectFeature.State(graph: LoopGraph(project: target)))
    state.transfers.transfers = [move, paste]
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.orchestratorClient.send = { _ in }
    }
    store.exhaustivity = .off

    // A plain paste landing deletes nothing anywhere.
    await store.send(.transfers(.finished(id: paste.id, .success(.landed(landed)))))
    await store.skipReceivedActions()
    #expect(store.state.projects[id: target.path]?.rewire.pendingMove == nil)

    await store.send(.transfers(.finished(id: move.id, .success(.landed(landed)))))
    await store.receive(
      \.projects[id: target.path].rewire.moveImportSent,
      ProjectFeature.MovePlan(
        sourcePath: "/tmp/move-source", sourceNodeIDs: landed.sourceNodeIDs,
        importedNodeIDs: landed.nodeIDs))
    #expect(store.state.projects[id: target.path]?.rewire.pendingMove != nil)
  }
}
