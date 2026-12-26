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
  private let onRefused: @Sendable (GraphCommand, String) async -> Void
  /// Something `statuses()` tells may be different now.
  private let onChange: @Sendable () -> Void
  private let directory: URL
  private var senders: [String: RelaySender] = [:]
  private var marks: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var hosts: [String: Host] = [:]
  private var projects: [String: HostedProject] = [:]
  private var refusals: [String: String] = [:]
  private var pass = 0

  init(
    directory: URL, graphs: HostedGraphs, replayStore: DaemonReplayStore, makeLink: MakeLink?,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void,
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void,
    onChange: @escaping @Sendable () -> Void
  ) {
    self.directory = directory
    self.onChange = onChange
    self.onRefused = onRefused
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

  /// How the Mac stands with every host in the list, by name.
  func statuses() async -> [HostStatus] {
    var statuses: [HostStatus] = []
    for (name, host) in hosts.sorted(by: { $0.key < $1.key }) {
      let state: HostStatus.State
      switch host.state {
      case .connecting: state = .connecting
      case .connected: state = .connected
      case .offline(let since, let reason): state = .away(since: since, reason: reason)
      case .refused(let reason): state = .refused(reason: reason)
      }
      let mine = projects.filter { path, _ in
        RemoteProjectLocation.parse(projectPath: path).map(DelegatedProjects.host(of:)) == name
      }
      var shown: [HostStatus.Project] = []
      for (path, project) in mine.sorted(by: { $0.key < $1.key }) {
        let refusal = refusals[path]
        let isLive = state == .connected && refusal == nil
        shown.append(
          .init(path: path, asOf: isLive ? nil : await project.asOf, refusal: refusal))
      }
      statuses.append(
        HostStatus(
          host: name, state: state, waitingMessages: await sender(to: name).waitingCount(),
          projects: shown))
    }
    return statuses
  }

  /// Goes by the list as it is now, or by the last one it could read. Never waits for a host.
  /// `lastKnown` is the Mac's own copy, for a project whose host has not been heard from yet.
  func follow(lastKnown: @Sendable (String) -> LoopGraph?) -> Following {
    pass += 1
    guard let listed = try? list.load(), let hostNames = try? list.hosts() else {
      return Following(pass: pass, projects: projects, returned: [])
    }
    let names = Set(listed.map(\.macName))
    let gone = projects.keys.filter { !names.contains($0) }
    for path in gone {
      projects.removeValue(forKey: path)
      refusals.removeValue(forKey: path)
    }
    var changed = Set(
      gone.compactMap { RemoteProjectLocation.parse(projectPath: $0) }
        .map(DelegatedProjects.host(of:)))
    for project in listed where projects[project.macName] == nil {
      let path = project.macName
      changed.insert(project.host)
      projects[path] = HostedProject(
        path: path, lastKnown: graphs.load(path) ?? lastKnown(path)?.wireSnapshot(),
        asOf: graphs.savedAt(path)
          ?? ProjectPersistence(baseDirectory: directory).graphSavedAt(path: path),
        replayStore: replayStore, save: { [graphs] in graphs.save($0) },
        onConnectionFailure: onConnectionFailure)
    }
    for (name, host) in hosts where !hostNames.contains(name) {
      hosts.removeValue(forKey: name)
      host.watcher.cancel()
      Task { await host.link.retire() }
    }
    for host in hostNames where hosts[host] == nil { connect(to: host) }
    for (name, host) in hosts {
      Task {
        // Does nothing once started. It does not start while the list cannot be read.
        await host.link.start()
        if changed.contains(name) { await host.link.openNewProjects() }
        // A command the host asked to have again later is tried on every pass.
        await self.sender(to: name).drain()
        self.onChange()
      }
    }
    onChange()
    return Following(pass: pass, projects: projects, returned: Array(gone))
  }

  private func connect(to host: String) {
    guard let location = DelegatedProjects.location(ofHost: host) else { return }
    do {
      let link = try makeLink(location)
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
      if hosts[host]?.state == .connected, state != .connected {
        for (path, project) in projects where refusals[path] == nil {
          guard let location = RemoteProjectLocation.parse(projectPath: path),
            DelegatedProjects.host(of: location) == host
          else { continue }
          await project.lostTouch()
        }
      }
      hosts[host]?.state = state
      onChange()
      if state == .connected {
        Task {
          await self.sender(to: host).drain()
          self.onChange()
        }
      }
    case .projectRefused(let path, let reason):
      refusals[path] = reason
      onChange()
      DaemonLog.shared.record("hub", [("project-refused", reason)])
    case .event(.graphChanged(let graph)):
      if refusals.removeValue(forKey: graph.project.path) != nil { onChange() }
      await projects[graph.project.path]?.show(.graphChanged(graph))
    case .event(.nodesChanged(let path, let revision, let nodes)):
      await projects[path]?.show(
        .nodesChanged(projectPath: path, revision: revision, nodes: nodes))
    case .reached(let id): marks.removeValue(forKey: id)?.resume()
    case .event: break
    }
  }

  // MARK: - Commands

  /// Has the host run `command`. What may wait for it is saved first and always goes out
  /// through the outbox, so that it keeps its order; anything else is answered now.
  ///
  /// Returns within `limit` and a little. A saved command that is not through by then stays
  /// saved, and one that was already sent may have been applied.
  func run(_ command: GraphCommand, in path: String, limit: Duration) async
    -> RelaySender.Answer
  {
    guard let location = RemoteProjectLocation.parse(projectPath: path) else {
      return .failed("\(path) is not on another machine")
    }
    let host = DelegatedProjects.host(of: location)
    guard command.maySaveForLater else {
      switch await ask(
        .graphCommand(projectPath: path, command: command), about: path, limit: limit)
      {
      case .success: return .done
      case .failure(let failure): return .failed(failure.reason)
      }
    }
    let answer = await sender(to: host).send(command, in: path, limit: limit)
    onChange()
    if answer == .done { await catchUp(with: host) }
    return answer
  }

  /// Passes a message one host sent on to the host that owns `path`. Its id stays, so that
  /// host can tell a second copy.
  func forward(
    _ relayed: RelayedCommand, to path: String
  ) async -> (reply: RelayReply, waitsFor: String?) {
    let onward: RelayedCommand
    do {
      onward = try relayed.forwarded(toProjectPath: path)
    } catch {
      return (.refused("\(error)"), nil)
    }
    guard let location = RemoteProjectLocation.parse(projectPath: path) else {
      return (.refused("\(path) is not on another machine"), nil)
    }
    let host = DelegatedProjects.host(of: location)
    // Short, because the sending host's other messages wait behind this one.
    let (reply, isWaiting) = await sender(to: host).forward(onward, limit: .seconds(2))
    onChange()
    return (reply, isWaiting ? host : nil)
  }

  struct Failure: Error {
    let reason: String
  }

  /// Sends one command that cannot wait, and returns what the host answered.
  func ask(
    _ command: DaemonCommand, about path: String, limit: Duration
  ) async -> Result<DaemonEvent?, Failure> {
    guard let location = RemoteProjectLocation.parse(projectPath: path),
      case let name = DelegatedProjects.host(of: location), let host = hosts[name]
    else { return .failure(Failure(reason: "\(path) cannot be reached")) }
    do {
      let answer = try await host.link.send(command, limit: limit)
      await catchUp(with: name)
      return .success(answer)
    } catch let error as HostLink.LinkError {
      switch error {
      case .offline(let reason):
        return .failure(Failure(reason: "not done, \(location.host) is offline: \(reason)"))
      case .outcomeUnknown(let reason), .timedOut(let reason):
        return .failure(Failure(reason: "\(reason). It may still have been applied"))
      case .refused(let reason), .refusedForGood(let reason):
        return .failure(Failure(reason: reason))
      }
    } catch {
      return .failure(
        Failure(reason: refusals[path] ?? "\(location.host) cannot do this: \(error)"))
    }
  }

  private func sender(to name: String) -> RelaySender {
    if let sender = senders[name] { return sender }
    let sender = RelaySender(
      to: name, directory: directory,
      isReachable: { [weak self] in await self?.hosts[name]?.state == .connected },
      transmit: { [weak self] command in
        let reply = await self?.hosts[name]?.link.relay(command)
        return .init(reply: reply ?? .retryLater("\(name) is not connected"))
      },
      onRefused: onRefused)
    senders[name] = sender
    return sender
  }

  /// Waits until every event the host sent before its answer has been shown.
  private func catchUp(with host: String) async {
    guard let link = hosts[host]?.link else { return }
    let id = UUID()
    let timer = Task {
      try? await Task.sleep(for: .seconds(2))
      marks.removeValue(forKey: id)?.resume()
    }
    await withCheckedContinuation { continuation in
      marks[id] = continuation
      Task { await link.mark(id) }
    }
    timer.cancel()
  }
}

/// The last graph each host sent, in `<support directory>/hosted`: what clients are shown
/// after a restart until the host answers. The host has the project. This is a copy to look
/// at, and the Mac's own file from before the handover stays as it was.
final class HostedGraphs: @unchecked Sendable {
  private let directory: URL
  private let lock = NSLock()
  private var opened: GraphWriter?
  /// A save on its way to the disk is in neither the writer's queue nor the file.
  private var latest: [String: LoopGraph] = [:]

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

  func save(_ graph: LoopGraph) {
    var graph = graph
    graph.waitsForHost = nil
    lock.withLock { latest[graph.project.path] = graph }
    writer.save(graph)
  }

  func load(_ path: String) -> LoopGraph? {
    var graph = lock.withLock { latest[path] } ?? writer.load(path: path)
    graph?.waitsForHost = nil
    return graph
  }

  /// When the graph `load` finds was written, or `nil` when it finds none.
  func savedAt(_ path: String) -> Date? {
    ProjectPersistence(baseDirectory: directory).graphSavedAt(path: path)
  }

  func flush() { lock.withLock { opened }?.flush() }
}
