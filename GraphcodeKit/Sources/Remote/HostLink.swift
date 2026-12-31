import Foundation

/// A client of one host's own daemon, over a `HostTunnel`, speaking protocol v2.
///
/// Everything that comes out of it uses the Mac's names for projects, and everything sent
/// through it is translated to the host's (`ProjectNames`). Each time it connects it opens
/// every project the host was given and publishes the whole graph; it never relies on
/// replay. It owns no state of the host's: while the host is away there is only the time
/// it went.
///
/// A host is only ever connected once its hello on that very connection listed `relay.v1`;
/// one that did not is refused, so nothing is relayed to a daemon that would not know it.
///
/// Every wait has a limit. A host that stops answering costs its own projects only.
public actor HostLink {
  public enum State: Equatable, Sendable {
    case connecting
    case connected
    /// Not reachable, or its daemon is not running. It keeps trying.
    case offline(since: Date, reason: String)
    /// Reachable, but it cannot be used as it is. It still tries again, once a minute.
    case refused(reason: String)
  }

  public enum Update: Equatable, Sendable {
    case state(State)
    /// Which GraphCode the host runs, if it says so. Also from one that is then refused.
    case version(String?)
    case event(DaemonEvent)
    /// The host is connected but would not open this one project.
    case projectRefused(macName: String, reason: String)
    /// A project that was not opened with the connection is open now.
    case projectJoined(macName: String)
    /// Everything that arrived before `mark(_:)` was called has been seen.
    case reached(UUID)
  }

  public enum LinkError: Error, Equatable, CustomStringConvertible {
    /// It never reached the host's daemon.
    case offline(String)
    /// The host's daemon answered no.
    case refused(String)
    /// No, and asking again will never change it.
    case refusedForGood(String)
    /// Sent, and the answer never came. It may have been applied.
    case outcomeUnknown(String)
    /// The same, because the host took too long.
    case timedOut(String)

    public var description: String {
      switch self {
      case .offline(let text), .refused(let text), .refusedForGood(let text),
        .outcomeUnknown(let text), .timedOut(let text):
        return text
      }
    }
  }

  struct Timing: Sendable {
    var firstWait: Duration = .seconds(1)
    var longestWait: Duration = .seconds(60)
    var hello: Duration = .seconds(15)
    var open: Duration = .seconds(60)
    /// How often a quiet host is asked to say something, and how long it may stay silent.
    /// Longer than any one command the host's daemon can be busy with: it answers a
    /// connection's requests in turn.
    var ping: Duration = .seconds(20)
    var silence: Duration = .seconds(120)
    /// How often a project the host would not open is asked for again.
    var retryRefused: Duration = .seconds(60)

    /// How long the host has to say hello on a second connection, before an open is given up.
    var check: Duration { min(hello, open / 2) }
  }

  /// The host's daemon has to keep each of these connections, and this Mac a thread for it.
  static let mostQuestions = 4

  private struct Pending {
    let continuation: CheckedContinuation<DaemonEvent?, any Error>
    let timer: Task<Void, Never>
  }

  /// The Mac's name of the project being opened, and what arrived meanwhile that must
  /// follow its snapshot.
  private struct Opening {
    let hostName: String?
    var held: [DaemonEvent] = []
  }

  private enum Ending: Error {
    /// It took the connection and said nothing. That is as likely an ssh that hangs as a
    /// daemon that does, so the tunnel is checked too.
    case silent
    case offline(String)
    case refused(String)
  }

  public nonisolated let location: RemoteProjectLocation
  /// For the one hub that shows this host's projects.
  public nonisolated let updates: AsyncStream<Update>
  public private(set) var state: State = .connecting

  private let publish: AsyncStream<Update>.Continuation
  private let tunnel: HostTunnel
  private let list: DelegatedProjects
  private let timing: Timing
  private let supplier: HostSupplier?
  private let clientID = UUID()
  private var names = ProjectNames([])
  private var watcher: Task<Void, Never>?
  private var worker: Task<Void, Never>?
  private var connection: HostLinkConnection?
  /// Only once this very connection's hello listed `relay.v1` and its projects are open.
  private var isReady = false
  private var understood: Set<String> = []
  private var opened: Set<String> = []
  /// The host left out an event that was too large, without saying for which project. Every
  /// one is opened again, which finds it and refuses that one alone.
  private var missedAnEvent = false
  private var refusals: [String: String] = [:]
  private var lastOpening = ContinuousClock.now
  private var opening: Opening?
  private var isOpening = false
  private var pending: [UUID: Pending] = [:]
  private var lastHeard = ContinuousClock.now
  private var hasGoneSilent = false
  /// Projects that are not opened on the connection until the host has answered for them on
  /// another one. An open that hangs holds up whatever is sent after it.
  private var doubtful: Set<String> = []
  private var questions: [String: Task<Void, Never>] = [:]
  private var isHeldUp = false
  private var socket: URL?

  public init(tunnel: HostTunnel, list: DelegatedProjects = DelegatedProjects()) {
    self.init(tunnel: tunnel, list: list, timing: Timing(), supplier: nil)
  }

  init(
    tunnel: HostTunnel, list: DelegatedProjects, timing: Timing = Timing(),
    supplier: HostSupplier? = nil
  ) {
    self.tunnel = tunnel
    self.list = list
    self.timing = timing
    self.supplier = supplier
    location = tunnel.location
    (updates, publish) = AsyncStream.makeStream()
  }

  // MARK: - Running

  /// Does nothing for a host that is not in the delegated list. The `remoteDaemons` ramp
  /// has no say, as for `HostTunnel`.
  public func start() async {
    guard watcher == nil else { return }
    do {
      guard try list.hosts().contains(DelegatedProjects.host(of: location)) else { return }
    } catch {
      change(to: .refused(reason: "graphcode cannot read which projects \(host) owns"))
      return
    }
    watcher = Task { [tunnel] in
      for await state in tunnel.states { await follow(state) }
    }
    await tunnel.start()
  }

  public func stop() async {
    watcher?.cancel()
    watcher = nil
    endWorker()
    await tunnel.stop()
  }

  /// Stops for a host that owns nothing any more, and tells it so first. The tunnel ends by
  /// itself within a second of the list changing, so this has to follow the change at once.
  public func retire() async {
    if isReady { await sendNames(limit: .seconds(2)) }
    await stop()
  }

  /// Opens projects added to the delegated list since the host was connected to, and tells
  /// the host which are its own now.
  public func openNewProjects() async {
    guard isReady else { return }
    dropQuestions()
    guard !isOpening else { return }
    do {
      try await openProjects()
      tellNames()
    } catch {
      // Events held for a project whose answer never came are lost with it.
      connection?.close()
    }
  }

  /// Opens a project again that the host has forgotten.
  func reopen(_ macName: String) async {
    guard await isDoneOpening() else { return }
    opened.remove(macName)
    await openNewProjects()
  }

  private func isDoneOpening() async -> Bool {
    while isReady, isOpening {
      guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return false }
    }
    return true
  }

  /// Sends the host what changed of the Mac's settings and of the templates that loops of
  /// these projects follow.
  func supply(_ graphs: @Sendable () async -> [LoopGraph]?) async {
    guard isReady else { return }
    await supplier?.refresh { await openedHere(graphs()) }
  }

  private func openedHere(_ graphs: [LoopGraph]?) -> [LoopGraph]? {
    guard isReady else { return nil }
    return graphs?.filter { opened.contains($0.project.path) }
  }

  /// Whether the host confirmed the Mac's settings, as they are now, on this very connection.
  func hasConfirmedSettings() async -> Bool {
    guard isReady, let connection, let supplier else { return false }
    let hasConfirmed = await supplier.hasConfirmedSettings()
    return hasConfirmed && isReady && self.connection === connection
  }

  // MARK: - Sending

  /// Sends one command and returns the host's answer, both under the Mac's names.
  public func send(
    _ command: DaemonCommand, limit: Duration = .seconds(30)
  ) async throws -> DaemonEvent? {
    guard isReady || isPostsOfOpenProject(command) else { throw LinkError.offline(unavailable) }
    if case .nod = command, !understood.contains(ClientCapability.nodChatV1.rawValue) {
      throw LinkError.refused(HostSupplier.tooOldForNod(host))
    }
    if case .nodModels = command, !understood.contains(ClientCapability.nodModelsV1.rawValue) {
      throw LinkError.refused(HostSupplier.tooOldForNod(host))
    }
    if let path = command.projectPath, let reason = hangs(path) { throw LinkError.refused(reason) }
    let answer = try await request(try names.translate(command, to: .host), limit: limit)
    return try answer.map { try names.translate($0, to: .mac) }
  }

  /// The app asks for a project's posts as soon as it sees its graph. They need nothing else
  /// that a connection starts with, so the projects opened after it need not delay them.
  private func isPostsOfOpenProject(_ command: DaemonCommand) -> Bool {
    guard case .mailbox(let macName, _) = command else { return false }
    return opened.contains(macName)
  }

  /// Sends one saved command, and says what became of it. The only way the outbox sends.
  ///
  /// Only `relayRefused`, or a command too large to ever send, is `refused`: that deletes it.
  /// Any other error may pass. The answer's contents do not matter, so one this Mac cannot
  /// make sense of still means the command was applied.
  public func relay(
    _ command: RelayedCommand, limit: Duration = .seconds(30)
  ) async -> RelayReply {
    guard isReady else { return .retryLater(unavailable) }
    if let reason = hangs(command.projectPath) { return .retryLater(reason) }
    do {
      _ = try await request(names.translate(.relayedCommand(command), to: .host), limit: limit)
      return .applied
    } catch {
      return HostLinkWire.relayReply(for: error)
        ?? .retryLater("\(host) does not own that project")
    }
  }

  /// Puts `.reached(id)` in `updates`. An answer comes back on another path than the events
  /// before it, so this is how the reader of both knows that it has caught up.
  public func mark(_ id: UUID) { publish.yield(.reached(id)) }

  private var unavailable: String {
    switch state {
    case .connecting, .connected: return "\(host) is not connected yet"
    case .offline(_, let reason), .refused(let reason): return reason
    }
  }

  private func request(_ command: DaemonCommand, limit: Duration) async throws -> DaemonEvent? {
    guard let connection else { throw LinkError.offline("\(host) is not connected") }
    let id = UUID()
    let frame = try JSONEncoder().encode(DaemonWireEnvelope.request(id: id, command: command))
    guard frame.count <= FramedMessageIO.v2MaxPayloadBytes else {
      throw LinkError.refusedForGood("this is too large to send to \(host)")
    }
    return try await withCheckedThrowingContinuation { continuation in
      let unanswered = LinkError.timedOut("\(host) did not answer in time")
      pending[id] = Pending(
        continuation: continuation,
        timer: Task { [weak self] in
          guard (try? await Task.sleep(for: limit)) != nil else { return }
          await self?.settle(id, .failure(unanswered))
        })
      // A frame that was not written whole is never applied.
      let unsent = LinkError.offline("the connection to \(host) was lost")
      connection.send(frame) { sent in
        guard !sent else { return }
        connection.close()
        Task { [weak self] in await self?.settle(id, .failure(unsent)) }
      }
    }
  }

  private func settle(_ id: UUID, _ result: Result<DaemonEvent?, any Error>) {
    guard let request = pending.removeValue(forKey: id) else { return }
    request.timer.cancel()
    request.continuation.resume(with: result)
  }

  // MARK: - Following the tunnel

  private func follow(_ tunnelState: HostTunnel.State) {
    switch tunnelState {
    case .idle:
      endWorker()
      markOffline("no project here belongs to \(host) any more")
    case .connecting:
      endWorker()
    case .up(let socket):
      endWorker()
      worker = Task { await serve(socket) }
    case .down(_, let problem):
      endWorker()
      markOffline(describe(problem))
    }
  }

  private func endWorker() {
    worker?.cancel()
    worker = nil
    endConnection()
  }

  private func endConnection() {
    connection?.close()
    connection = nil
    isReady = false
    opened = []
    opening = nil
    for question in questions.values { question.cancel() }
    questions = [:]
    for id in Array(pending.keys) {
      settle(
        id, .failure(LinkError.outcomeUnknown("the connection to \(host) was lost midway")))
    }
  }

  /// Connections to the host's daemon, one after another, for as long as the tunnel is up:
  /// that daemon can restart, or start for the first time, without the tunnel noticing.
  private func serve(_ socket: URL) async {
    var wait = timing.firstWait
    while !Task.isCancelled {
      var ending: Ending
      hasGoneSilent = false
      isHeldUp = false
      do {
        try await converse(over: socket)
        ending = .offline("the connection to \(host) was lost")
      } catch let known as Ending {
        ending = known
      } catch LinkError.timedOut {
        ending = .silent
      } catch let error as LinkError {
        ending = .offline(error.description)
      } catch let error as DelegatedProjects.ListError {
        ending = .refused(describe(error))
      } catch {
        ending = .offline("the connection to \(host) was lost")
      }
      guard !Task.isCancelled else { return }
      if hasGoneSilent { ending = .silent }
      if state == .connected { wait = timing.firstWait }
      endConnection()
      if isHeldUp { continue }
      switch ending {
      case .silent:
        markOffline(describe(HostTunnel.Problem.timedOut))
        await tunnel.replaceIfHung()
      case .offline(let reason): markOffline(reason)
      case .refused(let reason):
        change(to: .refused(reason: reason))
        wait = timing.longestWait
      }
      try? await Task.sleep(for: wait)
      wait = min(wait * 2, timing.longestWait)
    }
  }

  // MARK: - One connection

  private func converse(over socket: URL) async throws {
    let notRunning = Ending.offline("graphcoded is not running on \(host)")
    guard
      let dialed = await withDeadline(timing.hello, { try? HostLinkConnection(socket: socket) }),
      let connection = dialed
    else { throw notRunning }
    guard !Task.isCancelled else { return connection.close() }
    self.connection = connection
    self.socket = socket

    let clientID = self.clientID
    let answer = await withDeadline(timing.hello) {
      (try? await HostLinkWire.greet(connection, clientID: clientID)) ?? nil
    }
    guard let answer else {
      connection.close()
      throw Ending.silent
    }
    guard let answer else {
      connection.close()
      throw notRunning
    }
    publish.yield(.version(HostLinkWire.version(in: answer)))
    if let objection = HostLinkWire.objection(to: answer, from: host) {
      throw Ending.refused(objection)
    }

    lastHeard = .now
    let reader = Task { await read(connection) }
    let watch = Task { await watchForSilence(connection) }
    defer {
      connection.close()
      reader.cancel()
      watch.cancel()
    }
    refusals = [:]
    missedAnEvent = false
    understood = HostLinkWire.capabilities(in: answer)
    await supplier?.connected(capabilities: understood) {
      [weak self, timing] command in
      try await self?.supply(command, over: connection, limit: timing.open)
    }
    try await openProjects()
    guard !Task.isCancelled, self.connection === connection else { return }
    isReady = true
    change(to: .connected)
    tellNames()
    askForDoubtful()
    await reader.value
  }

  private func openProjects() async throws {
    isOpening = true
    defer {
      isOpening = false
      opening = nil
    }
    lastOpening = .now
    let known = missedAnEvent ? [] : opened
    missedAnEvent = false
    _ = try await request(announcement, limit: timing.open)
    for project in try projects()
    where !known.contains(project.macName) && !doubtful.contains(project.macName) {
      let reason: String
      do {
        try await open(project)
        refusals[project.macName] = nil
        continue
      } catch LinkError.refused(let text) {
        reason = HostLinkWire.printable(text)
      } catch let error as DelegatedProjects.ListError {
        reason = describe(error)
      }
      opening = nil
      opened.remove(project.macName)
      refuse(project.macName, reason)
    }
  }

  private func refuse(_ macName: String, _ reason: String) {
    guard refusals[macName] != reason else { return }
    refusals[macName] = reason
    publish.yield(.projectRefused(macName: macName, reason: reason))
  }

  // MARK: - A project that hangs

  /// Sends the open of one project. If only that project hangs, this connection is stuck
  /// behind it: the next one starts without it, and without those still to be opened.
  private func requestOpen(
    _ command: DaemonCommand, of project: DelegatedProject
  ) async throws -> DaemonEvent? {
    let check = Task { [socket, timing, host] in
      guard let socket, (try? await Task.sleep(for: timing.open - timing.check)) != nil
      else { return false }
      let other = await HostLinkWire.meet(socket, from: host, limit: timing.check)
      other?.close()
      return other != nil
    }
    defer { check.cancel() }
    let connection = self.connection
    do {
      return try await request(command, limit: timing.open)
    } catch let error as LinkError {
      guard case .timedOut = error, await check.value, self.connection === connection
      else { throw error }
      doubtful.formUnion(try projects().map(\.macName).filter { !opened.contains($0) })
      doubtful.insert(project.macName)
      isHeldUp = true
      if state == .connected { change(to: .connecting) }
      refuse(project.macName, isHanging(project.macName))
      throw error
    }
  }

  /// One question for each project, which stays open until it is answered: the host's daemon
  /// goes on working on one that was given up.
  private func askForDoubtful() {
    guard isReady, let connection, let socket, let listed = try? projects() else { return }
    for project in listed where doubtful.contains(project.macName) {
      let name = project.macName
      guard questions[name] == nil, questions.count < Self.mostQuestions,
        let path = project.hostName ?? RemoteProjectLocation.parse(projectPath: name)?.remotePath
      else { continue }
      questions[name] = Task { [weak self, timing, host] in
        while !Task.isCancelled {
          let naming = Task { [weak self] in
            guard (try? await Task.sleep(for: timing.hello)) != nil else { return }
            await self?.nameHanging(name)
          }
          let other = await HostLinkWire.meet(socket, from: host, limit: timing.hello)
          let isAnswered = await other?.answers(.openProject(path: path)) ?? false
          naming.cancel()
          if isAnswered { break }
          try? await Task.sleep(for: timing.retryRefused)
        }
        guard !Task.isCancelled else { return }
        await self?.join(name, over: connection)
      }
    }
  }

  private func nameHanging(_ macName: String) {
    guard doubtful.contains(macName) else { return }
    refuse(macName, isHanging(macName))
  }

  private func join(_ macName: String, over connection: HostLinkConnection) async {
    guard self.connection === connection else { return }
    doubtful.remove(macName)
    questions[macName] = nil
    guard await isDoneOpening() else { return }
    if !opened.contains(macName) { await openNewProjects() }
    if self.connection === connection, opened.contains(macName) {
      publish.yield(.projectJoined(macName: macName))
    }
  }

  /// Those of projects that are no longer in the list.
  private func dropQuestions() {
    guard let listed = try? projects().map(\.macName) else { return }
    for name in doubtful.subtracting(listed) {
      doubtful.remove(name)
      questions.removeValue(forKey: name)?.cancel()
    }
    askForDoubtful()
  }

  private func hangs(_ path: String) -> String? {
    let name = ProjectRegistry.canonicalize(path)
    guard doubtful.contains(where: { ProjectRegistry.canonicalize($0) == name })
    else { return nil }
    return isHanging(path)
  }

  private func isHanging(_ macName: String) -> String {
    let folder = RemoteProjectLocation.parse(projectPath: macName)?.remotePath ?? macName
    return "\(host) does not answer for \(folder), but it does for others. The project is "
      + "opened as soon as it answers"
  }

  private func supply(
    _ command: DaemonCommand, over connection: HostLinkConnection, limit: Duration
  ) async throws {
    guard self.connection === connection else {
      throw LinkError.offline("the connection to \(host) was lost")
    }
    _ = try await request(try names.translate(command, to: .host), limit: limit)
  }

  /// The host works without them, so nothing waits for the answer.
  private func tellNames() {
    Task { [weak self, timing] in await self?.sendNames(limit: timing.open) }
  }

  private func sendNames(limit: Duration) async {
    guard let pairs = try? list.names(onHost: DelegatedProjects.host(of: location)).pairs
    else { return }
    do {
      _ = try await request(.nameProjects(pairs), limit: limit)
    } catch {
      DaemonLog.shared.record("host-link", [("names-not-taken", "\(error)")])
    }
  }

  private var announcement: DaemonCommand {
    .announce(capabilities: [
      ClientCapability.nodesChanged.rawValue, ClientCapability.relayV1.rawValue,
    ])
  }

  /// The path in the answer is the host's name for the project from the first open on.
  ///
  /// The answer's graph is the oldest thing known about the project, so whatever arrived
  /// before it is published after it.
  private func open(_ project: DelegatedProject) async throws {
    guard let remotePath = RemoteProjectLocation.parse(projectPath: project.macName)?.remotePath
    else { throw DelegatedProjects.ListError.invalidMacName(project.macName) }
    let path = project.hostName ?? remotePath
    opening = Opening(hostName: project.hostName)
    let connection = self.connection
    let answer = try await requestOpen(.openProject(path: path), of: project)
    guard self.connection === connection else {
      throw LinkError.offline("the connection to \(host) was lost")
    }
    guard case .graphChanged(let graph) = answer else {
      throw LinkError.refused("\(host) did not return the project")
    }
    let hostName = graph.project.path
    // The host answers for a folder inside a project it knows with that project.
    guard !path.hasPrefix(hostName + "/") else {
      throw LinkError.refused("on \(host) this folder is part of the project \(hostName)")
    }
    if let known = project.hostName {
      guard known == hostName else {
        throw LinkError.refused("\(host) now calls this project \(hostName), not \(known)")
      }
    } else {
      try list.recordHostName(hostName, forMacName: project.macName)
    }
    names = try list.names(onHost: DelegatedProjects.host(of: location))
    let held = opening?.held ?? []
    opening = nil
    opened.insert(project.macName)
    for event in [.graphChanged(graph)] + held { show(event) }
  }

  private func read(_ connection: HostLinkConnection) async {
    while let data = try? await connection.receive() {
      guard self.connection === connection else { return }
      lastHeard = .now
      guard let envelope = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data),
        (try? envelope.validated()) != nil
      else {
        // Something newer than this build. The rest of the stream is still good.
        DaemonLog.shared.record("host-link", [("undecodable", String(data.count))])
        continue
      }
      switch envelope.kind {
      case .response, .error:
        if let answer = HostLinkWire.answer(in: envelope, from: host) {
          settle(answer.id, answer.result)
        } else if HostLinkWire.isTooLarge(envelope) {
          missedAnEvent = true
        }
      case .event:
        if let event = envelope.event { receive(event) }
      case .hello, .request:
        continue
      }
    }
    if self.connection === connection { endConnection() }
  }

  private func receive(_ event: DaemonEvent) {
    if let current = opening, let path = event.projectPath,
      path == current.hostName || names.macName(forHostName: path) == nil
    {
      // A gap would leave the graph wrong until the next connection, so have that now.
      if current.held.count < 256 { opening?.held.append(event) } else { connection?.close() }
      return
    }
    show(event)
  }

  /// Only what is about a project this host was given. Its quick chats, its own global
  /// graph and its list of folders are not the Mac's to show.
  private func show(_ event: DaemonEvent) {
    guard let path = event.projectPath, let macName = names.macName(forHostName: path),
      opened.contains(macName), let translated = try? names.translate(event, to: .mac)
    else { return }
    publish.yield(.event(translated))
  }

  /// ssh notices a network that has gone. This notices an ssh, or a daemon, that is still
  /// there and has stopped.
  private func watchForSilence(_ connection: HostLinkConnection) async {
    while (try? await Task.sleep(for: timing.ping)) != nil {
      guard self.connection === connection else { return }
      let quiet = ContinuousClock.now - lastHeard
      if quiet >= timing.silence {
        DaemonLog.shared.record("host-link", [("silent", "reconnecting")])
        hasGoneSilent = true
        endConnection()
        return
      }
      if (missedAnEvent && refusals.isEmpty)
        || ContinuousClock.now - lastOpening >= timing.retryRefused
      {
        await openNewProjects()
      }
      if quiet >= timing.ping {
        Task { _ = try? await request(announcement, limit: timing.silence) }
      }
    }
  }

  // MARK: - Words

  private var host: String { location.host }

  private func projects() throws -> [DelegatedProject] {
    let host = DelegatedProjects.host(of: location)
    return try list.load().filter { $0.host == host }
  }

  private func markOffline(_ reason: String) {
    if case .offline(let since, _) = state {
      change(to: .offline(since: since, reason: reason))
    } else {
      change(to: .offline(since: Date(), reason: reason))
    }
  }

  private func change(to next: State) {
    guard state != next else { return }
    state = next
    publish.yield(.state(next))
  }

  private func describe(_ problem: HostTunnel.Problem) -> String {
    switch problem {
    case .unreachable(let words):
      return words.isEmpty ? "\(host) cannot be reached" : "\(host) cannot be reached: \(words)"
    case .timedOut: return "\(host) did not answer in time"
    case .codespaceStopped: return "the codespace \(host) is stopped"
    case .hubTaken(let id):
      let directory = list.fileURL.deletingLastPathComponent()
      return HostWorkspaces(besides: directory).whoHolds(host, id, asking: directory)
    case .forwarderRunning:
      return "graphcode's older kind of connection to \(host) is still open. If this lasts, an "
        + "older graphcode app is running on this Mac: quit it, or update it"
    case .listUnreadable: return "graphcode cannot read which projects \(host) owns"
    case .unusablePath:
      return "the home folder on \(host), or graphcode's folder here, has a name ssh cannot "
        + "forward"
    }
  }

  private func describe(_ error: DelegatedProjects.ListError) -> String {
    switch error {
    case .conflict(let path): return "another project already leads to \(path) on \(host)"
    case .invalidHostName: return "\(host) returned a path graphcode cannot use"
    case .damaged, .invalidMacName, .unknownProject:
      return "graphcode cannot read which projects \(host) owns"
    }
  }
}

extension DaemonEvent {
  /// The project an event is about, as its sender names it.
  fileprivate var projectPath: String? {
    switch self {
    case .graphChanged(let graph): return graph.project.path
    case .nodesChanged(let path, _, _), .mailbox(let path, _): return path
    case .recentProjectsListed, .quickChatsListed, .quickChatChanged, .quickChatDeleted,
      .quickChatActivity, .errorOccurred, .handover, .hostsChanged, .reply, .nod, .nodModels:
      return nil
    }
  }
}
