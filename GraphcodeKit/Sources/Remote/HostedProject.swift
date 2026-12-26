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
    var frames = 0
  }

  nonisolated let path: String

  private let replayStore: DaemonReplayStore
  private let save: @Sendable (LoopGraph) -> Void
  private let onConnectionFailure: @Sendable (UUID) -> Void
  private var graph: LoopGraph?
  private var revision = 0
  private var hostRevision: Int?
  private var clients: [UUID: Client] = [:]

  /// `lastKnown` is shown until the host sends its own.
  init(
    path: String, lastKnown: LoopGraph?, replayStore: DaemonReplayStore,
    save: @escaping @Sendable (LoopGraph) -> Void,
    onConnectionFailure: @escaping @Sendable (UUID) -> Void
  ) {
    self.path = path
    self.replayStore = replayStore
    self.save = save
    self.onConnectionFailure = onConnectionFailure
    graph = lastKnown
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
    do {
      try await channel.sendConnectionSnapshot(.graphChanged(graph))
    } catch {
      drop(id)
    }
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

  /// How many frames this client was sent, or `nil` when it does not have the project open.
  func framesSent(to id: UUID) -> Int? { clients[id]?.frames }

  /// The graph as it is now, sent to this client if it got nothing since `frames`. A v1
  /// client takes the next graph as the answer to its command, and must not get two.
  func answer(_ id: UUID, unlessSentSince frames: Int?) async -> LoopGraph? {
    guard let graph, let client = clients[id], client.frames == frames else { return graph }
    clients[id]?.frames += 1
    do {
      try await client.channel.sendConnectionSnapshot(.graphChanged(graph))
    } catch {
      drop(id)
    }
    return graph
  }

  var current: LoopGraph? { graph }

  private func drop(_ id: UUID) {
    clients.removeValue(forKey: id)
    onConnectionFailure(id)
  }

  // MARK: - What the host says

  func show(_ event: DaemonEvent) async {
    switch event {
    case .graphChanged(var next):
      hostRevision = next.revision
      revision += 1
      next.revision = revision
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
      .quickChatDeleted, .quickChatActivity, .errorOccurred:
      return
    }
  }

  /// `wholeGraph` goes instead to a client that never said it can read `event`.
  private func send(_ event: DaemonEvent, wholeGraph: DaemonEvent? = nil) async {
    var envelopes = replayStore.append(event: event, projectPath: path)
    for (id, client) in clients {
      let channel = client.channel
      clients[id]?.frames += 1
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
