import Foundation

/// One project another machine's daemon owns, as this Mac's clients see it: the last graph
/// its host sent, under the Mac's name, and the clients that have the project open.
///
/// Its frames are numbered here. The host's own count starts over with its daemon, and a
/// client drops a change numbered below the graph it holds.
actor HostedProject {
  private struct Client {
    let channel: DaemonConnectionChannel
    var capabilities: Set<String>
    /// While a command of its own runs. A v1 client takes the next graph as the answer, so
    /// a change by someone else must not reach it first.
    var isHeld = false
    var missedAChange = false
  }

  nonisolated let path: String

  private let replayStore: DaemonReplayStore
  private let save: @Sendable (LoopGraph) -> Void
  private let onConnectionFailure: @Sendable (UUID) -> Void
  private var graph: LoopGraph?
  private var revision = 0
  private var hostRevision: Int?
  /// When the graph shown here was last what the host has.
  private(set) var asOf: Date?
  private var clients: [UUID: Client] = [:]

  /// `lastKnown` is shown until the host sends its own.
  init(
    path: String, lastKnown: LoopGraph?, asOf: Date? = nil, replayStore: DaemonReplayStore,
    save: @escaping @Sendable (LoopGraph) -> Void,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void
  ) {
    self.path = path
    self.replayStore = replayStore
    self.save = save
    self.onConnectionFailure = onConnectionFailure
    graph = lastKnown
    self.asOf = lastKnown == nil ? nil : asOf
    graph?.revision = revision
  }

  // MARK: - Clients

  /// Sends the graph to this client alone and returns it, or `nil` while there is none. The
  /// client is joined either way and gets the graph when it comes.
  func join(
    _ id: UUID, channel: DaemonConnectionChannel, capabilities: Set<String>
  ) async -> LoopGraph? {
    clients[id] = Client(channel: channel, capabilities: capabilities)
    await channel.join(projectPath: path)
    guard let graph else { return nil }
    await send(graph, to: id)
    return graph
  }

  func leave(_ id: UUID, leaveReplay: Bool = false) async -> LoopGraph? {
    if let client = clients.removeValue(forKey: id), leaveReplay {
      await client.channel.leave(projectPath: path)
    }
    return graph
  }

  func setCapabilities(_ capabilities: Set<String>, for id: UUID) {
    clients[id]?.capabilities = capabilities
  }

  /// Keeps changes from this client until its command is answered: `answer`, or `release`
  /// after an error.
  func hold(_ id: UUID) { clients[id]?.isHeld = true }

  /// Sends the whole graph if a change was kept back: the next change would not fit the
  /// graph this client holds.
  func release(_ id: UUID) async {
    guard let client = clients[id], client.isHeld else { return }
    clients[id]?.isHeld = false
    clients[id]?.missedAChange = false
    guard client.missedAChange, let graph else { return }
    await send(graph, to: id)
  }

  /// The graph as it is now, sent to this client and returned. A sender whose message waits
  /// is told so even when the host has never shown its graph.
  func answer(_ id: UUID, waitsForHost: String?) async -> LoopGraph? {
    clients[id]?.isHeld = false
    clients[id]?.missedAChange = false
    guard var graph = graph ?? waitsForHost.map({ _ in LoopGraph.unseen(path) }) else { return nil }
    graph.waitsForHost = waitsForHost
    await send(graph, to: id)
    return graph
  }

  private func send(_ graph: LoopGraph, to id: UUID) async {
    guard let client = clients[id] else { return }
    do {
      try await client.channel.sendConnectionSnapshot(.graphChanged(graph))
    } catch {
      drop(id)
    }
  }

  var current: LoopGraph? { graph }

  /// The host told every change until now.
  func lostTouch() {
    if hostRevision != nil { asOf = Date() }
  }

  private func drop(_ id: UUID) {
    clients.removeValue(forKey: id)
    onConnectionFailure(id)
  }

  // MARK: - What the host says

  func show(_ event: DaemonEvent) async {
    switch event {
    case .graphChanged(var next):
      hostRevision = next.revision
      asOf = Date()
      revision += 1
      next.revision = revision
      next.waitsForHost = nil
      next.strictReasons = next.strictReasons?.filter {
        CLISessionBackendKind(rawValue: $0.key) != nil
      }.mapValues(HostLinkWire.printable)
      graph = next
      save(next)
      await send(.graphChanged(next))
    case .nodesChanged(_, let number, let nodes):
      // A change to a graph from an earlier connection would make a mix of the two.
      guard let held = graph, let last = hostRevision, number > last else { return }
      hostRevision = number
      revision += 1
      let next = held.applying(nodesChanged: nodes, revision: revision)
      graph = next
      await send(
        .nodesChanged(projectPath: path, revision: revision, nodes: nodes),
        wholeGraph: .graphChanged(next))
    case .recentProjectsListed, .mailbox, .quickChatsListed, .quickChatChanged,
      .quickChatDeleted, .quickChatActivity, .errorOccurred, .handover,
      .hostsChanged, .reply, .nod, .nodModels:
      return
    }
  }

  /// For a client that has to ask again for something the graph speaks of.
  func showAgain() async {
    guard var next = graph else { return }
    revision += 1
    next.revision = revision
    graph = next
    await send(.graphChanged(next))
  }

  /// Its host has deleted the loops. What the host sends next starts from nothing.
  func empty() async {
    revision += 1
    var none = LoopGraph.unseen(path)
    none.revision = revision
    hostRevision = nil
    graph = none
    await send(.graphChanged(none))
  }

  /// `wholeGraph` goes instead to a client that never said it can read `event`.
  private func send(_ event: DaemonEvent, wholeGraph: DaemonEvent? = nil) async {
    var envelopes = replayStore.append(event: event, projectPath: path)
    for (id, client) in clients {
      guard !client.isHeld else {
        clients[id]?.missedAChange = true
        continue
      }
      let channel = client.channel
      do {
        if case .v1 = channel.mode {
          let readsChanges = client.capabilities.contains(ClientCapability.nodesChanged.rawValue)
          try await channel.sendEvent(readsChanges ? event : wholeGraph ?? event)
          continue
        }
        // Two connections of one client share the frame and its number.
        if envelopes[channel.clientID] == nil {
          envelopes[channel.clientID] = await channel.envelopeForEvent(event)
        }
        guard let envelope = envelopes[channel.clientID] else { continue }
        try await channel.sendEvent(envelope: envelope)
      } catch {
        drop(id)
      }
    }
  }
}

extension LoopGraph {
  /// Stands in for a project of another machine whose graph was never received.
  static func unseen(_ path: String) -> LoopGraph {
    let name =
      RemoteProjectLocation.parse(projectPath: path)?.displayName
      ?? URL(fileURLWithPath: path).lastPathComponent
    return LoopGraph(scope: LoopGraphScope(projectPath: path, name: name))
  }
}
