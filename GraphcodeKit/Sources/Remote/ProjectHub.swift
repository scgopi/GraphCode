import Foundation
import MailroomKit

/// The projects that daemons on other machines own: one `HostLink` per host, and one
/// `HostedProject` per project.
///
/// It goes by the `DelegatedProjects` list alone and does nothing while that is empty. The
/// Mac runs no store for a project in it, so nothing here polls, sweeps or launches.
actor ProjectHub {
  typealias MakeLink = @Sendable (RemoteProjectLocation, HostSupplier) throws -> HostLink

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
    var timesConnected = 0
    var version: String?
  }

  private nonisolated let list: DelegatedProjects
  private nonisolated let graphs: HostedGraphs
  private let makeLink: MakeLink
  private let replayStore: DaemonReplayStore
  private let onConnectionFailure: @Sendable (UUID) -> Void
  private let onRefused: @Sendable (GraphCommand, String) async -> Void
  /// Something `statuses()` tells may be different now.
  private let onChange: @Sendable () -> Void
  private let onAnswer: @Sendable (_ host: String, _ version: String?) async -> Void
  private let onAway: @Sendable (_ host: String) async -> Void
  private let directory: URL
  private var senders: [String: RelaySender] = [:]
  private var marks: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var hosts: [String: Host] = [:]
  private var projects: [String: HostedProject] = [:]
  private var refusals: [String: String] = [:]
  /// Projects whose posts were asked for in vain since their host was last connected.
  private var unread: Set<String> = []
  private var problems = HostSupplyProblems()
  /// The templates each project's loops followed when its host last sent the graph.
  private var followed: [String: Set<UUID>] = [:]
  private var pass = 0

  init(
    directory: URL, graphs: HostedGraphs, replayStore: DaemonReplayStore, makeLink: MakeLink?,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void,
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void,
    onChange: @escaping @Sendable () -> Void,
    onAnswer: @escaping @Sendable (_ host: String, _ version: String?) async -> Void = { _, _ in },
    onAway: @escaping @Sendable (_ host: String) async -> Void = { _ in }
  ) {
    self.directory = directory
    self.onAnswer = onAnswer
    self.onAway = onAway
    self.onChange = onChange
    self.onRefused = onRefused
    list = DelegatedProjects(directory: directory)
    self.graphs = graphs
    self.replayStore = replayStore
    self.onConnectionFailure = onConnectionFailure
    self.makeLink =
      makeLink ?? { location, supplier in
        HostLink(
          tunnel: HostTunnel(
            to: location, hubID: try HostTunnel.hubID(in: directory), supportDirectory: directory),
          list: DelegatedProjects(directory: directory), supplier: supplier)
      }
  }

  nonisolated var hasList: Bool { FileManager.default.fileExists(atPath: list.fileURL.path) }

  /// `path` as `ProjectRegistry.canonicalize` spells it. Reads the list, so that a handover
  /// counts from the moment it is written down.
  nonisolated func owner(of path: String) -> Owner { Self.owner(of: path, in: list) }

  static func owner(of path: String, in list: DelegatedProjects) -> Owner {
    guard RemoteProjectLocation.parse(projectPath: path) != nil,
      FileManager.default.fileExists(atPath: list.fileURL.path)
    else { return .mac }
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
          projects: shown, version: host.version))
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
      unread.remove(path)
      followed.removeValue(forKey: path)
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
      show(nil, of: name)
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
        await self.supply(name)
      }
    }
    onChange()
    return Following(pass: pass, projects: projects, returned: Array(gone))
  }

  private func connect(to host: String) {
    guard let location = DelegatedProjects.location(ofHost: host) else { return }
    do {
      let supplier = HostSupplier(host: location.host, source: .files(in: directory)) {
        [weak self] problems in
        Task { await self?.show(problems, of: host) }
      }
      let link = try makeLink(location, supplier)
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
      show(problems.hosts[host] ?? .init(), of: host)
      if case .offline = state { await onAway(host) }
      if state == .connected {
        hosts[host]?.timesConnected += 1
        for path in unread where Self.host(of: path) == host {
          unread.remove(path)
          await projects[path]?.showAgain()
        }
        Task {
          await self.sender(to: host).drain()
          self.onChange()
        }
        Task { await self.supply(host) }
      }
    case .version(let version):
      hosts[host]?.version = version
      await onAnswer(host, version)
    case .projectRefused(let path, let reason):
      refusals[path] = reason
      onChange()
      DaemonLog.shared.record("hub", [("project-refused", reason)])
    case .projectJoined:
      Task {
        await self.sender(to: host).drain()
        self.onChange()
        await self.supply(host)
      }
    case .event(.graphChanged(let graph)):
      if refusals.removeValue(forKey: graph.project.path) != nil { onChange() }
      await projects[graph.project.path]?.show(.graphChanged(graph))
      let now = Set(graph.nodesAtAnyDepth.compactMap { $0.templateFollow?.id })
      if followed.updateValue(now, forKey: graph.project.path) != now {
        Task { await self.supply(host) }
      }
    case .event(.nodesChanged(let path, let revision, let nodes)):
      await projects[path]?.show(
        .nodesChanged(projectPath: path, revision: revision, nodes: nodes))
    case .reached(let id): marks.removeValue(forKey: id)?.resume()
    case .event: break
    }
  }

  // MARK: - Settings and templates

  /// Why `location`'s machine has not confirmed the Mac's settings, as they are now, on the
  /// connection there is now, or `nil` when it has. No project may be handed over before.
  func missingSettings(on location: RemoteProjectLocation) async -> String? {
    let name = DelegatedProjects.host(of: location)
    guard let host = hosts[name] else { return "\(location.host) is not connected" }
    if await host.link.hasConfirmedSettings() { return nil }
    switch await host.link.state {
    case .offline(_, let reason), .refused(let reason): return reason
    case .connecting, .connected:
      return problems.hosts[name]?.settings
        ?? "\(location.host) has not confirmed your settings yet"
    }
  }

  private func supply(_ name: String) async {
    guard let host = hosts[name], host.state == .connected else { return }
    await host.link.supply { [weak self] in await self?.graphs(on: name) }
  }

  private func graphs(on name: String) async -> [LoopGraph]? {
    guard hosts[name]?.state == .connected else { return nil }
    var graphs: [LoopGraph] = []
    for (path, project) in projects {
      guard let location = RemoteProjectLocation.parse(projectPath: path),
        DelegatedProjects.host(of: location) == name, let graph = await project.current
      else { continue }
      graphs.append(graph)
    }
    return graphs
  }

  private func show(_ host: HostSupplyProblems.Host?, of name: String) {
    var host = hosts[name] == nil ? nil : host
    host?.isAway = hosts[name]?.state != .connected
    guard problems.hosts[name] != host else { return }
    problems.hosts[name] = host
    problems.save(in: directory)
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
      case .failure(let failure):
        return failure.isUnknown ? .unknown(failure.reason) : .failed(failure.reason)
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

  /// Returns once the host has every message for `path` that was saved here before this.
  func sendAll(for path: String, until deadline: ContinuousClock.Instant) async throws {
    guard let location = RemoteProjectLocation.parse(projectPath: path) else { return }
    let sender = sender(to: DelegatedProjects.host(of: location))
    while await sender.isWaiting(for: path) {
      guard ContinuousClock.now < deadline else {
        throw HandoverFailure.unreachable("\(location.host) has not taken every message yet")
      }
      await sender.drain()
      try await Task.sleep(for: .milliseconds(200))
    }
  }

  struct Failure: Error {
    let reason: String
    /// Whether the host may have done it all the same.
    var isUnknown = false
  }

  /// Has the host delete the loops of `path`, which it goes on owning. Returns why that is not
  /// done, or not known. Never saved for later: loops may have been added by then.
  func deleteLoops(of path: String, limit: Duration) async -> String? {
    guard let location = RemoteProjectLocation.parse(projectPath: path) else {
      return "\(path) is not on another machine"
    }
    if case .failure(let failure) = await ask(
      .deleteProjectGraph(path: path), about: path, limit: limit)
    {
      return failure.isUnknown
        ? "\(location.host) may have deleted the loops; open the project to see" : failure.reason
    }
    await projects[path]?.empty()
    graphs.delete(path)
    let host = DelegatedProjects.host(of: location)
    await sender(to: host).discard(
      projectPath: path, because: "the loops of \(path) were deleted")
    onChange()
    let link = hosts[host]?.link
    Task { await link?.reopen(path) }
    return nil
  }

  private static func host(of path: String) -> String? {
    RemoteProjectLocation.parse(projectPath: path).map(DelegatedProjects.host(of:))
  }

  /// The app asks for posts once, when a graph says that there are others. If that fails it
  /// gets the graph again once the host is connected, and then asks again.
  func posts(
    _ query: MailboxQuery, in path: String, limit: Duration
  ) async -> Result<DaemonEvent?, Failure> {
    let host = Self.host(of: path) ?? ""
    let before = hosts[host]?.timesConnected
    let answer = await ask(
      .mailbox(projectPath: path, query: query), about: path, limit: limit)
    if case .success = answer {
      unread.remove(path)
    } else if hosts[host]?.timesConnected == before {
      unread.insert(path)
    } else {
      await projects[path]?.showAgain()
    }
    return answer
  }

  /// Sends one command that cannot wait, and returns what the host answered.
  func ask(
    _ command: DaemonCommand, about path: String, limit: Duration, catchesUp: Bool = true
  ) async -> Result<DaemonEvent?, Failure> {
    guard let location = RemoteProjectLocation.parse(projectPath: path),
      case let name = DelegatedProjects.host(of: location), let host = hosts[name]
    else { return .failure(Failure(reason: "\(path) cannot be reached")) }
    do {
      let answer = try await host.link.send(command, limit: limit)
      if catchesUp { await catchUp(with: name) }
      return .success(answer)
    } catch let error as HostLink.LinkError {
      switch error {
      case .offline(let reason):
        return .failure(Failure(reason: "not done, \(location.host) is offline: \(reason)"))
      case .outcomeUnknown(let reason), .timedOut(let reason):
        return .failure(
          Failure(reason: "\(reason). It may still have been applied", isUnknown: true))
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
    graph.strictReasons = nil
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

  func delete(_ path: String) {
    lock.withLock { _ = latest.removeValue(forKey: path) }
    writer.forget(path: path)
    ProjectPersistence(baseDirectory: directory).deleteGraph(path: path)
  }

  func flush() { lock.withLock { opened }?.flush() }
}
