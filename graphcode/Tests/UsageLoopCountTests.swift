import Dependencies
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// What `graphcoded` counts as a new loop.
@Suite
struct UsageLoopCountTests {
  private let created = LockIsolated<[CLISessionBackendKind]>([])

  private func store(_ graph: LoopGraph = LoopGraph(project: ProjectRef(path: "/p", name: "p")))
    -> GraphStore
  {
    GraphStore(
      graph: graph,
      onLoopsCreated: { [created] backends in created.withValue { $0 += backends } })
  }

  private func draft(_ backend: CLISessionBackendKind, type: LoopType = .turnBased) -> NodeDraft {
    NodeDraft(title: "Loop", loopType: type, firstInstruction: "Work", backend: backend)
  }

  @Test
  func aNewLoopCountsOnceForItsBackend() async {
    let store = store()
    let draft = draft(.codex)
    _ = await store.handle(.createNode(draft), v2PayloadLimit: 1 << 20)
    #expect(created.value == [.codex])
    // The same command again is refused, and what happens to the loop later is no new loop.
    _ = await store.handle(.createNode(draft))
    _ = await store.handle(.restartNode(draft.id))
    _ = await store.handle(.resumeSession(draft.id))
    _ = await store.handle(.stopNode(draft.id))
    #expect(created.value == [.codex])
  }

  @Test
  func loopsInsideACompositeCount() async {
    let store = store()
    var composite = draft(.claudeCode, type: .composite)
    var workers = LoopGraph(project: ProjectRef(path: "w", name: "w"))
    workers.nodes.append(LoopNode(title: "Worker", backend: .pi))
    composite.subGraph = workers
    _ = await store.handle(.createNode(composite))
    #expect(created.value == [.claudeCode, .pi])
    _ = await store.handle(
      .subGraphCommand(nodeID: composite.id, command: .createNode(draft(.openCode))))
    #expect(created.value == [.claudeCode, .pi, .openCode])
  }

  @Test
  func aSpawnedCopyCountsAndLoadingAGraphDoesNot() async {
    let source = LoopNode(title: "Source", backend: .claudeCode)
    let template = LoopNode(title: "Template", backend: .copilotCLI)
    var graph = LoopGraph(project: ProjectRef(path: "/p", name: "p"))
    graph.nodes = [source, template]
    graph.edges = [LoopEdge(from: source.id, to: template.id, spec: EdgeSpec(kind: .spawn))]
    let store = store(graph)
    #expect(created.value.isEmpty)
    _ = await store.handle(.nodeCheckApproved(source.id))
    #expect(created.value == [.copilotCLI])
  }

  @Test
  func anImportIsNotANewLoop() async {
    let store = store()
    var arriving = LoopGraph(project: ProjectRef(path: "/q", name: "q"))
    arriving.nodes.append(LoopNode(title: "Moved", backend: .codex))
    _ = await store.handle(
      .importNodes(GraphImportRequest(snapshot: arriving, memoryByNodeID: [:], asChildOf: nil)))
    #expect(await store.graph.nodes.count == 1)
    #expect(created.value.isEmpty)
  }

  @Test
  func theDaemonsRegistryWritesTheCountsAndOnlyThem() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("usage-registry-\(UUID().uuidString)")
    let directory = root.appendingPathComponent("support")
    let project = root.appendingPathComponent("secret-project").path
    for path in [directory.path, project] {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = ProjectRegistry(
      persistenceDirectory: directory, ensureSession: nil, terminateSession: nil,
      usageCounter: UsageCounter(directory: directory) { true })
    let secret = "secret-title"
    let connection = UUID()
    await registry.addConnection(id: connection, fileDescriptor: -1)
    await registry.handle(.openProject(path: project), connectionID: connection)
    await registry.handle(
      .graphCommand(
        projectPath: project,
        command: .createNode(
          NodeDraft(
            title: secret, loopType: .turnBased, firstInstruction: secret, backend: .antigravity))),
      connectionID: connection)
    registry.flushPersistence()
    let file = try String(contentsOf: UsageCounts.url(in: directory), encoding: .utf8)
    #expect(UsageCounts.load(from: directory)?.created == ["antigravity": 1])
    #expect(!file.contains("secret"))
  }
}
