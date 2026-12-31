import Foundation

/// On a host: one client's own connection to the Mac's daemon, through `hub.sock`, for what
/// this machine does not own. The Mac's frames reach the client as they are, so a client
/// sees what it would see if it were connected to the Mac itself.
actor HubPassage {
  private let socket: URL
  private let deliver: @Sendable (Data) async -> Void
  private let onGraph: @Sendable (LoopGraph) -> Void
  private var connection: HostLinkConnection?
  private var reader: Task<Void, Never>?
  /// Opened over this passage, so opened again when it had to connect again.
  private var projects: [String] = []
  /// Answers to those second opens, which the client did not ask for.
  private var unasked = 0
  private var answers = 0
  /// The project a message of this client is being sent to, and the last graph of it that
  /// came meanwhile. The client would take that graph for the answer.
  private var held: (project: String, missed: LoopGraph?)?
  private var waiting: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
  /// The Mac's daemon says which answer is whose. An older one does not, and then the first
  /// graph or error after a command is taken for its answer.
  private var isTold = false
  private var asked: UUID?
  private var reply: OwnReply?

  init(
    socket: URL, deliver: @escaping @Sendable (Data) async -> Void,
    onGraph: @escaping @Sendable (LoopGraph) -> Void
  ) {
    self.socket = socket
    self.deliver = deliver
    self.onGraph = onGraph
  }

  /// How many answers the client was given so far.
  var answered: Int { answers }

  enum Outcome: Equatable, Sendable {
    /// The client has the Mac's answer, a refusal included.
    case answered(OwnReply)
    case notSent
    /// Sent, and nothing came back. It may have been applied.
    case unanswered
  }

  /// Returns within `limit`, connecting included.
  func run(_ command: DaemonCommand, limit: Duration) async -> Outcome {
    let deadline = ContinuousClock.now + limit
    let id = UUID()
    guard let frame = try? JSONEncoder().encode(CommandFrame(command, replyID: id)),
      let connection = await connected(limit)
    else { return .notSent }
    if let path = command.pathToOpen, !projects.contains(path) { projects.append(path) }
    let before = answers
    (asked, reply) = (id, nil)
    defer { asked = nil }
    let sent = await withCheckedContinuation { continuation in
      connection.send(frame) { continuation.resume(returning: $0) }
    }
    guard sent else {
      lost(connection)
      return .notSent
    }
    let isAnswered = await waitForAnswer(since: before, limit: deadline - .now)
    return isAnswered ? .answered(reply ?? .accepted(waitsForHost: nil)) : .unanswered
  }

  /// Whether the client was given an answer after `before`, now or within `limit`.
  func waitForAnswer(since before: Int, limit: Duration) async -> Bool {
    guard answers == before else { return true }
    guard connection != nil, waiting == nil else { return false }
    let id = UUID()
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      await self?.settle(false, only: id)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { waiting = (id, $0) }
  }

  func hold(_ project: String) { held = (ProjectRegistry.canonicalize(project), nil) }

  /// Ends `hold` and answers the client: an error before the graph it missed, or one graph.
  func release(_ answer: Answer, lastSeen: @Sendable () -> LoopGraph) async {
    let missed = held?.missed
    held = nil
    switch answer {
    case .error(let reason, _):
      await deliver(.errorOccurred(reason))
      if let missed { await deliver(.graphChanged(missed)) }
    case .graph(let waitsForHost):
      var graph = missed ?? lastSeen()
      graph.waitsForHost = waitsForHost
      await deliver(.graphChanged(graph))
    }
  }

  enum Answer: Sendable {
    case error(String, isUnknown: Bool = false)
    case graph(waitsForHost: String?)

    var reply: OwnReply {
      switch self {
      case .error(let reason, let isUnknown): .refused(reason, isUnknown: isUnknown ? true : nil)
      case .graph(let waitsForHost): .accepted(waitsForHost: waitsForHost)
      }
    }
  }

  private func deliver(_ event: DaemonEvent) async {
    guard let data = try? JSONEncoder().encode(event) else { return }
    await deliver(data)
  }

  func close() {
    if let connection { lost(connection) }
  }

  private func connected(_ limit: Duration) async -> HostLinkConnection? {
    if let connection { return connection }
    let socket = self.socket
    let dialed = await withDeadline(limit) { try? HostLinkConnection(socket: socket) }
    guard let fresh = dialed ?? nil else { return nil }
    connection = fresh
    unasked = 0
    isTold = false
    for path in projects {
      let again = CommandFrame(.openProject(path: path), replyID: UUID())
      guard let frame = try? JSONEncoder().encode(again) else { continue }
      unasked += 1
      fresh.send(frame) { _ in }
    }
    reader = Task { [weak self] in
      while let data = try? await fresh.receive() {
        guard let self else { return fresh.close() }
        await self.received(data, on: fresh)
      }
      await self?.lost(fresh)
    }
    return fresh
  }

  private func received(_ data: Data, on source: HostLinkConnection) async {
    guard connection === source else { return }
    let event = try? JSONDecoder().decode(DaemonEvent.self, from: data)
    if case .reply(let id, let given) = event {
      if given == .received {
        isTold = true
      } else if id == asked {
        answered(given)
      }
      return
    }
    if case .graphChanged(let graph) = event { onGraph(graph) }
    if unasked > 0, event?.isVerdict == true {
      unasked -= 1
      return
    }
    if case .graphChanged(let graph) = event, let project = held?.project,
      ProjectRegistry.canonicalize(graph.project.path) == project
    {
      held?.missed = graph
      answers += 1
      return settle(true)
    }
    await deliver(data)
    guard !isTold, let first = event?.asAnswer else { return }
    answered(first)
  }

  private func answered(_ given: OwnReply) {
    reply = reply ?? given
    answers += 1
    settle(true)
  }

  private func lost(_ gone: HostLinkConnection) {
    gone.close()
    guard connection === gone else { return }
    connection = nil
    reader = nil
    settle(false)
  }

  private func settle(_ isAnswered: Bool, only id: UUID? = nil) {
    guard let current = waiting, id == nil || current.id == id else { return }
    waiting = nil
    current.continuation.resume(returning: isAnswered)
  }
}

extension DaemonCommand {
  /// The project this opens, if it opens one.
  var pathToOpen: String? {
    switch self {
    case .openProject(let path): return path
    case .openGlobalGraph: return LoopGraphScope.globalPath
    default: return nil
    }
  }
}

extension DaemonEvent {
  fileprivate var isVerdict: Bool { asAnswer != nil }

  /// What a client that reads one frame after its command takes this one for.
  fileprivate var asAnswer: OwnReply? {
    switch self {
    case .errorOccurred(let reason): return .refused(reason)
    case .graphChanged(let graph): return .accepted(waitsForHost: graph.waitsForHost)
    case .mailbox, .recentProjectsListed, .nodModels: return .accepted(waitsForHost: nil)
    case .nodesChanged, .quickChatsListed, .quickChatChanged, .quickChatDeleted,
      .quickChatActivity, .handover, .hostsChanged, .reply, .nod:
      return nil
    }
  }
}
