import Foundation

/// On a host: everything a loop here asks about a project that is not this machine's, the
/// global graph included. It is the Mac's to answer, or to pass on.
///
/// Messages and posts are saved here first and wait for the Mac. The rest is answered by the
/// Mac now, or refused with a reason. Every answer comes by `answerBy` or a second later:
/// the client reads for 10 seconds from when it sent the command.
actor HubGateway {
  enum Reach: Equatable, Sendable {
    /// `isCurrent` is false when the Mac did not say now that it has the project.
    case name(String, isCurrent: Bool)
    case refused(String)
  }

  static var answerBy: ContinuousClock.Instant { .now + .seconds(8) }
  private static let recentsLimit: Duration = .seconds(3)

  private nonisolated let socket: URL
  private let graphs: HostedGraphs
  private let recentsFile: URL
  private let sender: RelaySender
  private var passages: [UUID: HubPassage] = [:]

  init(
    directory: URL, graphs: HostedGraphs,
    ownsAnything: @escaping @Sendable () -> Bool = { false },
    applyHere: @escaping @Sendable (RelayedCommand) async -> RelayReply? = { _ in nil },
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void
  ) {
    let socket = directory.appendingPathComponent("hub.sock")
    let relay = HubRelay(socket: socket)
    // Nil except in tests, whose override would not reach the tasks that `withDeadline` makes.
    let serving = RemoteDaemons.servingOverride
    self.socket = socket
    self.graphs = graphs
    recentsFile = directory.appendingPathComponent("hub-recents.json")
    sender = RelaySender(
      to: HubRelay.peer, directory: directory,
      isReachable: { FileManager.default.fileExists(atPath: socket.path) || ownsAnything() },
      transmit: { command in
        let reply = await RemoteDaemons.$servingOverride.withValue(serving) {
          await applyHere(command)
        }
        if let reply { return .init(reply: reply) }
        var sent = await relay.relay(command)
        // The Mac being away must not hold up what this machine applies itself.
        if sent.reply == .unreachable, ownsAnything() {
          sent.reply = .retryLater("\(HubRelay.peer) is not connected")
        }
        return sent
      },
      onRefused: onRefused)
  }

  /// Whether `path` names a project that can only be reached through the Mac.
  static func isForeign(_ path: String) -> Bool {
    path == LoopGraphScope.globalPath || RemoteProjectLocation.parse(projectPath: path) != nil
  }

  func leave(_ id: UUID) async { await passages.removeValue(forKey: id)?.close() }

  func drain() async { await sender.drain() }

  func isWaiting(for path: String) async -> Bool { await sender.isWaiting(for: path) }

  func waitingCount(for path: String) async -> Int? { await sender.waitingCount(for: path) }

  /// Takes over a message that was held here for a project the Mac has back. `.applied` once it
  /// is on this machine's disk, or at the Mac.
  func pass(_ relayed: RelayedCommand) async -> RelayReply {
    await sender.forward(relayed, limit: .seconds(5)).reply
  }

  /// Runs `command` for a v1 client and returns what became of it. Every answer goes through
  /// `deliver`. Without `mayOpen` an open shows what was last known: on the Mac, opening an
  /// unknown folder makes a project.
  func run(
    _ command: DaemonCommand, mayOpen: Bool = true, for id: UUID,
    by deadline: ContinuousClock.Instant,
    deliver: @escaping @Sendable (Data) async -> Void
  ) async -> OwnReply {
    let passage = passage(for: id, deliver: deliver)
    if case .graphCommand(let path, let inner) = command, inner.maySaveForLater {
      await passage.hold(path)
      let before = await passage.answered
      let result: HubPassage.Answer
      switch await sender.send(inner, in: path, limit: deadline - .now) {
      case .failed(let reason): result = .error(reason)
      case .unknown(let reason): result = .error(reason, isUnknown: true)
      case .saved: result = .graph(waitsForHost: HubRelay.peer)
      case .waitsFor(let host): result = .graph(waitsForHost: host)
      case .done:
        // The Mac tells everyone who has the project open, this client's passage included.
        _ = await passage.waitForAnswer(since: before, limit: .seconds(1))
        result = .graph(waitsForHost: nil)
      }
      await passage.release(result) { [graphs] in graphs.load(path) ?? .unseen(path) }
      return result.reply
    }
    let outcome =
      command.pathToOpen != nil && !mayOpen
      ? .notSent : await passage.run(command, limit: deadline - .now)
    if case .answered(let reply) = outcome { return reply }
    if let path = command.pathToOpen, let graph = offlineGraph(path) {
      await answer(.graphChanged(graph), deliver)
      return .accepted(waitsForHost: nil)
    }
    let reason =
      outcome == .notSent
      ? "not done: \(HubRelay.peer), which runs this, is not connected to this machine"
      : "\(HubRelay.peer) did not answer. The command may still have been applied"
    await answer(.errorOccurred(reason), deliver)
    return .refused(reason, isUnknown: outcome == .notSent ? nil : true)
  }

  // MARK: - The Mac's projects

  /// The projects the Mac knows, or knew when it last answered.
  @discardableResult
  func recentProjects() async -> [ProjectRef] { await askForProjects() ?? lastRecents() }

  private func askForProjects() async -> [ProjectRef]? {
    let collected = Collected()
    let passage = HubPassage(
      socket: socket, deliver: { await collected.add($0) }, onGraph: { _ in })
    let outcome = await passage.run(.listRecentProjects, limit: Self.recentsLimit)
    await passage.close()
    guard case .answered = outcome, let listed = await collected.projects else { return nil }
    if listed != lastRecents(), let data = try? JSONEncoder().encode(listed) {
      try? data.write(to: recentsFile, options: .atomic)
    }
    return listed
  }

  /// A folder on this machine that belongs to a project the Mac still runs, by the Mac's
  /// name for it, or else a folder on the Mac itself, exactly as the Mac's list spells it.
  /// The list does not say which of the Mac's hosts this one is, so a folder that fits two
  /// of them is refused. Both sides are paths here, so both follow links.
  func reach(folder: String) async -> Reach {
    let here = ProjectRegistry.canonicalize(folder)
    let current = await askForProjects()
    let matches = Set(
      (current ?? lastRecents()).map(\.path).filter { name in
        guard let there = RemoteProjectLocation.parse(projectPath: name) else { return false }
        let root = ProjectRegistry.canonicalize(there.remotePath)
        return here == root || here.hasPrefix(root + "/")
      })
    guard let match = matches.first else {
      if (current ?? lastRecents()).contains(where: { $0.path == folder && !Self.isForeign(folder) }
      ) {
        return .name(folder, isCurrent: current != nil)
      }
      guard current != nil else {
        return .refused(
          "this machine has no project at \(folder), and \(HubRelay.peer), which may have one, "
            + "is not connected to it")
      }
      return .refused(
        "graphcode knows no project at \(folder) on this machine. Run `graphcode projects` "
          + "for the exact path; a remote repository or codespace is added in the app.")
    }
    guard matches.count == 1 else {
      return .refused(
        "\(folder) is inside more than one project graphcode knows "
          + "(\(matches.sorted().joined(separator: ", "))). Name the one you mean.")
    }
    return .name(match, isCurrent: current != nil)
  }

  private func lastRecents() -> [ProjectRef] {
    (try? Data(contentsOf: recentsFile))
      .flatMap { try? JSONDecoder().decode([ProjectRef].self, from: $0) } ?? []
  }

  // MARK: - While the Mac is away

  private func offlineGraph(_ path: String) -> LoopGraph? {
    let isKnown =
      path == LoopGraphScope.globalPath || graphs.load(path) != nil
      || lastRecents().contains { $0.path == path || ProjectRegistry.canonicalize($0.path) == path }
    guard isKnown else { return nil }
    var graph = graphs.load(path) ?? .unseen(path)
    if case .project(var project) = graph.scope {
      project.name += " (the Mac is not connected, so this may be old)"
      graph.scope = .project(project)
    }
    return graph
  }

  private func passage(
    for id: UUID, deliver: @escaping @Sendable (Data) async -> Void
  ) -> HubPassage {
    if let passage = passages[id] { return passage }
    let passage = HubPassage(
      socket: socket, deliver: deliver, onGraph: { [graphs] in graphs.save($0) })
    passages[id] = passage
    return passage
  }

  private func answer(_ event: DaemonEvent, _ deliver: @Sendable (Data) async -> Void) async {
    guard let data = try? JSONEncoder().encode(event) else { return }
    await deliver(data)
  }
}

private actor Collected {
  private(set) var projects: [ProjectRef]?

  func add(_ data: Data) {
    if case .recentProjectsListed(let listed) = try? JSONDecoder().decode(
      DaemonEvent.self, from: data)
    {
      projects = listed
    }
  }
}
