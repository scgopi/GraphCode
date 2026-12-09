import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing
import UniformTypeIdentifiers

@testable import graphcode

/// Dragging a loop row onto a folder row, a loop row, or a canvas: what each drop
/// means (`LoopDropPlanner`), and the transfer that carries a loop between two folders.
@Suite
struct LoopDropPlannerTests {
  static let local = ProjectRef(path: "/tmp/drop-source", name: "source")
  static let other = ProjectRef(path: "/tmp/drop-target", name: "target")
  static let remote = ProjectRef(path: "ssh://build-box/home/me/widget", name: "widget")
  static let codespace = ProjectRef(
    path: "codespace://scgopi-widget-abc123/workspaces/widget", name: "widget")
  static let zipFolder = URL(fileURLWithPath: "/tmp/drop-zips", isDirectory: true)
  static let transferID = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!

  let lead = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
  let peer = LoopNode(title: "Peer", loopType: .goalBased, goal: GoalSpec(summary: "help"))
  let worker: LoopNode
  let grandchild: LoopNode
  let landing = LoopNode(title: "Landing", loopType: .goalBased, goal: GoalSpec(summary: "x"))

  init() {
    worker = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "work"))
    grandchild = LoopNode(
      title: "Grandchild", loopType: .goalBased, goal: GoalSpec(summary: "deep"),
      createdBy: worker.id)
  }

  var graphs: [String: LoopGraph] {
    let source = LoopGraph(
      project: Self.local, nodes: [lead, worker, grandchild, peer],
      edges: [LoopEdge(from: lead.id, to: worker.id, spec: EdgeSpec(kind: .handoff))])
    return [
      Self.local.path: source,
      Self.other.path: LoopGraph(project: Self.other, nodes: [landing]),
      Self.remote.path: LoopGraph(project: Self.remote, nodes: [landing]),
      Self.codespace.path: LoopGraph(project: Self.codespace),
      LoopGraphScope.globalPath: LoopGraph(scope: .global),
    ]
  }

  func plan(_ node: LoopNode, onto target: LoopDropTarget, move: Bool = false) -> LoopDropPlan {
    LoopDropPlanner.plan(
      LoopDragPayload(projectPath: Self.local.path, nodeID: node.id), onto: target, move: move,
      graphs: graphs, transferID: Self.transferID, zipFolder: Self.zipFolder)
  }

  func transfer(
    _ node: LoopNode, ids: [UUID], to path: String, parent: UUID?, move: Bool
  ) -> LoopDropPlan {
    .transfer(
      LoopTransfer(
        id: Self.transferID, sourcePath: Self.local.path, rootID: node.id, nodeIDs: ids,
        title: node.title, targetPath: path, parentID: parent, isMove: move,
        zipURL: Self.zipFolder.appendingPathComponent(Self.transferID.uuidString)
          .appendingPathComponent("\(node.title).zip")))
  }

  @Test
  func aLoopRowInTheSameFolderAdoptsTheDraggedLoop() {
    #expect(
      plan(peer, onto: .loop(lead.id, in: Self.local.path))
        == .reparent(peer.id, under: lead.id, in: Self.local.path))
    #expect(
      plan(peer, onto: .loop(lead.id, in: Self.local.path), move: true)
        == .reparent(peer.id, under: lead.id, in: Self.local.path))
  }

  @Test
  func aLoopCannotLandOnItselfOrUnderItsOwnDescendants() {
    #expect(plan(lead, onto: .loop(lead.id, in: Self.local.path)) == .refused(.ontoItself))
    #expect(plan(lead, onto: .loop(worker.id, in: Self.local.path)) == .refused(.ontoDescendant))
    // Custody (`createdBy`) is descent too, not only drawn edges.
    #expect(
      plan(lead, onto: .loop(grandchild.id, in: Self.local.path), move: true)
        == .refused(.ontoDescendant))
  }

  @Test
  func droppingOnTheCurrentParentChangesNothing() {
    #expect(plan(worker, onto: .loop(lead.id, in: Self.local.path)) == .refused(.alreadyThere))
    #expect(plan(lead, onto: .folder(Self.local.path), move: true) == .refused(.alreadyThere))
  }

  @Test
  func itsOwnFolderRowDuplicatesOnCopyAndLiftsToTheTopOnMove() {
    #expect(
      plan(peer, onto: .folder(Self.local.path))
        == transfer(peer, ids: [peer.id], to: Self.local.path, parent: nil, move: false))
    #expect(
      plan(worker, onto: .folder(Self.local.path), move: true)
        == .reparent(worker.id, under: nil, in: Self.local.path))
  }

  @Test
  func anotherFolderRowCopiesTheSubtreeToItsTopLevel() {
    #expect(
      plan(lead, onto: .folder(Self.other.path))
        == transfer(
          lead, ids: [lead.id, worker.id, grandchild.id], to: Self.other.path, parent: nil,
          move: false))
  }

  @Test
  func aPlainDragMovesAndOptionCopies() {
    #expect(LoopDropPlanner.movesDrop(optionHeld: false))
    #expect(!LoopDropPlanner.movesDrop(optionHeld: true))
  }

  @Test
  func movesAndCopiesBothReachARemoteOrCodespaceFolder() {
    #expect(
      plan(peer, onto: .folder(Self.remote.path), move: true)
        == transfer(peer, ids: [peer.id], to: Self.remote.path, parent: nil, move: true))
    #expect(
      plan(peer, onto: .folder(Self.codespace.path))
        == transfer(peer, ids: [peer.id], to: Self.codespace.path, parent: nil, move: false))
  }

  @Test
  func aLoopRowInAnotherFolderTakesTheCopyAsItsChild() {
    #expect(
      plan(worker, onto: .loop(landing.id, in: Self.remote.path))
        == transfer(
          worker, ids: [worker.id, grandchild.id], to: Self.remote.path, parent: landing.id,
          move: false))
    #expect(
      plan(worker, onto: .loop(landing.id, in: Self.other.path), move: true)
        == transfer(
          worker, ids: [worker.id, grandchild.id], to: Self.other.path, parent: landing.id,
          move: true))
  }

  @Test
  func theGraphAndVanishedLoopsRefuse() {
    #expect(plan(peer, onto: .folder(LoopGraphScope.globalPath)) == .refused(.globalGraph))
    #expect(plan(peer, onto: .loop(UUID(), in: Self.other.path)) == .refused(.missing))
    #expect(plan(peer, onto: .folder("/tmp/not-open")) == .refused(.missing))
    let ghost = LoopNode(title: "Ghost", loopType: .goalBased, goal: GoalSpec(summary: "?"))
    #expect(plan(ghost, onto: .folder(Self.other.path)) == .refused(.missing))
  }

  @Test
  func theHighlightMatchesThePlan() throws {
    let source = try #require(graphs[Self.local.path])
    let other = try #require(graphs[Self.other.path])
    let payload = LoopDragPayload(projectPath: Self.local.path, nodeID: lead.id)
    func highlight(_ target: LoopDropTarget, _ move: Bool, _ graph: LoopGraph)
      -> LoopDropHighlight
    {
      LoopDropPlanner.highlight(for: payload, onto: target, move: move, in: graph)
    }
    #expect(highlight(.folder(Self.other.path), false, other) == .copy)
    #expect(highlight(.loop(landing.id, in: Self.other.path), true, other) == .move)
    #expect(highlight(.loop(peer.id, in: Self.local.path), false, source) == .reparent)
    #expect(highlight(.loop(worker.id, in: Self.local.path), false, source) == .refused)
    #expect(highlight(.loop(lead.id, in: Self.local.path), true, source) == .refused)
    #expect(highlight(.folder(Self.local.path), false, source) == .copy)
    #expect(highlight(.loop(UUID(), in: Self.other.path), false, other) == .refused)
  }
}

/// A loop dropped on another folder: one transfer-tray job that exports from the source
/// and imports into the target. A move hands the landed ids to `moveImportSent`, which
/// deletes the source only once the imported loops are in the target's broadcast.
@Suite
@MainActor
struct LoopTransferTests {
  static let source = ProjectRef(path: "/tmp/drop-source", name: "source")
  static let target = ProjectRef(path: "/tmp/drop-target", name: "target")

  let lead = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
  let worker: LoopNode
  let landing = LoopNode(title: "Landing", loopType: .goalBased, goal: GoalSpec(summary: "x"))

  init() {
    worker = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "work"), createdBy: lead.id)
  }

  var targetGraph: LoopGraph { LoopGraph(project: Self.target, nodes: [landing]) }

  func makeStore(failImport: Bool = false) -> (TestStoreOf<AppFeature>, TransferCommands) {
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(graph: LoopGraph(project: Self.source, nodes: [lead, worker])))
    state.projects.append(ProjectFeature.State(graph: targetGraph))
    let commands = TransferCommands()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.terminalLayoutStore = TerminalLayoutStore(
        baseDirectory: FileManager.default.temporaryDirectory
          .appendingPathComponent("loop-drop-\(UUID().uuidString)", isDirectory: true))
      $0.orchestratorClient.send = { command in
        await commands.append(command)
        if failImport, case .graphCommand(_, .importNodes) = command {
          throw CancellationError()
        }
      }
    }
    store.exhaustivity = .off
    return (store, commands)
  }

  func drop(_ store: TestStoreOf<AppFeature>, onto target: LoopDropTarget, move: Bool) async {
    await store.send(
      .projects(
        .element(
          id: target.projectPath,
          action: .loopDropped(
            LoopDragPayload(projectPath: Self.source.path, nodeID: lead.id), onto: target,
            move: move))))
  }

  func importRequest(_ commands: TransferCommands) async -> GraphImportRequest? {
    for command in await commands.all {
      if case .graphCommand(Self.target.path, .importNodes(let request)) = command {
        return request
      }
    }
    return nil
  }

  @Test
  func aCopyRunsInTheTrayAndLandsUnderTheTargetLoop() async throws {
    let (store, commands) = makeStore()
    await drop(store, onto: .loop(landing.id, in: Self.target.path), move: false)
    await store.receive(\.transfers.start, timeout: .seconds(20))
    let job = try #require(store.state.transfers.transfers.first?.job)
    #expect(job.verb == .copy)
    #expect(job.subject == "Lead")
    #expect(job.destination == "“Landing”")
    #expect(job.landing == .init(projectPath: Self.target.path, parentID: landing.id))
    await store.receive(\.transfers.finished, timeout: .seconds(20))
    await store.finish(timeout: .seconds(20))

    let request = try #require(await importRequest(commands))
    #expect(request.asChildOf == landing.id)
    #expect(Set(request.snapshot.nodes.map(\.title)) == ["Lead", "Worker"])
    #expect(await commands.all.count == 1)
    #expect(store.state.transfers.transfers.first?.title == "Copying “Lead” into “Landing”")
  }

  @Test
  func aMoveDeletesTheSourceOnlyOnceTheImportedLoopsArrive() async throws {
    let (store, commands) = makeStore()
    await drop(store, onto: .folder(Self.target.path), move: true)
    await store.receive(\.transfers.finished, timeout: .seconds(20))
    await store.receive({
      guard case .projects(.element(Self.target.path, .rewire(.moveImportSent))) = $0 else {
        return false
      }
      return true
    })
    await store.finish(timeout: .seconds(20))
    #expect(store.state.transfers.transfers.first?.job.verb == .move)

    let request = try #require(await importRequest(commands))
    #expect(request.asChildOf == nil)
    #expect(await commands.all.count == 1, "nothing is deleted before the import arrives")

    var landed = targetGraph
    for node in request.snapshot.nodes { landed.nodes.append(node) }
    await store.send(.daemonEvent(.graphChanged(landed)))
    await store.finish(timeout: .seconds(20))

    let deletes = Array(await commands.all.dropFirst())
    #expect(deletes.count == 2)
    for id in [lead.id, worker.id] {
      #expect(
        deletes.contains(.graphCommand(projectPath: Self.source.path, command: .deleteNode(id))))
    }
  }

  @Test
  func aFailedImportKeepsTheSourceOfAMove() async {
    let (store, commands) = makeStore(failImport: true)
    await drop(store, onto: .folder(Self.target.path), move: true)
    await store.receive(\.transfers.finished, timeout: .seconds(20))
    await store.finish(timeout: .seconds(20))

    let sent = await commands.all
    #expect(sent.count == 1)
    #expect(!sent.contains { if case .graphCommand(_, .deleteNode) = $0 { true } else { false } })
    #expect(store.state.projects[id: Self.target.path]?.rewire.pendingMove == nil)
  }

  @Test
  func aRefusedDropDoesNothing() async {
    let (store, commands) = makeStore()
    await store.send(
      .projects(
        .element(
          id: Self.source.path,
          action: .loopDropped(
            LoopDragPayload(projectPath: Self.source.path, nodeID: lead.id),
            onto: .loop(worker.id, in: Self.source.path), move: true))))
    await store.finish()
    #expect(await commands.all.isEmpty)
    #expect(store.state.transfers.transfers.isEmpty)
  }

  @Test
  func aSameFolderDropAsksForAReparent() async {
    let (store, _) = makeStore()
    await store.send(
      .projects(
        .element(
          id: Self.target.path,
          action: .loopDropped(
            LoopDragPayload(projectPath: Self.source.path, nodeID: worker.id),
            onto: .loop(lead.id, in: Self.source.path), move: false))))
    await store.receive(\.projects[id: Self.source.path].reparentRequested)
    #expect(store.state.transfers.transfers.isEmpty)
  }
}

actor TransferCommands {
  private(set) var all: [DaemonCommand] = []
  func append(_ command: DaemonCommand) { all.append(command) }
}

/// Dragging a loop row out to Finder: the provider carries the in-app reference and a
/// zip that Finder's drop writes on demand.
@Suite
@MainActor
struct LoopDragProviderTests {
  @Test
  func theDragCarriesAReferenceAndAnExportZip() async throws {
    let project = ProjectRef(path: "/tmp/drag-out", name: "drag-out")
    let lead = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
    let worker = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "w"), createdBy: lead.id)
    let graph = LoopGraph(project: project, nodes: [lead, worker])

    let provider = LoopDragProvider.make(for: lead, in: graph)
    let payload = LoopDragPayload(projectPath: project.path, nodeID: lead.id)
    #expect(LoopDragSession.current == payload)
    #expect(provider.suggestedName == "Lead.zip")
    #expect(provider.hasItemConformingToTypeIdentifier(UTType.graphcodeLoop.identifier))

    let data: Data = try await withCheckedThrowingContinuation { continuation in
      _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.graphcodeLoop.identifier) {
        data, error in
        if let data {
          continuation.resume(returning: data)
        } else {
          continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
        }
      }
    }
    #expect(try JSONDecoder().decode(LoopDragPayload.self, from: data) == payload)

    let titles: Set<String> = try await withCheckedThrowingContinuation { continuation in
      _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.zip.identifier) { url, error in
        guard let url, let bundle = GraphExportBundle.readFromZip(at: url.path) else {
          continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile))
          return
        }
        continuation.resume(returning: Set(bundle.graphSnapshot.nodes.map(\.title)))
      }
    }
    #expect(titles == ["Lead", "Worker"])
  }
}
