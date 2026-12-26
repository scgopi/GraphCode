import Foundation

/// The projects that daemons on other machines own: one `HostLink` per host, and one
/// `HostedProject` per project.
///
/// It goes by the `DelegatedProjects` list alone and does nothing while that is empty. The
/// Mac runs no store for a project in it, so nothing here polls, sweeps or launches.
actor ProjectHub {
  typealias MakeLink = @Sendable (RemoteProjectLocation) throws -> HostLink

  enum Owner: Equatable, Sendable {
    case mac
    case host
    /// The list cannot be read. Neither side may be taken for the owner.
    case unknown
  }

  struct Following {
    /// Rises with every pass: two callers may get their answers out of order.
    let pass: Int
    let projects: [String: HostedProject]
    /// Projects that are the Mac's again.
    let returned: [String]
  }

  private struct Host {
    let link: HostLink
    let watcher: Task<Void, Never>
    var state: HostLink.State = .connecting
  }

  private nonisolated let list: DelegatedProjects
  private nonisolated let graphs: HostedGraphs
  private let makeLink: MakeLink
  private let replayStore: DaemonReplayStore
  private let onConnectionFailure: @Sendable (UUID) -> Void
  private var hosts: [String: Host] = [:]
  private var projects: [String: HostedProject] = [:]
  private var refusals: [String: String] = [:]
  private var pass = 0

  init(
    directory: URL, graphs: HostedGraphs, replayStore: DaemonReplayStore, makeLink: MakeLink?,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void
  ) {
    list = DelegatedProjects(directory: directory)
    self.graphs = graphs
    self.replayStore = replayStore
    self.onConnectionFailure = onConnectionFailure
    self.makeLink =
      makeLink ?? { location in
        HostLink(
          tunnel: HostTunnel(
            to: location, hubID: try HostTunnel.hubID(in: directory), supportDirectory: directory),
          list: DelegatedProjects(directory: directory))
      }
  }

  nonisolated var hasList: Bool { FileManager.default.fileExists(atPath: list.fileURL.path) }

  /// `path` as `ProjectRegistry.canonicalize` spells it. Reads the list, so that a handover
  /// counts from the moment it is written down.
  nonisolated func owner(of path: String) -> Owner {
    guard RemoteProjectLocation.parse(projectPath: path) != nil, hasList else { return .mac }
    guard let projects = try? list.read() else { return .unknown }
    return projects.contains { $0.macName == path } ? .host : .mac
  }

  /// Why `path` cannot be shown or reached right now, in words for a person.
  func trouble(with path: String) -> String? {
    guard let location = RemoteProjectLocation.parse(projectPath: path) else { return nil }
    if let refusal = refusals[path] { return refusal }
    switch hosts[DelegatedProjects.host(of: location)]?.state {
    case .offline(_, let reason), .refused(let reason): return reason
    case .connecting: return "\(location.host) is not connected yet"
    case .connected, nil: return nil
    }
  }

  /// Goes by the list as it is now, or by the last one it could read. Never waits for a host.
  /// `lastKnown` is the Mac's own copy, for a project whose host has not been heard from yet.
  func follow(lastKnown: @Sendable (String) -> LoopGraph?) -> Following {
    pass += 1
    guard let listed = try? list.load() else {
      return Following(pass: pass, projects: projects, returned: [])
    }
    let names = Set(listed.map(\.macName))
    let gone = projects.keys.filter { !names.contains($0) }
    for path in gone {
      projects.removeValue(forKey: path)
      refusals.removeValue(forKey: path)
    }
    var added: Set<String> = []
    for project in listed where projects[project.macName] == nil {
      let path = project.macName
      added.insert(project.host)
      projects[path] = HostedProject(
        path: path, lastKnown: graphs.load(path) ?? lastKnown(path)?.wireSnapshot(),
        replayStore: replayStore, save: { [graphs] in graphs.save($0) },
        onConnectionFailure: onConnectionFailure)
    }
    let hostNames = Set(listed.map(\.host))
    for (name, host) in hosts where !hostNames.contains(name) {
      hosts.removeValue(forKey: name)
      host.watcher.cancel()
      Task { await host.link.stop() }
    }
    for project in listed where hosts[project.host] == nil { connect(to: project) }
    for (name, host) in hosts {
      Task {
        // Does nothing once started. It does not start while the list cannot be read.
        await host.link.start()
        if added.contains(name) { await host.link.openNewProjects() }
      }
    }
    return Following(pass: pass, projects: projects, returned: Array(gone))
  }

  private func connect(to project: DelegatedProject) {
    guard let location = RemoteProjectLocation.parse(projectPath: project.macName) else { return }
    do {
      let link = try makeLink(location)
      let host = project.host
      hosts[host] = Host(
        link: link,
        watcher: Task { [weak self] in
          for await update in link.updates { await self?.pass(on: update, from: host) }
        })
    } catch {
      DaemonLog.shared.record("hub", [("cannot-connect", "\(error)")])
    }
  }

  private func pass(on update: HostLink.Update, from host: String) async {
    switch update {
    case .state(let state):
      hosts[host]?.state = state
    case .projectRefused(let path, let reason):
      refusals[path] = reason
      DaemonLog.shared.record("hub", [("project-refused", reason)])
    case .event(.graphChanged(let graph)):
      refusals.removeValue(forKey: graph.project.path)
      await projects[graph.project.path]?.show(.graphChanged(graph))
    case .event(.nodesChanged(let path, let revision, let nodes)):
      await projects[path]?.show(
        .nodesChanged(projectPath: path, revision: revision, nodes: nodes))
    case .event: break
    }
  }
}

/// The last graph each host sent, in `<support directory>/hosted`: what clients are shown
/// after a restart until the host answers. The host has the project. This is a copy to look
/// at, and the Mac's own file from before the handover stays as it was.
final class HostedGraphs: @unchecked Sendable {
  private let directory: URL
  private let lock = NSLock()
  private var opened: GraphWriter?

  init(directory: URL) {
    self.directory = directory.appendingPathComponent("hosted", isDirectory: true)
  }

  /// Made on first use, because it creates the folder.
  private var writer: GraphWriter {
    lock.withLock {
      if let opened { return opened }
      let writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory))
      opened = writer
      return writer
    }
  }

  func save(_ graph: LoopGraph) { writer.save(graph) }

  func load(_ path: String) -> LoopGraph? { writer.load(path: path) }

  func flush() { lock.withLock { opened }?.flush() }
}
