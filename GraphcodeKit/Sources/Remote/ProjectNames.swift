import Foundation

/// The two names of each project one host's daemon owns: the Mac's (`ssh://…` or
/// `codespace://…`) and the absolute path the host's daemon returned when it opened it.
///
/// Neither is derived from the other: the host resolves symlinks, so `/srv/link` there may
/// be called `/data/real`. Only a value that *is* a project's name is translated. Text a
/// person or a loop wrote is never touched, even where it spells a name.
public struct ProjectNames: Equatable, Sendable {
  /// Whose names the result is to use.
  public enum Side: Sendable {
    case mac
    case host
  }

  public typealias Pair = ProjectNamePair

  public enum TranslationError: Error, Equatable {
    /// The value names a project this host's daemon does not own.
    case notDelegated(String)
    /// A folder on the Mac whose path is also a delegated project's name on the host.
    /// Passed on unchanged it would reach the wrong project.
    case ambiguous(String)
    /// A folder on the host that the Mac would take for its own folder of the same path.
    case hostOnly(String)
  }

  private enum Destination {
    case mac(isHostOnly: (String) -> Bool)
    case host
  }

  let pairs: [Pair]
  private let hostNames: [String: String]
  private let macNames: [String: String]

  public init(_ pairs: [Pair]) {
    self.pairs = pairs
    hostNames = Dictionary(
      pairs.map { (ProjectRegistry.canonicalize($0.macName), $0.hostName) },
      uniquingKeysWith: { first, _ in first })
    macNames = Dictionary(
      pairs.map { ($0.hostName, ProjectRegistry.canonicalize($0.macName)) },
      uniquingKeysWith: { first, _ in first })
  }

  public func hostName(forMacName name: String) -> String? {
    guard RemoteProjectLocation.parse(projectPath: name) != nil else { return nil }
    return hostNames[ProjectRegistry.canonicalize(name)]
  }

  public func macName(forHostName name: String) -> String? {
    guard name.hasPrefix("/") else { return nil }
    return macNames[RemoteProjectLocation.normalizedPath(name)]
  }

  /// For the host's own daemon: loops started before the handover know only the Mac's name.
  public func hostName(forEither name: String) -> String? {
    hostName(forMacName: name)
      ?? (macName(forHostName: name) == nil ? nil : RemoteProjectLocation.normalizedPath(name))
  }

  // MARK: - Commands

  /// `command` with every project named as `side` names it.
  ///
  /// Towards the host, a command must be about a project it owns. Towards the Mac, a name
  /// this host does not own passes unchanged: the host is forwarding a command for a
  /// project somewhere else, which it already calls by the Mac's name.
  ///
  /// A bare path is the exception, because it means a different folder on each machine and
  /// only the host can tell which one was meant. So the host must be asked before a command
  /// leaves it: `isHostOnly` gets each such path, canonically spelled, and answers whether
  /// the host has a project or a folder there, in which case the command is refused. On the
  /// host, `ProjectNames([])` is enough to ask. The Mac may pass `{ _ in false }` for a
  /// command from a host that did so. Left out, every bare path is refused.
  public func translate(
    _ command: DaemonCommand, to side: Side, isHostOnly: @escaping (String) -> Bool = { _ in true }
  ) throws -> DaemonCommand {
    switch side {
    case .mac: return try translate(command, to: .mac(isHostOnly: isHostOnly))
    case .host: return try translate(command, to: .host)
    }
  }

  private func translate(_ command: DaemonCommand, to side: Destination) throws -> DaemonCommand {
    switch command {
    case .openProject(let path):
      return .openProject(path: try commandName(path, to: side))
    case .projectSnapshot(let path, let token):
      return .projectSnapshot(path: try commandName(path, to: side), token: token)
    case .readProjectGraph(let path):
      return .readProjectGraph(path: try commandName(path, to: side))
    case .validateProjectTransfer(let path, let graphID, let token):
      return .validateProjectTransfer(
        path: try commandName(path, to: side), expectedGraphID: graphID, snapshotToken: token)
    case .importProjectChecked(let path, let graphID, let token, let request):
      return .importProjectChecked(
        path: try commandName(path, to: side), expectedGraphID: graphID, snapshotToken: token,
        request: try translate(request, to: side))
    case .closeProject(let path):
      return .closeProject(path: try commandName(path, to: side))
    case .forgetProject(let path):
      return .forgetProject(path: try commandName(path, to: side))
    case .deleteProjectGraph(let path):
      return .deleteProjectGraph(path: try commandName(path, to: side))
    case .graphCommand(let path, let inner):
      return .graphCommand(
        projectPath: try commandName(path, to: side), command: try translate(inner, to: side))
    case .mailbox(let path, let query):
      return .mailbox(projectPath: try commandName(path, to: side), query: query)
    case .nod(let path, let nodeID, let request):
      return .nod(projectPath: try commandName(path, to: side), nodeID: nodeID, request: request)
    case .nodModels(let path, let wish):
      return .nodModels(projectPath: try path.map { try commandName($0, to: side) }, wish: wish)
    case .relayedCommand(let relayed):
      return .relayedCommand(
        RelayedCommand(
          id: relayed.id, origin: relayed.origin, hops: relayed.hops,
          projectPath: try commandName(relayed.projectPath, to: side),
          command: try translate(relayed.command, to: side)))
    case .followedTemplates(let templates):
      return .followedTemplates(
        FollowedTemplates(
          projectPath: try commandName(templates.projectPath, to: side), files: templates.files))
    case .listRecentProjects, .restoreOpenProjects, .openGlobalGraph, .listQuickChats,
      .createQuickChat, .openQuickChat, .renameQuickChat, .deleteQuickChat, .announce,
      .nameProjects, .hostHandover, .hostSettings, .handover:
      return command
    }
  }

  private func translate(_ command: GraphCommand, to side: Destination) throws -> GraphCommand {
    switch command {
    case .createNode(var draft):
      draft.worktree = try draft.worktree.map { try translate($0, to: side) }
      draft.subGraph = try draft.subGraph.map { try translate($0, to: side) }
      return .createNode(draft)
    case .createEdge(let from, let to, let spec):
      return .createEdge(from: from, to: to, spec: try translate(spec, to: side))
    case .updateEdge(let id, let from, let to, let expected, let spec):
      return .updateEdge(
        id: id, from: from, to: to, expectedSpec: try translate(expected, to: side),
        spec: try translate(spec, to: side))
    case .subGraphCommand(let nodeID, let inner):
      return .subGraphCommand(nodeID: nodeID, command: try translate(inner, to: side))
    case .importNodes(let request):
      return .importNodes(try translate(request, to: side))
    case .retargetEdge, .nodeCheckApproved, .nodeCheckRejected, .renameNode,
      .releaseTitleLaunchHold, .updateNode, .promoteNode, .detachTemplate, .memoNode,
      .completeNode, .refineNode, .rollbackRefinement, .messageNode, .broadcastMessage,
      .mailroomPost, .mailroomInbox, .mailroomWatch, .deleteNode, .deleteEdge, .stopNode,
      .restartNode, .resumeSession, .restartSessions, .pilotComposite, .armComposite,
      .refreshUsage:
      return command
    }
  }

  // MARK: - Events

  /// `event` with every project named as `side` names it.
  ///
  /// Towards the Mac, an event about a project this host does not own is an error: a host
  /// must not be able to replace the graph of a project on the Mac or on another host.
  /// Lists of projects are filtered instead, so one entry never costs the reader the rest.
  public func translate(_ event: DaemonEvent, to side: Side) throws -> DaemonEvent {
    // What the host shows of its own graph may mention its own folders.
    let side: Destination = side == .mac ? .mac(isHostOnly: { _ in false }) : .host
    switch event {
    case .graphChanged(let graph):
      _ = try eventName(graph.project.path, to: side)
      return .graphChanged(try translate(graph, to: side))
    case .nodesChanged(let path, let revision, let nodes):
      return .nodesChanged(
        projectPath: try eventName(path, to: side), revision: revision,
        nodes: try nodes.map { try translate($0, to: side) })
    case .mailbox(let path, let mailbox):
      return .mailbox(projectPath: try eventName(path, to: side), mailbox: mailbox)
    case .recentProjectsListed(let projects):
      return .recentProjectsListed(
        projects.compactMap { project in
          guard (try? eventName(project.path, to: side)) != nil else { return nil }
          return translate(project, to: side)
        })
    case .quickChatsListed, .quickChatChanged, .quickChatDeleted, .quickChatActivity,
      .errorOccurred, .handover, .hostsChanged, .reply, .nod, .nodModels:
      return event
    }
  }

  // MARK: - Values that carry a name

  private func translate(_ request: GraphImportRequest, to side: Destination) throws
    -> GraphImportRequest
  {
    var copy = request
    copy.snapshot = try translate(request.snapshot, to: side)
    return copy
  }

  private func translate(_ graph: LoopGraph, to side: Destination) throws -> LoopGraph {
    var copy = graph
    if name(graph.project.path, on: side) != nil {
      // Setting `project` would make a new reference, opened now.
      copy.scope = .project(translate(graph.project, to: side))
    }
    for index in copy.edges.indices {
      copy.edges[index].spawnTargetProjectPath = try reference(
        copy.edges[index].spawnTargetProjectPath, to: side)
    }
    for index in copy.nodes.indices {
      copy.nodes[index] = try translate(copy.nodes[index], to: side)
    }
    return copy
  }

  private func translate(_ node: LoopNode, to side: Destination) throws -> LoopNode {
    var copy = node
    copy.worktreeBinding = try node.worktreeBinding.map { try translate($0, to: side) }
    copy.subGraph = try node.subGraph.map { try translate($0, to: side) }
    return copy
  }

  private func translate(_ spec: EdgeSpec, to side: Destination) throws -> EdgeSpec {
    var copy = spec
    copy.spawnTargetProjectPath = try reference(spec.spawnTargetProjectPath, to: side)
    return copy
  }

  /// `worktreePath` is a folder on the host under either name, so only the repository moves.
  private func translate(_ worktree: WorktreeRef, to side: Destination) throws -> WorktreeRef {
    var copy = worktree
    if let name = name(worktree.repositoryPath, on: side) {
      copy.repositoryPath = name
    } else {
      try refuseHostOnly(worktree.repositoryPath, to: side)
    }
    return copy
  }

  /// The label is derived from the path on each side, so it changes with it.
  private func translate(_ project: ProjectRef, to side: Destination) -> ProjectRef {
    guard let path = name(project.path, on: side) else { return project }
    var copy = project
    copy.path = path
    copy.name =
      RemoteProjectLocation.parse(projectPath: path)?.displayName
      ?? path.split(separator: "/").last.map(String.init) ?? path
    return copy
  }

  // MARK: - Names

  private func name(_ path: String, on side: Destination) -> String? {
    switch side {
    case .mac: return hostName(forEither: path).flatMap { macNames[$0] }
    case .host: return hostName(forMacName: path)
    }
  }

  private func commandName(_ path: String, to side: Destination) throws -> String {
    if let name = name(path, on: side) { return name }
    guard case .host = side else {
      try refuseHostOnly(path, to: side)
      return path
    }
    try refuseAmbiguous(path)
    throw TranslationError.notDelegated(path)
  }

  private func eventName(_ path: String, to side: Destination) throws -> String {
    if let name = name(path, on: side) { return name }
    guard case .host = side else { throw TranslationError.notDelegated(path) }
    try refuseAmbiguous(path)
    return path
  }

  private func reference(_ path: String?, to side: Destination) throws -> String? {
    guard let path else { return nil }
    if let name = name(path, on: side) { return name }
    switch side {
    case .mac: try refuseHostOnly(path, to: side)
    case .host: try refuseAmbiguous(path)
    }
    return path
  }

  private func refuseHostOnly(_ path: String, to side: Destination) throws {
    guard case .mac(let isHostOnly) = side, path != LoopGraphScope.globalPath,
      RemoteProjectLocation.parse(projectPath: path) == nil,
      isHostOnly(ProjectRegistry.canonicalize(path))
    else { return }
    throw TranslationError.hostOnly(path)
  }

  private func refuseAmbiguous(_ path: String) throws {
    if macName(forHostName: path) != nil { throw TranslationError.ambiguous(path) }
  }
}
