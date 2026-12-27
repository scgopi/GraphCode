import Foundation
import IdentifiedCollections

extension ProjectPersistence {
  /// Collects the named loops — and, by default, everything descended from them —
  /// into a shareable bundle: the graph slice plus each loop's memory log.
  ///
  /// Descendants come from two relationships, because the graph records "child" two
  /// ways: edges drawn out of the node (hand-offs, spawns), and `createdBy` custody —
  /// a loop a session created through the CLI has a custodian even when no edge was
  /// ever drawn. Following only edges exported a coordinator without the workers it
  /// fanned out.
  ///
  /// Import is *not* the mirror of this call: the daemon owns the live graph, so a
  /// bundle goes back in through `GraphCommand.importNodes`, never by writing the
  /// graph file from a client.
  ///
  /// Sessions are read off this Mac's disk — right for a local project. A remote
  /// project's sessions are on its host, and this call would leave them behind; the
  /// `async` twin below fetches them over the ssh dial.
  public func createExportBundle(
    for nodeIDs: [UUID],
    from graph: LoopGraph,
    projectPath: String,
    includeChildren: Bool = true,
    includeMemory: Bool = true,
    createdBy: String? = nil
  ) -> GraphExportBundle? {
    guard let slice = slice(of: graph, for: nodeIDs, includeChildren: includeChildren)
    else { return nil }
    return bundle(
      slice, projectPath: projectPath, includeMemory: includeMemory, createdBy: createdBy,
      sessions: Self.sessionArtifacts(for: slice.nodes, projectPath: projectPath))
  }

  /// The same bundle, with sessions collected wherever the project actually lives: a
  /// remote project's are fetched from its host (`SessionTransplant.exportRemoteArtifact`),
  /// a local project's are read off this disk exactly as the synchronous call does. The
  /// app and the CLI export through this one so an ssh:// or codespace:// export carries
  /// its conversations (issue #333).
  ///
  /// Throws only for a project a host's own daemon runs, when its loops' memory cannot be
  /// read there (`HostedTransfer`).
  public func createExportBundle(
    for nodeIDs: [UUID],
    from graph: LoopGraph,
    projectPath: String,
    includeChildren: Bool = true,
    includeMemory: Bool = true,
    createdBy: String? = nil
  ) async throws -> GraphExportBundle? {
    try await createExportBundle(
      for: nodeIDs, from: graph, projectPath: projectPath, includeChildren: includeChildren,
      includeMemory: includeMemory, createdBy: createdBy, progress: { _ in })
  }

  /// The `async` export, reporting `fetchingSessions` per loop as it goes. A separate
  /// overload rather than a defaulted parameter, so no existing call resolves to a
  /// different twin.
  public func createExportBundle(
    for nodeIDs: [UUID],
    from graph: LoopGraph,
    projectPath: String,
    includeChildren: Bool = true,
    includeMemory: Bool = true,
    createdBy: String? = nil,
    progress: @escaping TransferProgress,
    list: DelegatedProjects = DelegatedProjects(),
    runner: any ProcessRunner = FoundationProcessRunner()
  ) async throws -> GraphExportBundle? {
    guard let slice = slice(of: graph, for: nodeIDs, includeChildren: includeChildren)
    else { return nil }
    let memory =
      includeMemory
      ? try await hostedMemory(
        for: slice.nodes, projectPath: projectPath, list: list, runner: runner) : nil
    let sessions = await Self.remoteAwareSessionArtifacts(
      for: slice.nodes, projectPath: projectPath, progress: progress)
    return bundle(
      slice, projectPath: projectPath, includeMemory: includeMemory, createdBy: createdBy,
      sessions: sessions, hostedMemory: memory)
  }

  /// Exports an entire graph as a shareable bundle. Sessions come off this disk, as in
  /// `createExportBundle`; the `async` twin reaches a remote project's host.
  public func createFullGraphExportBundle(
    for graph: LoopGraph,
    projectPath: String,
    createdBy: String? = nil
  ) -> GraphExportBundle {
    bundle(
      Slice(graph: graph, nodes: Array(graph.nodes), isFullGraph: true, includesChildren: true),
      projectPath: projectPath, includeMemory: true, createdBy: createdBy,
      sessions: Self.sessionArtifacts(for: graph.nodes, projectPath: projectPath))
  }

  /// The whole graph with sessions collected from wherever the project lives — see the
  /// `async` `createExportBundle`.
  public func createFullGraphExportBundle(
    for graph: LoopGraph,
    projectPath: String,
    createdBy: String? = nil
  ) async throws -> GraphExportBundle {
    try await createFullGraphExportBundle(
      for: graph, projectPath: projectPath, createdBy: createdBy, progress: { _ in })
  }

  /// The whole-graph export, reporting progress as `createExportBundle(…progress:)` does.
  public func createFullGraphExportBundle(
    for graph: LoopGraph,
    projectPath: String,
    createdBy: String? = nil,
    progress: @escaping TransferProgress,
    list: DelegatedProjects = DelegatedProjects(),
    runner: any ProcessRunner = FoundationProcessRunner()
  ) async throws -> GraphExportBundle {
    let memory = try await hostedMemory(
      for: graph.nodes, projectPath: projectPath, list: list, runner: runner)
    let sessions = await Self.remoteAwareSessionArtifacts(
      for: graph.nodes, projectPath: projectPath, progress: progress)
    return bundle(
      Slice(graph: graph, nodes: Array(graph.nodes), isFullGraph: true, includesChildren: true),
      projectPath: projectPath, includeMemory: true, createdBy: createdBy, sessions: sessions,
      hostedMemory: memory)
  }

  /// The loops' memory from the machine whose daemon runs the project, or `nil` when that is
  /// this one.
  private func hostedMemory(
    for nodes: some Sequence<LoopNode>, projectPath: String, list: DelegatedProjects,
    runner: any ProcessRunner
  ) async throws -> [String: [String]]? {
    guard let project = try HostedTransfer.owner(ofProjectPath: projectPath, list: list)
    else { return nil }
    return try await HostedTransfer.memory(for: nodes.map(\.id), of: project, runner: runner)
  }

  /// Each exported loop's backend conversation, where one exists and the backend can
  /// carry it — see `SessionTransplant`. Local disk only.
  static func sessionArtifacts(
    for nodes: some Sequence<LoopNode>, projectPath: String
  ) -> [String: SessionTransplant.Artifact] {
    var artifacts: [String: SessionTransplant.Artifact] = [:]
    for node in nodes {
      if let artifact = SessionTransplant.exportArtifact(forNode: node, projectPath: projectPath) {
        artifacts[node.id.uuidString] = artifact
      }
    }
    return artifacts
  }

  /// How many remote fetches run at once. Each is its own dial — multiplexed over one
  /// connection for a plain host, a fresh `gh` tunnel per loop for a Codespace — plus
  /// a `tar` and a watchdog; a thirty-loop Codespace graph fetched all at once would be
  /// thirty tunnels racing to start a stopped codespace. Four keeps the export quick on
  /// a live host without turning it into that.
  static let remoteSessionFetchConcurrency = 4

  /// `sessionArtifacts` for a project on any host. A remote project's loops are fetched
  /// `remoteSessionFetchConcurrency` at a time — the next dial starts as one finishes —
  /// and a loop whose fetch comes back empty is simply exported without a session: the
  /// export never fails on one.
  static func remoteAwareSessionArtifacts(
    for nodes: some Sequence<LoopNode>, projectPath: String,
    progress: @escaping TransferProgress = { _ in }
  ) async -> [String: SessionTransplant.Artifact] {
    await remoteAwareSessionArtifacts(
      for: nodes, projectPath: projectPath, progress: progress,
      fetchRemote: { await SessionTransplant.exportRemoteArtifact(forNode: $0, at: $1) })
  }

  /// The same walk with the remote fetch injected, so a test can stand in for the host.
  /// Progress reports `done: 0` before any fetch and then once per loop as its fetch
  /// returns, empty or not; cancellation stops new dials from starting.
  static func remoteAwareSessionArtifacts(
    for nodes: some Sequence<LoopNode>, projectPath: String,
    progress: @escaping TransferProgress,
    fetchRemote:
      @escaping @Sendable (LoopNode, RemoteProjectLocation) async ->
      SessionTransplant.Artifact?
  ) async -> [String: SessionTransplant.Artifact] {
    let nodes = Array(nodes)
    let total = nodes.count
    progress(.fetchingSessions(done: 0, total: total))
    guard let remote = RemoteProjectLocation.parse(projectPath: projectPath) else {
      var artifacts: [String: SessionTransplant.Artifact] = [:]
      for (index, node) in nodes.enumerated() {
        if Task.isCancelled { break }
        if let artifact = await SessionTransplant.indexedExportArtifact(
          forNode: node, projectPath: projectPath)
        {
          artifacts[node.id.uuidString] = artifact
        }
        progress(.fetchingSessions(done: index + 1, total: total))
      }
      return artifacts
    }
    return await withTaskGroup(of: (String, SessionTransplant.Artifact?).self) { group in
      var artifacts: [String: SessionTransplant.Artifact] = [:]
      var done = 0
      func collect(_ result: (String, SessionTransplant.Artifact?)) {
        if let artifact = result.1 { artifacts[result.0] = artifact }
        done += 1
        progress(.fetchingSessions(done: done, total: total))
      }
      var inFlight = 0
      for node in nodes {
        if Task.isCancelled { break }
        if inFlight == remoteSessionFetchConcurrency, let result = await group.next() {
          inFlight -= 1
          collect(result)
        }
        inFlight += 1
        group.addTask { (node.id.uuidString, await fetchRemote(node, remote)) }
      }
      for await result in group { collect(result) }
      return artifacts
    }
  }

  /// The part of a graph an export names: the snapshot to write and the loops it holds.
  private struct Slice {
    var graph: LoopGraph
    var nodes: [LoopNode]
    var isFullGraph: Bool
    var includesChildren: Bool
  }

  private func slice(of graph: LoopGraph, for nodeIDs: [UUID], includeChildren: Bool) -> Slice? {
    var nodeIDsToExport = Set(nodeIDs)
    if includeChildren {
      for nodeID in nodeIDs {
        nodeIDsToExport.formUnion(descendants(of: nodeID, in: graph))
      }
    }
    let exportedNodes = graph.nodes.filter { nodeIDsToExport.contains($0.id) }
    guard !exportedNodes.isEmpty else { return nil }
    let exportedEdges = graph.edges.filter {
      nodeIDsToExport.contains($0.from) && nodeIDsToExport.contains($0.to)
    }
    let exportGraph = LoopGraph(
      id: graph.id,
      scope: graph.scope,
      nodes: IdentifiedArray(uniqueElements: exportedNodes),
      edges: IdentifiedArray(uniqueElements: exportedEdges)
    )
    return Slice(
      graph: exportGraph, nodes: Array(exportedNodes),
      isFullGraph: Set(graph.nodes.map(\.id)) == nodeIDsToExport,
      includesChildren: includeChildren)
  }

  private func bundle(
    _ slice: Slice, projectPath: String, includeMemory: Bool, createdBy: String?,
    sessions: [String: SessionTransplant.Artifact], hostedMemory: [String: [String]]? = nil
  ) -> GraphExportBundle {
    var memoryByNodeID: [String: [String]] = hostedMemory ?? [:]
    if includeMemory, hostedMemory == nil {
      for node in slice.nodes {
        let entries = NodeMemory.entries(forProjectPath: projectPath, nodeID: node.id)
        if !entries.isEmpty {
          memoryByNodeID[node.id.uuidString] = entries
        }
      }
    }
    let contents = ExportContents(
      nodeIDs: slice.nodes.map(\.id.uuidString),
      includesChildren: slice.includesChildren,
      isFullGraph: slice.isFullGraph,
      sourceProject: projectPath,
      includesMemory: includeMemory
    )
    return GraphExportBundle(
      manifest: ExportManifest(createdBy: createdBy, contents: contents),
      graphSnapshot: slice.graph,
      memoryByNodeID: memoryByNodeID,
      sessionsByNodeID: sessions
    )
  }

  /// Everything downstream of `nodeID`: edge targets, custody children
  /// (`createdBy`), and the contents of composite sub-graphs, transitively.
  private func descendants(of nodeID: UUID, in graph: LoopGraph) -> Set<UUID> {
    var found = Set<UUID>()
    var frontier = [nodeID]

    while let current = frontier.popLast() {
      for edge in graph.edges where edge.from == current && !found.contains(edge.to) {
        found.insert(edge.to)
        frontier.append(edge.to)
      }
      for node in graph.nodes where node.createdBy == current && !found.contains(node.id) {
        found.insert(node.id)
        frontier.append(node.id)
      }
      if let sub = graph.nodes[id: current]?.subGraph {
        for subNode in sub.nodes where !found.contains(subNode.id) {
          found.insert(subNode.id)
          frontier.append(subNode.id)
        }
      }
    }
    return found
  }
}
