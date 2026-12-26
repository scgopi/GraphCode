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

  enum Answer: Equatable, Sendable {
    case done
    /// On this machine's disk. It goes out when the host can take it.
    case saved
    case failed(String)
  }

  private enum Outcome: Sendable {
    case reached
    case refused(String)
    case none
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
  private let directory: URL
  private var outboxes: [String: RelayOutbox] = [:]
  private var waiting: [UUID: CheckedContinuation<Outcome, Never>] = [:]
  /// Commands on the disk whose sender is still waiting.
  private var saved: Set<UUID> = []
  private var hosts: [String: Host] = [:]
  private var projects: [String: HostedProject] = [:]
  private var refusals: [String: String] = [:]
  private var pass = 0

  init(
    directory: URL, graphs: HostedGraphs, replayStore: DaemonReplayStore, makeLink: MakeLink?,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void,
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void
  ) {
    self.directory = directory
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
    var changed = Set(
      gone.compactMap { RemoteProjectLocation.parse(projectPath: $0) }
        .map(DelegatedProjects.host(of:)))
    for project in listed where projects[project.macName] == nil {
      let path = project.macName
      changed.insert(project.host)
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
        if changed.contains(name) { await host.link.openNewProjects() }
        // A command the host asked to have again later is tried on every pass.
        await self.drain(name)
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
      if state == .connected { Task { await self.drain(host) } }
    case .projectRefused(let path, let reason):
      refusals[path] = reason
      DaemonLog.shared.record("hub", [("project-refused", reason)])
    case .event(.graphChanged(let graph)):
      refusals.removeValue(forKey: graph.project.path)
      await projects[graph.project.path]?.show(.graphChanged(graph))
    case .event(.nodesChanged(let path, let revision, let nodes)):
      await projects[path]?.show(
        .nodesChanged(projectPath: path, revision: revision, nodes: nodes))
    case .reached(let id): finish(id, .reached)
    case .event: break
    }
  }

  // MARK: - Commands

  /// Has the host run `command`. What may wait for it is saved first and always goes out
  /// through the outbox, so that it keeps its order; anything else is answered now.
  ///
  /// Returns within `limit` and a little. A saved command that is not through by then stays
  /// saved, and one that was already sent may have been applied.
  func run(_ command: GraphCommand, in path: String, limit: Duration) async -> Answer {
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
    let relayed: RelayedCommand
    do {
      relayed = RelayedCommand(
        origin: try HostTunnel.hubID(in: directory).uuidString, projectPath: path,
        command: command)
    } catch {
      return .failed("not sent: this machine has no name to send it under: \(error)")
    }
    // Waiting starts before the save: a pass that is already running may send it at once.
    let outcome = await wait(for: relayed.id, limit: limit) {
      await self.saveAndSend(relayed, to: host)
    }
    let isSaved = saved.remove(relayed.id) != nil
    switch outcome {
    case .refused(let reason): return .failed(reason)
    case .none:
      return isSaved
        ? .saved
        : .failed("the message for \(location.host) is not saved yet. It may still go out")
    case .reached:
      await catchUp(with: host)
      return .done
    }
  }

  private func saveAndSend(_ relayed: RelayedCommand, to host: String) async {
    do {
      try await outbox(for: host).save(relayed)
    } catch let error as RelayOutbox.SaveError {
      finish(relayed.id, .refused(error.description))
      return
    } catch {
      finish(relayed.id, .refused("not sent: the message could not be saved: \(error)"))
      return
    }
    if waiting[relayed.id] != nil { saved.insert(relayed.id) }
    guard hosts[host]?.state == .connected else {
      finish(relayed.id, .none)
      return
    }
    await drain(host)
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

  private func outbox(for host: String) throws -> RelayOutbox {
    if let outbox = outboxes[host] { return outbox }
    let outbox = try RelayOutbox(
      host: host, directory: directory.appendingPathComponent("relay", isDirectory: true))
    outboxes[host] = outbox
    return outbox
  }

  private func drain(_ name: String) async {
    guard let host = hosts[name], host.state == .connected else { return }
    let outbox: RelayOutbox
    do {
      outbox = try self.outbox(for: name)
    } catch {
      DaemonLog.shared.record("hub", [("cannot-open-outbox", "\(error)")])
      return
    }
    await outbox.drain(
      send: { [weak self] command in
        let reply = await host.link.relay(command)
        switch reply {
        case .applied: await self?.finish(command.id, .reached)
        case .retryLater, .unreachable: await self?.finish(command.id, .none)
        case .refused: break
        }
        return reply
      },
      onRefused: { [weak self] command, reason in
        await self?.refused(command, reason)
      })
  }

  /// The sender may be long gone, and then it has to be told another way.
  private func refused(_ relayed: RelayedCommand, _ reason: String) async {
    guard !finish(relayed.id, .refused(reason)) else { return }
    DaemonLog.shared.record(
      "relay-refused", [("id", relayed.id.uuidString), ("reason", reason)])
    await onRefused(relayed.command, reason)
  }

  /// Waits until every event the host sent before its answer has been shown.
  private func catchUp(with host: String) async {
    guard let link = hosts[host]?.link else { return }
    let id = UUID()
    _ = await wait(for: id, limit: .seconds(2)) { await link.mark(id) }
  }

  private func wait(
    for id: UUID, limit: Duration, _ start: @escaping @Sendable () async -> Void
  ) async -> Outcome {
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      await self?.finish(id, .none)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { continuation in
      waiting[id] = continuation
      Task { await start() }
    }
  }

  /// Whether anyone was still waiting for it.
  @discardableResult
  private func finish(_ id: UUID, _ outcome: Outcome) -> Bool {
    guard let continuation = waiting.removeValue(forKey: id) else { return false }
    continuation.resume(returning: outcome)
    return true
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
