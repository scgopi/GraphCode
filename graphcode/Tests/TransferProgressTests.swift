import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The steps the bundle pipeline reports to the tray, and the placeholder card a paste
/// leaves on the canvas until its loops arrive.
@MainActor
@Suite
struct TransferProgressTests {
  private static func scratch() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("transfer-progress-\(UUID().uuidString)", isDirectory: true)
  }

  private static func nodes(_ count: Int) -> [LoopNode] {
    (0..<count).map {
      LoopNode(title: "Loop \($0)", loopType: .goalBased, goal: GoalSpec(summary: "g"))
    }
  }

  // MARK: - Session fetch

  @Test
  func aLocalFetchCountsEveryLoopInOrder() async {
    let root = Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let steps = LockIsolated<[TransferStep]>([])

    _ = await ProjectPersistence.remoteAwareSessionArtifacts(
      for: Self.nodes(3), projectPath: root.path,
      progress: { step in steps.withValue { $0.append(step) } })

    #expect(
      steps.value == (0...3).map { TransferStep.fetchingSessions(done: $0, total: 3) })
  }

  @Test
  func aRemoteFetchCountsUpAsEachDialReturnsAndKeepsWhatCameBack() async {
    let remote = RemoteProjectLocation(user: "me", host: "box", port: nil, remotePath: "/srv/app")
    let nodes = Self.nodes(7)
    let carrying = Set(nodes.prefix(3).map(\.id))
    let steps = LockIsolated<[TransferStep]>([])
    let inFlight = LockIsolated(0)
    let peak = LockIsolated(0)

    let artifacts = await ProjectPersistence.remoteAwareSessionArtifacts(
      for: nodes, projectPath: remote.projectPath,
      progress: { step in steps.withValue { $0.append(step) } },
      fetchRemote: { node, location in
        #expect(location.host == "box")
        inFlight.withValue { $0 += 1 }
        peak.withValue { $0 = max($0, inFlight.value) }
        // Later loops return first, so completion order is not graph order.
        try? await Task.sleep(
          for: .milliseconds(5 * (7 - (nodes.firstIndex { $0.id == node.id } ?? 0))))
        inFlight.withValue { $0 -= 1 }
        guard carrying.contains(node.id) else { return nil }
        return SessionTransplant.Artifact(
          backend: .claudeCode, sessionID: "s", sourceWorkingDirectory: "/srv/app", files: [:])
      })

    #expect(
      steps.value == (0...7).map { TransferStep.fetchingSessions(done: $0, total: 7) })
    #expect(Set(artifacts.keys) == Set(carrying.map(\.uuidString)))
    #expect(peak.value <= ProjectPersistence.remoteSessionFetchConcurrency)
  }

  @Test
  func theExportBuilderReportsTheFetchWithoutChangingTheBundle() async throws {
    let root = Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = ProjectPersistence(baseDirectory: root)
    let project = ProjectRef(path: root.path, name: "local")
    let graph = LoopGraph(project: project, nodes: IdentifiedArray(uniqueElements: Self.nodes(2)))
    let steps = LockIsolated<[TransferStep]>([])

    let reported = try #require(
      try await persistence.createExportBundle(
        for: graph.nodes.map(\.id), from: graph, projectPath: project.path,
        progress: { step in steps.withValue { $0.append(step) } }))
    let plain = try #require(
      try await persistence.createExportBundle(
        for: graph.nodes.map(\.id), from: graph, projectPath: project.path))

    #expect(steps.value.last == .fetchingSessions(done: 2, total: 2))
    #expect(reported.graphSnapshot == plain.graphSnapshot)
  }

  @Test
  func anImportWithNoSessionsReportsAnEmptyInstallStep() async throws {
    let project = ProjectRef(path: Self.scratch().path, name: "local")
    let bundle = GraphExportBundle(
      manifest: ExportManifest(
        createdBy: nil,
        contents: ExportContents(
          nodeIDs: [], includesChildren: true, isFullGraph: true, sourceProject: project.path,
          includesMemory: false)),
      graphSnapshot: LoopGraph(
        project: project, nodes: IdentifiedArray(uniqueElements: Self.nodes(2))))
    let steps = LockIsolated<[TransferStep]>([])

    let prepared = try #require(
      await bundle.preparedImportRequest(
        projectPath: project.path, progress: { step in steps.withValue { $0.append(step) } }))

    #expect(steps.value == [.installingSessions(done: 0, total: 0)])
    #expect(prepared.request.snapshot.nodes.count == 2)
  }

  // MARK: - The import job

  @Test
  func aFileThatIsNotABundleFailsWithAReason() async throws {
    let root = Self.scratch()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let junk = root.appendingPathComponent("junk.zip")
    try Data("not a zip".utf8).write(to: junk)
    let work = ProjectFeature.importWork(
      chosen: junk, projectPath: root.path, place: "app", parentID: nil, compositeID: nil,
      client: OrchestratorClient(connect: { AsyncStream { $0.finish() } }, send: { _ in }))

    await #expect(throws: TransferFailure.notABundle) { try await work { _ in } }
  }

  @Test
  func anImportSendsTheReidentifiedLoopsAndReportsThem() async throws {
    let root = Self.scratch()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = ProjectRef(path: root.path, name: "app")
    let graph = LoopGraph(project: project, nodes: IdentifiedArray(uniqueElements: Self.nodes(2)))
    let bundle = try #require(
      try await ProjectPersistence(baseDirectory: root).createExportBundle(
        for: graph.nodes.map(\.id), from: graph, projectPath: project.path))
    let zip = root.appendingPathComponent("b.zip")
    #expect(bundle.writeToZip(at: zip.path) != nil)
    let sent = LockIsolated<[DaemonCommand]>([])
    let events = LockIsolated<[TransferEvent]>([])
    let work = ProjectFeature.importWork(
      chosen: zip, projectPath: project.path, place: "app", parentID: nil, compositeID: nil,
      client: OrchestratorClient(
        connect: { AsyncStream { $0.finish() } },
        send: { command in sent.withValue { $0.append(command) } }))

    let outcome = try await work { event in events.withValue { $0.append(event) } }

    #expect(
      events.value == [
        .step(.unpacking), .counted(loops: 2), .step(.installingSessions(done: 0, total: 0)),
        .step(.importing),
      ])
    guard case .landed(let landed) = outcome,
      case .graphCommand(_, .importNodes(let request)) = sent.value.first
    else {
      Issue.record("expected a landed import, got \(outcome) after \(sent.value)")
      return
    }
    #expect(landed.projectPath == project.path)
    #expect(landed.nodeIDs == request.snapshot.nodes.map(\.id))
    #expect(Set(landed.nodeIDs).isDisjoint(with: graph.nodes.map(\.id)))
    #expect(landed.sourceProject == project.path)
    #expect(Set(landed.sourceNodeIDs) == Set(graph.nodes.map(\.id)))
  }

  // MARK: - The placeholder card

  @Test
  func aPlaceholderStaysUntilTheDaemonBroadcastsItsLoops() async {
    let clock = TestClock()
    let project = ProjectRef(path: "/srv/app", name: "app")
    let graph = LoopGraph(project: project, nodes: IdentifiedArray(uniqueElements: Self.nodes(1)))
    let store = TestStore(initialState: ProjectFeature.State(graph: graph)) {
      ProjectFeature()
    } withDependencies: {
      $0.continuousClock = clock
    }
    store.exhaustivity = .off
    let transferID = UUID()
    let arriving = Self.nodes(2)

    await store.send(
      .transfer(
        .landingBegan(
          transferID: transferID,
          .init(projectPath: project.path, parentID: nil, compositeID: nil))))
    #expect(store.state.transferLandings[id: transferID] != nil)

    await store.send(
      .transfer(.landingEnded(transferID: transferID, nodeIDs: arriving.map(\.id))))
    #expect(store.state.transferLandings[id: transferID]?.awaitedNodeIDs == arriving.map(\.id))

    var delivered = graph
    for node in arriving { delivered.nodes.append(node) }
    await store.send(.daemonEvent(.graphChanged(delivered)))
    #expect(store.state.transferLandings.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aFailedPasteTakesItsPlaceholderAwayAtOnce() async {
    let project = ProjectRef(path: "/srv/app", name: "app")
    let store = TestStore(
      initialState: ProjectFeature.State(graph: LoopGraph(project: project))
    ) { ProjectFeature() }
    let transferID = UUID()

    await store.send(
      .transfer(
        .landingBegan(
          transferID: transferID,
          .init(projectPath: project.path, parentID: nil, compositeID: nil)))
    ) {
      $0.transferLandings = [TransferLandingState(id: transferID)]
    }
    await store.send(.transfer(.landingEnded(transferID: transferID, nodeIDs: nil))) {
      $0.transferLandings = []
    }
  }

  @Test
  func aPlaceholderSitsBelowItsParentsChildrenOrBelowEverything() {
    let parent = LoopNode(title: "Lead", loopType: .goalBased, goal: GoalSpec(summary: "g"))
    let child = LoopNode(
      title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "g"), createdBy: parent.id)
    let loose = LoopNode(title: "Loose", loopType: .goalBased, goal: GoalSpec(summary: "g"))
    let graph = LoopGraph(
      project: ProjectRef(path: "/srv/app", name: "app"), nodes: [parent, child, loose])
    let positions: [UUID: CGPoint] = [
      parent.id: CGPoint(x: 100, y: 100),
      child.id: CGPoint(x: 400, y: 100),
      loose.id: CGPoint(x: 100, y: 500),
    ]
    let row = LaneLayout.Metrics.rowHeight

    #expect(
      ProjectFeature.landingCentre(
        under: parent.id, in: graph, positions: positions, stackedBelow: 0)
        == CGPoint(x: 400, y: 100 + row))
    #expect(
      ProjectFeature.landingCentre(
        under: child.id, in: graph, positions: positions, stackedBelow: 0)
        == CGPoint(x: 400 + LaneLayout.Metrics.depthWidth, y: 100))
    #expect(
      ProjectFeature.landingCentre(under: nil, in: graph, positions: positions, stackedBelow: 1)
        == CGPoint(x: LaneLayout.Metrics.origin.x, y: 500 + 2 * row))
  }
}
