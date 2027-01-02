import Foundation
import MailroomKit

public struct ProjectRegistryCommandResult: Equatable, Sendable {
  public let response: DaemonEvent?
  public let error: String?
  /// A successful command may intentionally have no response payload (for example,
  /// `.forgetProject`). The daemon uses this bit to distinguish that outcome from an
  /// internal routing failure.
  public let succeeded: Bool
  /// What a v2 client is told `error` means.
  public let errorCode: DaemonWireErrorCode
  /// Refused before any store saw the command, so none has told its clients.
  var isHeld = false
  /// `error` is that the machine which was to do it did not say whether it did.
  var isUnknown = false

  var reply: OwnReply {
    if let error { return .refused(error, isUnknown: isUnknown ? true : nil) }
    guard case .graphChanged(let graph) = response else { return .accepted(waitsForHost: nil) }
    return .accepted(waitsForHost: graph.waitsForHost)
  }

  static func unknown(_ reason: String) -> Self {
    var result = Self(error: reason)
    result.isUnknown = true
    return result
  }

  public init(
    response: DaemonEvent? = nil,
    error: String? = nil,
    succeeded: Bool? = nil,
    errorCode: DaemonWireErrorCode = .requestFailed
  ) {
    self.errorCode = errorCode
    self.response = response
    self.error = error
    self.succeeded = succeeded ?? (error == nil)
  }
}

/// Owns every open project's `GraphStore`, keyed by canonicalized folder path — this is
/// what `graphcoded` instantiates instead of a single bare `GraphStore` from Phase 4 on
/// (see docs/07-roadmap.md#phase-4--projects). Multi-project routing lives entirely
/// here: `GraphStore` itself still only ever handles one graph and has no idea this
/// layer exists.
///
/// One connection (one socket, one `graphcode.app` instance) can have any number of
/// projects open at once — the sidebar shows every folder the app has opened, not just
/// the most recent one (see docs/07-roadmap.md's Projects phase follow-up). `.openProject`
/// *adds* to the connection's joined-project set rather than replacing it;
/// `connectionProjectPaths` tracks that set so a full disconnect can detach from every
/// joined `GraphStore`, not just one.
///
/// The open set is shared, not per-connection: whoever opens a folder — the app, the CLI,
/// an editor plugin driving the CLI — adds it for everyone, so every attached sidebar is
/// joined to it there and then (`joinSidebars`) instead of finding out at its next launch.
///
/// The registry also owns which projects the sidebar should show on next launch, kept in
/// `open-projects.json` separately from the recents index. That separation is what gives
/// the sidebar's context menu three distinct verbs: `.closeProject` drops a project from
/// the open set only, `.forgetProject` also removes it from recents, and
/// `.deleteProjectGraph` additionally discards its saved loops.
public actor ProjectRegistry {
  private let persistence: ProjectPersistence
  /// Writes graphs off the store's actor — see `GraphWriter`. `nonisolated` so the
  /// daemon can flush it from a signal handler without an actor hop.
  private nonisolated let writer: GraphWriter
  /// For tests that read the file straight after a command: every save is flushed
  /// before the store's turn ends, so the disk is exactly what the store holds.
  private let persistsSynchronously: Bool
  private nonisolated let hostedGraphs: HostedGraphs
  private nonisolated let ownership: OwnershipCheck
  private nonisolated let holds: HandoverHolds
  private nonisolated let gate: HandoverGate
  private let quickChatStore: QuickChatStore
  private let platformPaths: any PlatformPaths
  private let replayStore: DaemonReplayStore
  private var stores: [String: GraphStore] = [:]
  private var connections: [UUID: DaemonConnectionChannel] = [:]
  private var connectionProjectPaths: [UUID: Set<String>] = [:]
  /// Connections that asked for the whole open set (`.restoreOpenProjects`) rather than
  /// one named project — see `sidebarSubscribers`.
  private var sidebarConnections: Set<UUID> = []
  /// Remote projects removed while their store stays in memory. They no longer count as
  /// using their host, and the liveness sweep skips them (`releaseHost`).
  private var removedRemotePaths: Set<String> = []
  private let releaseRemoteHost: (@Sendable (RemoteProjectLocation) async -> Void)?
  private let admitRemoteHost: (@Sendable (RemoteProjectLocation) async -> Void)?
  private let onRemoteOpened: (@Sendable (RemoteProjectLocation) -> Void)?
  private let ensureSession: (@Sendable (LoopNode, String?) -> Void)?
  private let restoreRebootedSessions: (@Sendable ([LoopNode], String) async -> Void)?
  private var recoverSession = CLISessionBackend.recoverSession
  private var observeSessions: @Sendable (Set<UUID>) async -> [UUID: SessionLedger.Observation] =
    ZmxSessionLauncher.observeSessions
  private var sessionEnding: @Sendable (UUID) async -> SessionEnding = SessionEnding.of
  private let persistenceDirectory: URL
  private let startFailuresID = UUID()
  private let terminateSession: (@Sendable (LoopNode, String?) -> Void)?
  private let restartSession: (@Sendable (LoopNode, String?) async -> Bool)?
  private let startQuickChat:
    (@Sendable (LoopNode, String?) async -> Result<CLISessionStartOutcome, CLISessionError>)?
  private let terminateQuickChat:
    (@Sendable (LoopNode, String?) async -> Result<Void, CLISessionError>)?
  private var chatPresence: [UUID: PresenceReading] = [:]
  private let quickChatExists: (@Sendable (LoopNode, String?) async -> Bool)?
  private let enumerateQuickChatSessions: (@Sendable () async -> [UUID])?
  private let evaluatePredicate: (@Sendable (ShellPredicate) async -> Bool)?
  private let checkPredicate: (@Sendable (ShellPredicate) async -> PredicateOutcome?)?
  private let deliverMessage: (@Sendable (LoopNode, String, String?) async -> MessageDelivery)?
  private let deliverHeartbeat: (@Sendable (LoopNode, String, String?) async -> MessageDelivery?)?
  private let awaitRenameWindow: (@Sendable (LoopNode, String?) async -> Bool)?
  private let captureScript: (@Sendable (ShellPredicate) async -> String?)?
  private let readUsage: (@Sendable (LoopNode, String?) async -> UsageSample?)?
  private let readGoalVerdict: (@Sendable (LoopNode, String?) async -> GoalVerdict?)?
  private let readActivity: (@Sendable (LoopNode, String?) async -> String?)?
  private let readSummary: (@Sendable (LoopNode, String?) async -> SummaryReading?)?
  private let readSessionTitle: (@Sendable (LoopNode, String?) async -> String?)?
  private let readCurrentSessionTitle: (@Sendable (LoopNode, String?) -> String?)?
  private let readPresence: (@Sendable (LoopNode, String?) async -> PresenceReading)?
  private let sessionAlive: (@Sendable (LoopNode, String?) async -> Bool)?
  private let sessionLiveness: (@Sendable (LoopNode, String?) async -> SessionLiveness)?
  private let composeBoard:
    (@Sendable (LoopNode, LoopSummary, String?, String?) async -> SummaryBoard?)?
  /// Non-nil only while at least one client is attached — see `startPresencePolling`.
  private var presencePoller: Task<Void, Never>?
  /// Runs only while the sleep assertion is held — see `refreshAwakeAssertion`.
  private var awakeRecheck: Task<Void, Never>?

  private var quickChatCare: Task<Void, Never>?
  private var quickChatsCaredFor: ContinuousClock.Instant?
  private var quickChatBeingStarted: (id: UUID, start: Task<Void, Never>)?
  private var quickChatsBeingDeleted: Set<UUID> = []

  /// Quick Chats are session-backed records too. Reusing the GraphStore launcher
  /// closures keeps their zmx identity stable (the chat UUID is the LoopNode UUID)
  /// without inventing a second session protocol.
  private func quickChatNode(_ chat: QuickChat) -> LoopNode {
    LoopNode(
      id: chat.id,
      title: chat.title,
      // The one type that opens with nothing said, unless the person wrote it.
      loopType: .sketch,
      backend: chat.backend,
      nodPick: chat.nodPick,
      state: .idle,
      createdAt: chat.createdAt)
  }

  private func ensureQuickChatSession(_ chat: QuickChat) async -> Result<
    CLISessionStartOutcome, CLISessionError
  > {
    guard let startQuickChat else { return .failure(.unavailable("session launcher unavailable")) }
    return await startQuickChat(quickChatNode(chat), nil)
  }

  private func terminateQuickChatSession(_ chat: QuickChat) async -> Result<Void, CLISessionError> {
    guard let terminateQuickChat else {
      return .failure(.unavailable("session launcher unavailable"))
    }
    return await terminateQuickChat(quickChatNode(chat), nil)
  }

  /// These default to the real `ZmxSessionLauncher`/`ShellPredicateEvaluator` closures —
  /// every `GraphStore` this registry creates gets them, so an unattended node's session
  /// is (re)started as soon as its project's graph is loaded, torn down when the node is
  /// deleted, and a goal's stop condition is polled while it runs. Tests pass their own
  /// closures, or `nil` to touch no real sessions or subprocesses at all.
  public init(
    persistenceDirectory: URL,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value,
    replayStore: DaemonReplayStore = DaemonReplayStore(),
    ensureSession: (@Sendable (LoopNode, String?) -> Void)? = CLISessionBackend.ensureSession,
    restoreRebootedSessions: (@Sendable ([LoopNode], String) async -> Void)? =
      CLISessionBackend.restoreRebootedSessions,
    terminateSession: (@Sendable (LoopNode, String?) -> Void)? =
      CLISessionBackend.terminateSession,
    restartSession: (@Sendable (LoopNode, String?) async -> Bool)? =
      CLISessionBackend.restartSession,
    evaluatePredicate: (@Sendable (ShellPredicate) async -> Bool)? = ShellPredicateEvaluator
      .evaluate,
    checkPredicate: (@Sendable (ShellPredicate) async -> PredicateOutcome?)? =
      ShellPredicateEvaluator.check,
    deliverMessage: (@Sendable (LoopNode, String, String?) async -> MessageDelivery)? =
      CLISessionBackend.deliverMessage,
    deliverHeartbeat: (@Sendable (LoopNode, String, String?) async -> MessageDelivery?)? =
      CLISessionBackend.deliverHeartbeat,
    awaitRenameWindow: (@Sendable (LoopNode, String?) async -> Bool)? =
      CLISessionBackend.awaitRenameWindow,
    captureScript: (@Sendable (ShellPredicate) async -> String?)? = ShellPredicateEvaluator.capture,
    readUsage: (@Sendable (LoopNode, String?) async -> UsageSample?)? =
      CLISessionBackend.readUsage,
    readGoalVerdict: (@Sendable (LoopNode, String?) async -> GoalVerdict?)? =
      CLISessionBackend.readGoalVerdict,
    readActivity: (@Sendable (LoopNode, String?) async -> String?)? =
      CLISessionBackend.readActivity,
    readSummary: (@Sendable (LoopNode, String?) async -> SummaryReading?)? =
      CLISessionBackend.readSummary,
    readSessionTitle: (@Sendable (LoopNode, String?) async -> String?)? =
      CLISessionBackend.readSessionTitle,
    readCurrentSessionTitle: (@Sendable (LoopNode, String?) -> String?)? =
      CLISessionBackend.readCurrentSessionTitle,
    readPresence: (@Sendable (LoopNode, String?) async -> PresenceReading)? =
      CLISessionBackend.readPresence,
    sessionAlive: (@Sendable (LoopNode, String?) async -> Bool)? = CLISessionBackend.sessionAlive,
    // Nil on purpose, unlike `sessionAlive`: a registry given only a `sessionAlive` stub must
    // not reach the real zmx for the three-way answer. The daemon passes
    // `CLISessionBackend.sessionLiveness`; without it a store derives live/absent from
    // `sessionAlive` and never sees `.unknown`.
    sessionLiveness: (@Sendable (LoopNode, String?) async -> SessionLiveness)? = nil,
    composeBoard: (@Sendable (LoopNode, LoopSummary, String?, String?) async -> SummaryBoard?)? =
      CLISessionBackend.composeBoard,
    reapCondemnedSessions: Bool = false,
    persistsSynchronously: Bool = false,
    startQuickChat: (
      @Sendable (LoopNode, String?) async -> Result<CLISessionStartOutcome, CLISessionError>
    )? = nil,
    terminateQuickChat: (@Sendable (LoopNode, String?) async -> Result<Void, CLISessionError>)? =
      nil,
    quickChatExists: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    enumerateQuickChatSessions: (@Sendable () async -> [UUID])? = nil,
    releaseRemoteHost: (@Sendable (RemoteProjectLocation) async -> Void)? = {
      await RemoteSocketForwarder.shared.release($0)
    },
    admitRemoteHost: (@Sendable (RemoteProjectLocation) async -> Void)? = {
      await RemoteSocketForwarder.shared.admit($0)
    },
    // Nil like `sessionLiveness`: only the daemon may dial a host for this.
    askOwner: (@Sendable (RemoteProjectLocation, Int?) async -> Bool?)? = nil,
    onRemoteOpened: (@Sendable (RemoteProjectLocation) -> Void)? = nil
  ) {
    ownership = OwnershipCheck(directory: persistenceDirectory, ask: askOwner)
    let holds = HandoverHolds(supportDirectory: persistenceDirectory)
    self.holds = holds
    gate = HandoverGate(supportDirectory: persistenceDirectory) { holds.reason($0) }
    self.releaseRemoteHost = releaseRemoteHost
    self.admitRemoteHost = admitRemoteHost
    self.onRemoteOpened = onRemoteOpened
    self.platformPaths = platformPaths
    self.persistenceDirectory = persistenceDirectory
    persistence = ProjectPersistence(
      baseDirectory: persistenceDirectory, platformPaths: platformPaths)
    #if os(Windows)
      // Windows-only: the temp name shape is proven for swift-corelibs Windows Foundation;
      // macOS Foundation names are unverified, so macOS behavior is unchanged.
      persistence.sweepAbandonedTempFiles()
    #endif
    let delegated = DelegatedProjects(directory: persistenceDirectory)
    writer = GraphWriter(persistence: persistence) { [ownership] path in
      switch ProjectHub.owner(of: path, in: delegated) {
      case .mac: return ownership.right(toWrite: path)
      case .host: return .gone
      case .unknown: return .unknown
      }
    }
    hostedGraphs = HostedGraphs(directory: persistenceDirectory)
    self.persistsSynchronously = persistsSynchronously
    quickChatStore = QuickChatStore(baseDirectory: persistenceDirectory)
    self.replayStore = replayStore
    self.ensureSession = ensureSession
    self.restoreRebootedSessions = restoreRebootedSessions
    self.terminateSession = terminateSession
    self.restartSession = restartSession
    self.evaluatePredicate = evaluatePredicate
    self.checkPredicate = checkPredicate
    self.deliverMessage = deliverMessage
    self.deliverHeartbeat = deliverHeartbeat
    self.awaitRenameWindow = awaitRenameWindow
    self.captureScript = captureScript
    self.readUsage = readUsage
    self.readGoalVerdict = readGoalVerdict
    self.readActivity = readActivity
    self.readSummary = readSummary
    self.readSessionTitle = readSessionTitle
    self.readCurrentSessionTitle = readCurrentSessionTitle
    self.readPresence = readPresence
    self.sessionAlive = sessionAlive
    self.sessionLiveness = sessionLiveness
    self.composeBoard = composeBoard
    self.startQuickChat =
      startQuickChat ?? { node, path in
        let result = await CLISessionBackend.backend(for: node).startResult(node, path)
        if case .success = result { QuickChatSessionRegistry.markLive(node.id) }
        return result
      }
    self.terminateQuickChat =
      terminateQuickChat ?? { node, path in
        let result = await CLISessionBackend.backend(for: node).terminateResult(node, path)
        if case .success = result { QuickChatSessionRegistry.remove(node.id) }
        return result
      }
    self.quickChatExists =
      quickChatExists ?? { node, path in
        await CLISessionBackend.backend(for: node).exists(node, path)
      }
    self.enumerateQuickChatSessions =
      enumerateQuickChatSessions ?? {
        await CLISessionBackend.backend(for: .init(title: "", backend: .claudeCode)).enumerate()
      }
    // The reap half of the two-phase kill (`CondemnedSessions`): once at startup, for a
    // delete whose daemon died between condemning a session and confirming it dead, and
    // then on a timer for kills `zmx` failed transiently. This is explicit rather than
    // inferred from injected session closures: tests commonly provide non-nil stubs and
    // must never touch the user's real zmx.
    if reapCondemnedSessions {
      condemnedReaper = Task {
        await ZmxSessionLauncher.reapCondemnedSessions()
        while !Task.isCancelled {
          try? await Task.sleep(for: Self.condemnedReapInterval)
          guard !Task.isCancelled else { return }
          await ZmxSessionLauncher.reapCondemnedSessions()
        }
      }
    }
    StartFailures.shared.listen(startFailuresID) { [weak self] nodeID, report in
      await self?.noteStart(nodeID, report)
    }
  }

  private func noteStart(_ nodeID: UUID, _ report: StartReport) async {
    if report == .took { await noteRunning(nodeID) }
    for store in stores.values where await store.graph.nodes[id: nodeID] != nil {
      await store.noteStart(nodeID, report)
    }
  }

  /// A session can crash before the first look at it, and one never seen is not missed.
  private func noteRunning(_ nodeID: UUID) async {
    startedDuringLook.insert(nodeID)
    for (path, store) in stores where RemoteProjectLocation.parse(projectPath: path) == nil {
      guard await store.unattendedLoopIDs.contains(nodeID) else { continue }
      ledger?.noteRunning(nodeID)
    }
  }

  /// One chat after another, so an update does not start them all at once.
  static let chatRenewalInterval: Duration = .seconds(30)

  private func startChatRenewal() {
    guard chatRenewer == nil, restartSession != nil else { return }
    chatRenewer = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.chatRenewalInterval)
        guard !Task.isCancelled else { return }
        await self?.renewNextChat()
      }
    }
  }

  private func renewNextChat() async {
    for store in stores.values where await store.renewNextChat() { return }
  }

  private var isEnding = false

  /// Before `flushPersistence`, for a daemon that was told to end. See `GraphStore.prepareToEnd`.
  public func prepareToEnd(within limit: Duration) async {
    isEnding = true
    await withTaskGroup(of: Void.self) { group in
      for store in stores.values {
        group.addTask { await store.prepareToEnd(within: limit) }
      }
    }
  }

  /// Waits for every queued save — the daemon's last act on its way out, so a change
  /// applied a moment before `SIGTERM` is on disk when launchd restarts it.
  public nonisolated func flushPersistence() {
    writer.flush()
    hostedGraphs.flush()
  }

  // MARK: - Connections

  /// What each connection announced it can read — see `DaemonCommand.announce`. Kept
  /// here, per connection, and handed to every store the connection joins, before or
  /// after the announcement arrives.
  private var connectionCapabilities: [UUID: Set<String>] = [:]
  private var closingProjectPaths: Set<String> = []
  private var relayReceiver: RelayReceiver?
  private var relayLedger: RelayLedger?
  private final class TransferOpen {
    let lease = ProjectTransferLease()
    var inFlight = 0
    var committed = false
  }
  private var transferOpens: [String: TransferOpen] = [:]
  private var makeHostLink: ProjectHub.MakeLink?
  /// Test seam: this Mac's workspaces.
  private var workspaces: [Workspace]?
  /// Projects a daemon on another machine owns. None of them has a store here.
  private lazy var hub: ProjectHub = ProjectHub(
    directory: persistenceDirectory, graphs: hostedGraphs, replayStore: replayStore,
    makeLink: makeHostLink,
    onConnectionFailure: { [weak self] id in Task { await self?.removeConnection(id) } },
    onRefused: { [weak self] command, reason in await self?.tellSender(of: command, reason) },
    onChange: { [weak self] in Task { await self?.hostBoard.changed() } },
    onAnswer: { [weak self] in await self?.handoverDesk.hostAnswered($0, version: $1) },
    onAway: { [weak self] in await self?.handoverDesk.hostWentAway($0) })
  /// Updates that nobody asked for, by host.
  private var hostUpdates: [String: HostStatus.Update] = [:]
  private lazy var hostBoard: HostBoard = HostBoard(
    read: { [weak self] in await self?.hostStatuses() ?? [] },
    send: { [weak self] in await self?.show(.hostsChanged($0), to: $1) ?? false })
  /// The last command each v1 client sent to a project on another machine.
  private var hostedTails: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
  private var hostedProjects: [String: HostedProject] = [:]

  private lazy var handoverDesk = HandoverDesk { [weak self] event, id in
    await self?.show(.handover(event), to: id) ?? false
  }

  private func show(_ event: DaemonEvent, to id: UUID) async -> Bool {
    guard connections[id] != nil else { return false }
    await send(event, to: id)
    return true
  }

  public func connectHandover(
    _ make: @Sendable (@escaping @Sendable (HandoverProgress) async -> Void) -> any HandoverService
  ) async {
    await handoverDesk.connect(make)
  }
  /// On a host, the way to what this machine does not own.
  private lazy var gateway = HubGateway(
    directory: persistenceDirectory, graphs: hostedGraphs,
    ownsAnything: { [arrivals] in !arrivals.allOwned().isEmpty },
    applyHere: { [weak self] in await self?.applyHere($0) },
    onRefused: { [weak self] command, reason in await self?.tellSender(of: command, reason) })
  private lazy var hubNames = HubNames(directory: persistenceDirectory)
  private lazy var arrivals = HandoverArrivals(supportDirectory: persistenceDirectory)
  /// When this daemon first held back messages for a project that had just arrived.
  private var heldSince: [String: ContinuousClock.Instant] = [:]
  private var settling: Set<String> = []
  /// Why the held messages of an arrived project are not through yet, as last reported.
  private var settlingTrouble: [String: String] = [:]
  private var hubPass = 0
  /// Projects whose store was given up because the other side owns them (`OwnershipCheck`).
  private var letGoPaths: Set<String> = []
  /// Projects whose store was given up by `freeze`.
  private var settledPaths: Set<String> = []
  /// Projects whose held messages are being handed to their store.
  private var releasing: Set<String> = []
  private var thawClock = HandoverThawClock()
  private var isFollowingHandovers = false
  private var unreadableOwned: Set<String> = []
  /// Raises a project's ownership number for this host, if it still is the one given.
  private var raiseNumber: @Sendable (_ project: String, _ number: Int) async -> Bool = {
    let answer = await HostSetupScript.runHere(
      ["raise", $0, "host", String($1), UUID().uuidString], limit: .seconds(60))
    return answer?.isDone == true
  }

  public func addConnection(
    id: UUID,
    connection: any DaemonConnection,
    mode: DaemonProtocolMode = .v1,
    clientID: UUID? = nil,
    subscription: DaemonWireSubscription? = nil,
    replayStore: DaemonReplayStore? = nil
  ) async {
    let channel = DaemonConnectionChannel(
      connection: connection, mode: mode, clientID: clientID,
      subscription: subscription, replayStore: replayStore ?? self.replayStore)
    await addConnection(id: id, channel: channel)
  }

  public func addConnection(id: UUID, channel: DaemonConnectionChannel) async {
    connections[id] = channel
    careForQuickChats()
    startPresencePolling()
  }

  /// Reattaches every persisted chat and ends sessions no chat owns. Beside the connection:
  /// each command of the CLI is one, and this asks `zmx`, which can take many seconds.
  private func careForQuickChats() {
    guard quickChatCare == nil, Self.isQuickChatCareDue(last: quickChatsCaredFor) else { return }
    quickChatCare = Task {
      await quickChatRound()
      quickChatsCaredFor = .now
      quickChatCare = nil
    }
  }

  static func isQuickChatCareDue(
    last: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now
  ) -> Bool {
    last.map { now - $0 >= .seconds(300) } ?? true
  }

  private func quickChatRound() async {
    try? quickChatStore.noteUseOfUndated()
    for chat in savedQuickChats() ?? [] where chat.isKeptRunning() {
      guard savedQuickChats()?.contains(where: { $0.id == chat.id }) == true,
        !quickChatsBeingDeleted.contains(chat.id)
      else { continue }
      let start = Task { _ = await ensureQuickChatSession(chat) }
      quickChatBeingStarted = (chat.id, start)
      await start.value
      quickChatBeingStarted = nil
    }
    guard quickChatOwners() != nil else { return }
    for orphan in await enumerateQuickChatSessions?() ?? [] {
      // Asked again for each: a chat may have been created since, and a file that cannot be
      // read says nothing about who owns a session.
      guard let owners = quickChatOwners() else { return }
      if owners.contains(orphan) { continue }
      _ = await terminateQuickChatSession(
        QuickChat(id: orphan, title: "orphan", backend: .claudeCode))
    }
  }

  /// Waits for the round's start of this one chat, if it is under way.
  private func quickChatStarted(_ id: UUID) async {
    if let quickChatBeingStarted, quickChatBeingStarted.id == id {
      await quickChatBeingStarted.start.value
    }
  }

  private func quickChatOwners() -> Set<UUID>? { (try? quickChatStore.sessionOwners()) ?? nil }

  private func savedQuickChats() -> [QuickChat]? {
    guard case .loaded(let chats) = try? quickChatStore.loadResult() else { return nil }
    return chats
  }

  #if canImport(Darwin) || canImport(Glibc)
    /// Compatibility seam for existing macOS callers; the registry stores only the
    /// channel abstraction after this boundary.
    public func addConnection(id: UUID, fileDescriptor: Int32) async {
      let connection: any DaemonConnection =
        RemoteDaemons.isServing
        ? BufferedUnixSocketConnection(
          id: id, fileDescriptor: fileDescriptor, closesDescriptorOnClose: true)
        : UnixSocketConnection(
          id: id, fileDescriptor: fileDescriptor, bufferedWrites: true)
      await addConnection(id: id, connection: connection)
    }
  #endif

  public func removeConnection(_ id: UUID) async {
    if RemoteDaemons.isHost(directory: persistenceDirectory) { await gateway.leave(id) }
    if RemoteDaemons.isServing {
      sidebarConnections.remove(id)
      let channel = connections.removeValue(forKey: id)
      connectionCapabilities.removeValue(forKey: id)
      while let path = connectionProjectPaths[id]?.first {
        connectionProjectPaths[id]?.remove(path)
        await hostedProjects[path]?.leave(id)
        guard let store = stores[path] else { continue }
        await store.removeConnection(id)
      }
      connectionProjectPaths.removeValue(forKey: id)
      if connections.isEmpty { stopPresencePolling() }
      try? await channel?.close()
      return
    }
    for path in connectionProjectPaths[id] ?? [] {
      guard let store = stores[path] else { continue }
      await store.removeConnection(id)
    }
    let channel = connections.removeValue(forKey: id)
    connectionProjectPaths.removeValue(forKey: id)
    connectionCapabilities.removeValue(forKey: id)
    sidebarConnections.remove(id)
    if connections.isEmpty { stopPresencePolling() }
    try? await channel?.close()
  }

  // MARK: - Presence polling

  /// How often a live session is asked what it is doing.
  ///
  /// The trade is plain: this is the lag between a loop finishing its turn and its card
  /// admitting it, and the cost is one `zmx get` per *unresolved loop* per tick. Not per
  /// app and not per project — per loop, because `zmx` has no way to read many sessions'
  /// labels at once (`list --where k=v` is in its help but returns every session whatever
  /// you filter on, so it cannot be used to batch this).
  ///
  /// Fifteen seconds keeps active work current. Once every loaded graph has no running
  /// loops, the poll backs off to a minute: terminal input can still wake a parked session
  /// without making a canvas full of stalled or completed loops expensive to leave open.
  static let presencePollInterval: Duration = .seconds(15)
  static let idlePresencePollInterval: Duration = .seconds(60)

  static func presencePollDelay(runningLoops: Int) -> Duration {
    runningLoops > 0 ? presencePollInterval : idlePresencePollInterval
  }

  /// Whether this is a Nod loop that a person is present for, by the graph's own word.
  public func isAttendedNodChat(_ id: UUID) async -> Bool {
    for store in stores.values {
      guard let node = await store.graph.nodesAtAnyDepth.first(where: { $0.id == id }) else {
        continue
      }
      return node.backend == .nod && node.loopType != .timeBased
        && node.lineage?.kind != .compositeChild
    }
    return false
  }

  private func presencePollDelay() async -> Duration {
    // A chat in use says within seconds that it writes, or asks something.
    var running = (savedQuickChats() ?? []).count {
      Date().timeIntervalSince($0.lastUsedAt ?? .distantPast) < 3600
    }
    for store in stores.values { running += await store.runningLoopCount() }
    return Self.presencePollDelay(runningLoops: running)
  }

  /// Polling runs only while a client is attached — see `GraphStore.pollPresence` for why
  /// the same guard is repeated per store. Started by the first connection and cancelled
  /// by the last, so a daemon running loops with no app open spends nothing on this.
  private func startPresencePolling() {
    guard presencePoller == nil, readPresence != nil else { return }
    presencePoller = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        try? await Task.sleep(for: await self.presencePollDelay())
        guard !Task.isCancelled else { return }
        await self.pollPresence()
      }
    }
  }

  private func stopPresencePolling() {
    presencePoller?.cancel()
    presencePoller = nil
  }

  // MARK: - Remote liveness

  /// How often a remote project's unattended sessions are checked for existence.
  ///
  /// Local loops need no such sweep: their sessions die with the machine, and the machine
  /// coming back restarts `graphcoded`, which loads the graph and calls
  /// `ensureUnattendedSessions`. A *remote* host reboots — a Codespace stops on idle and
  /// starts again — without this daemon restarting at all, so that one call site never
  /// fires and every loop on that host stays dead until the app is relaunched.
  ///
  /// Unlike the presence poll this runs with no client attached, because a loop being
  /// alive matters when nobody is watching and a reading does not. On a healthy tick the
  /// dial is a bare `zmx get` — `remoteEnsureInvocation` keeps the hooks write and the
  /// file delivery behind that check precisely so this can be cheap — multiplexed onto
  /// the host's existing `ControlMaster` connection.
  ///
  /// A codespace is swept on every `codespaceSweepTicks`th tick only: any of its dials can
  /// fall back to gh and spend the human's Codespaces API quota (issue #480).
  static let remoteLivenessSweepInterval: Duration = .seconds(30)
  static let codespaceSweepTicks = 2
  static let ownerSweepTicks = 4

  /// Generous next to the remote sweep's interval: on a healthy machine the condemned
  /// list is empty and a tick is one file read, but a tick that finds work spawns
  /// processes, and a session that survived three confirmed kill attempts is not going
  /// to die to a faster clock.
  static let condemnedReapInterval: Duration = .seconds(300)

  private var remoteSweeper: Task<Void, Never>?
  private var remoteSweepTick = 0
  private var condemnedReaper: Task<Void, Never>?
  private var chatRenewer: Task<Void, Never>?

  /// Started by the first remote project this daemon loads and left running: a store is
  /// never removed for being idle, and the sweep costs nothing on a tick where no project
  /// is remote.
  private func startRemoteLivenessSweep() {
    guard remoteSweeper == nil, ensureSession != nil else { return }
    remoteSweeper = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.remoteLivenessSweepInterval)
        guard !Task.isCancelled else { return }
        await self?.sweepRemoteSessions()
      }
    }
  }

  /// The registry outlives the daemon in practice, but a `Task` holding only a weak
  /// `self` would otherwise keep waking every minute after the registry it sweeps for is
  /// gone — the same reason `GraphStore` cancels its goal pollers here.
  deinit {
    StartFailures.shared.forget(startFailuresID)
    remoteSweeper?.cancel()
    condemnedReaper?.cancel()
    chatRenewer?.cancel()
    recovery?.cancel()
    codespaceWatch?.cancel()
    awakeRecheck?.cancel()
  }

  /// `ensureSession` is fire-and-forget by contract (`CLISessionBackend.ensureSession`
  /// spawns a detached task), so this returns well before the dials it started finish and
  /// the loop below is an ordering, not a throttle. What bounds the work is
  /// `RemoteEnsureGate`: one ensure per node at a time, so a slow tick cannot pile a
  /// second dial onto the same session.
  func sweepRemoteSessions() async {
    await followHosts()
    remoteSweepTick += 1
    if remoteSweepTick % Self.ownerSweepTicks == 0 { askOwners() }
    for (path, store) in stores {
      guard !removedRemotePaths.contains(path),
        let location = RemoteProjectLocation.parse(projectPath: path),
        Self.sweeps(location, onTick: remoteSweepTick)
      else { continue }
      await store.ensureUnattendedSessionsAlive()
    }
  }

  static func sweeps(_ location: RemoteProjectLocation, onTick tick: Int) -> Bool {
    !location.isCodespace || tick % codespaceSweepTicks == 0
  }

  // MARK: - Reboot recovery

  static let recoveryInterval: Duration = .seconds(10)
  static let ledgerInterval: Duration = .seconds(20)

  private var recovery: Task<Void, Never>?
  private var ledger: SessionLedger?
  private var lastObserved: ContinuousClock.Instant?

  /// Brings back what a reboot ended, with no app attached.
  ///
  /// Stores used to load only when a client asked, so after a reboot a workspace whose
  /// window was not reopened restored nothing, for hours or for good. And the load-time
  /// ensure covers unattended loops alone: a Main or turn-based loop's session was simply
  /// gone until a human opened each one.
  ///
  /// `boot` is `nil` where the platform has no boot identity; open projects still load.
  public func startSessionRecovery() {
    startSessionRecovery(boot: BootIdentity.current())
  }

  func startSessionRecovery(boot: String?) {
    guard recovery == nil else { return }
    adoptLedger(boot: boot)
    recovery = Task { [weak self] in
      while !Task.isCancelled {
        await self?.recoverSessions()
        try? await Task.sleep(for: Self.recoveryInterval)
      }
    }
    Task { await loadOpenSSHProjects() }
    guardOpenCodespaces()
    codespaceWatch = Task { [weak self] in
      while !Task.isCancelled {
        guard await self?.loadRunningCodespaces() == true else { return }
        try? await Task.sleep(for: Self.codespaceWatchInterval)
      }
    }
  }

  static let codespaceWatchInterval: Duration = .seconds(60)

  private var codespaceWatch: Task<Void, Never>?

  private func openCodespaces() -> [(path: String, location: RemoteProjectLocation)] {
    prunedOpenProjects().compactMap { stored in
      let path = Self.canonicalize(stored, platformPaths: platformPaths)
      guard let location = RemoteProjectLocation.parse(projectPath: path), location.isCodespace,
        hub.owner(of: path) == .mac
      else { return nil }
      return (path, location)
    }
  }

  /// Until a window opens them, the open codespaces are dialed only while already running
  /// (`CodespaceDialGuard`). A window that got here first has already lifted that.
  func guardOpenCodespaces() {
    guard sidebarConnections.isEmpty else { return }
    for (path, location) in openCodespaces() where stores[path] == nil {
      CodespaceDialGuard.shared.insert(location.host)
    }
  }

  /// Loads the open codespace projects whose codespace is running, and returns whether any
  /// is still waiting for its codespace to be started by somebody else.
  ///
  /// Attended and finished loops on a codespace are otherwise probed for only when a pane
  /// redials (`RebootProbeGate`), and there may be no pane.
  func loadRunningCodespaces(
    isRunning: @Sendable (String) async -> Bool = {
      await CodespaceRunningCheck.shared.isRunning($0)
    },
    forward: @Sendable (RemoteProjectLocation) async -> Void = {
      ZmxSessionLauncher.markRedialed($0)
      await RemoteSocketForwarder.shared.ensureForwarding(to: $0)
    }
  ) async -> Bool {
    for (path, location) in openCodespaces()
    where stores[path] == nil && CodespaceDialGuard.shared.contains(location.host) {
      guard await isRunning(location.host) else { continue }
      await loadStillOpen(path, forward: forward)
    }
    return openCodespaces().contains { stores[$0.path] == nil }
  }

  /// Loads the open projects on plain ssh hosts, once. Their sessions outlived this
  /// machine's reboot, but everything the daemon does for them did not: the liveness sweep,
  /// heartbeats, goal checks, queued mail, and the forwarded socket that is the only way a
  /// loop over there reaches `graphcode`. All of it used to wait for a window to open.
  ///
  /// Apart from `recoverSessions`, and each on its own: a host that is down holds a load for
  /// as long as its dials take to fail, and the loops on this machine must not wait on it.
  ///
  /// Codespaces are `loadRunningCodespaces`: a dial starts a stopped one, on the human's
  /// quota.
  ///
  /// `forward` is asked for as well as the load because an ensure is what usually starts it,
  /// and a project with only attended loops has none.
  func loadOpenSSHProjects(
    forward: @escaping @Sendable (RemoteProjectLocation) async -> Void = {
      await RemoteSocketForwarder.shared.ensureForwarding(to: $0)
    }
  ) async {
    let paths = prunedOpenProjects()
      .map { Self.canonicalize($0, platformPaths: platformPaths) }
      .filter { RemoteProjectLocation.parse(projectPath: $0)?.isCodespace == false }
    await withTaskGroup(of: Void.self) { group in
      for path in paths {
        group.addTask { await self.loadStillOpen(path, forward: forward) }
      }
    }
  }

  /// Asked again just before the load: the project may have been closed or deleted while
  /// this waited its turn, and loading would bring it back.
  private func loadStillOpen(
    _ path: String, forward: @Sendable (RemoteProjectLocation) async -> Void
  ) async {
    guard stores[path] == nil, !closingProjectPaths.contains(path), hub.owner(of: path) == .mac,
      ownership.refusal(path) == nil, holds.reason(path) == nil,
      !removedRemotePaths.contains(path),
      persistence.loadOpenProjects().contains(where: {
        Self.canonicalize($0, platformPaths: platformPaths) == path
      }),
      let location = RemoteProjectLocation.parse(projectPath: path)
    else { return }
    _ = await store(forProjectPath: path)
    guard !removedRemotePaths.contains(path) else { return }
    await forward(location)
    onRemoteOpened?(location)
  }

  private var ledgerURL: URL {
    persistenceDirectory.appendingPathComponent("session-ledger.json")
  }

  func adoptLedger(boot: String?) {
    var loaded = SessionLedger.load(from: ledgerURL)
    loaded.adopt(boot: boot ?? loaded.boot)
    loaded.save(to: ledgerURL)
    ledger = loaded
  }

  /// One pass. Launches go one at a time: a machine that has just booted is at its
  /// slowest, and thirty agents starting together is how launches come to be missed.
  /// `now` is a test seam, and a pass that is given one always looks.
  func recoverSessions(now: Date? = nil) async {
    await followHosts()
    if RemoteDaemons.isHost(directory: persistenceDirectory) {
      Task { await gateway.drain() }
      // So that a loop's first message to a project can wait when the Mac goes away.
      Task { await gateway.recentProjects() }
      // Beside this pass, which has other projects to look after.
      Task { await followHandovers() }
      adoptOwned()
      await followArrivals()
    }
    await releaseUnfinished()
    let allLoaded = await loadOpenProjects()
    guard let current = ledger else { return }
    var home: [UUID: String] = [:]
    for (path, store) in stores where RemoteProjectLocation.parse(projectPath: path) == nil {
      for node in await store.graph.nodesAtAnyDepth { home[node.id] = path }
    }
    let isDue =
      now != nil || lastObserved.map { ContinuousClock.now - $0 >= Self.ledgerInterval } ?? true
    guard
      isDue
        || home.keys.contains(where: {
          current.pending[$0.uuidString] != nil || current.isDue($0, now: now ?? Date())
        })
    else {
      return
    }
    lastObserved = .now
    startedDuringLook = []
    var observed = await observeSessions(
      Set(home.keys).union(current.live.keys.compactMap(UUID.init(uuidString:))))
    for id in startedDuringLook where observed[id] == .gone { observed[id] = .unknown }
    ledger?.observe(observed, now: now ?? Date())
    saveLedger()

    for id in (ledger?.pending.keys.sorted() ?? []).compactMap(UUID.init(uuidString:)) {
      guard let path = home[id], let store = stores[path] else {
        if allLoaded { ledger?.settle(id) }
        continue
      }
      guard observed[id] == .gone else { continue }
      // A freeze waits for this, or comes first and it does not run.
      try? await gate.work(on: path) { await self.recover(id, in: path, store) }
    }
    await recoverCrashed(home, observed, now: now ?? Date())
    saveLedger()
  }

  /// Within one boot only a loop that works on its own comes back by itself, and only from a
  /// crash: a session that was ended on purpose stays ended.
  private func recoverCrashed(
    _ home: [UUID: String], _ observed: [UUID: SessionLedger.Observation], now: Date
  ) async {
    for (path, store) in stores {
      let gone = home.filter { $0.value == path && observed[$0.key] == .gone }.keys
      let unattended = gone.isEmpty ? [] : Set(await store.unattendedLoopIDs)
      for id in gone.sorted(by: { $0.uuidString < $1.uuidString }) {
        if ledger?.isMissed(id) == true, unattended.contains(id),
          await sessionEnding(id) != .ordered
        {
          let limit = ledger?.noteCrash(id, now: now)
          DaemonLog.shared.record(
            "session-crashed", [("node", id.uuidString), ("starts_again", "\(limit == nil)")])
          await store.noteCrash(id, limit: limit)
        }
        guard ledger?.isDue(id, now: now) == true else { continue }
        try? await gate.work(on: path) { await self.restartCrashed(id, in: path, store) }
      }
    }
  }

  private func restartCrashed(_ id: UUID, in path: String, _ store: GraphStore) async {
    guard !closingProjectPaths.contains(path), ownership.refusal(path) == nil,
      stores[path] === store, await !LaunchesInFlight.shared.contains(id)
    else { return }
    guard isOpen(path), await store.unattendedLoopIDs.contains(id),
      case .relaunch(let node) = await store.rebootRecovery(for: id)
    else {
      ledger?.endCrash(id, isRunning: false)
      return
    }
    let outcome = await recoverSession(node, path, false)
    let isWanted = await store.unattendedLoopIDs.contains(id)
    if endUnless(isWanted, node, in: path, store, wasOpen: true) {
      ledger?.endCrash(id, isRunning: false)
      return
    }
    switch outcome {
    case .settled:
      ledger?.endCrash(id, isRunning: true)
      await store.noteStart(id, .took)
    // Nothing ran, so nothing was spent: the disk or the folder may come back.
    case .notStarted, .directoryMissing: break
    case .nothingToResume: ledger?.endCrash(id, isRunning: false)
    case .failing(let failure):
      ledger?.endCrash(id, isRunning: false)
      await store.noteStart(id, .failed(failure))
    }
  }

  private func recover(_ id: UUID, in path: String, _ store: GraphStore) async {
    guard !closingProjectPaths.contains(path), ownership.refusal(path) == nil,
      stores[path] === store, await !LaunchesInFlight.shared.contains(id)
    else { return }
    if ledger?.pending[id.uuidString]?.attempts ?? 0 >= SessionLedger.maximumAttempts {
      ledger?.settle(id)
      return
    }
    let outcome: ZmxSessionLauncher.StartOutcome
    let node: LoopNode
    let wasOpen = isOpen(path)
    switch await store.rebootRecovery(for: id) {
    case .never:
      ledger?.settle(id)
      return
    case .later: return
    case .relaunch(let loop):
      node = loop
      outcome = await recoverSession(loop, path, false)
    case .resume(let loop):
      node = loop
      outcome = await recoverSession(loop, path, true)
    }
    let isWanted = await !store.isStoppedOrGone(id)
    if endUnless(isWanted, node, in: path, store, wasOpen: wasOpen) { return }
    switch outcome {
    case .settled, .notStarted: ledger?.noteLaunch(id)
    case .directoryMissing: break
    case .nothingToResume: ledger?.settle(id)
    case .failing(let failure):
      ledger?.noteLaunch(id)
      if ledger?.pending[id.uuidString]?.attempts ?? 0 >= SessionLedger.maximumAttempts {
        ledger?.settle(id)
        await store.noteStart(id, .failed(failure))
      }
    }
    saveLedger()
  }

  /// Finished, stopped, deleted, or its project closed, while its session was coming up:
  /// whoever did that found nothing to end.
  private func endUnless(
    _ isWanted: Bool, _ node: LoopNode, in path: String, _ store: GraphStore, wasOpen: Bool
  ) -> Bool {
    let isClosed =
      stores[path] !== store || closingProjectPaths.contains(path) || (wasOpen && !isOpen(path))
    guard !isWanted || isClosed else { return false }
    ledger?.settle(node.id)
    terminateSession?(node, path)
    saveLedger()
    return true
  }

  private func isOpen(_ path: String) -> Bool {
    path == LoopGraphScope.globalPath
      || persistence.loadOpenProjects().contains {
        Self.canonicalize($0, platformPaths: platformPaths) == path
      }
  }

  private func saveLedger() {
    guard let ledger, ledger != savedLedger else { return }
    ledger.save(to: ledgerURL)
    savedLedger = ledger
  }

  private var savedLedger: SessionLedger?
  private var startedDuringLook: Set<UUID> = []

  /// Test seam: the places recovery reaches the real `zmx`.
  func setRecoveryHooks(
    recover: @escaping @Sendable (LoopNode, String?, Bool) async -> ZmxSessionLauncher.StartOutcome,
    observe: @escaping @Sendable (Set<UUID>) async -> [UUID: SessionLedger.Observation],
    ending: @escaping @Sendable (UUID) async -> SessionEnding = { _ in .ordered }
  ) {
    sessionEnding = ending
    recoverSession = recover
    observeSessions = observe
  }

  /// Loads every local project in the open set, returning whether they all are. A folder
  /// that is not there is left for a later pass: at boot the daemon can be up before an
  /// external volume is, and a session started without its folder opens in the wrong one.
  ///
  /// Remote projects are not here: this machine's reboot did not end their sessions
  /// (`loadOpenSSHProjects`).
  private func loadOpenProjects() async -> Bool {
    var allLoaded = true
    if stores[LoopGraphScope.globalPath] == nil,
      writer.load(path: LoopGraphScope.globalPath) != nil
    {
      _ = await store(forProjectPath: LoopGraphScope.globalPath)
    }
    for stored in prunedOpenProjects()
    where Self.isWellFormedProjectPath(stored, platformPaths: platformPaths) {
      let path = Self.canonicalize(stored, platformPaths: platformPaths)
      guard stores[path] == nil, RemoteProjectLocation.parse(projectPath: path) == nil else {
        continue
      }
      // Loading a project suspends, and another may be closed or deleted meanwhile.
      guard persistence.loadOpenProjects().contains(stored) else { continue }
      guard !closingProjectPaths.contains(path), ownership.refusal(path) == nil,
        holds.reason(path) == nil, Self.isOpenable(path, platformPaths: platformPaths)
      else {
        allLoaded = false
        continue
      }
      _ = await store(forProjectPath: path)
    }
    return allLoaded
  }

  /// Takes or drops the sleep assertion to match what is running right now
  /// (`AwakeAssertion`), across every open project.
  ///
  /// Called on every graph change rather than on a timer, because a graph change is
  /// exactly when the answer can differ. The one thing a graph change cannot notice is
  /// the *setting* being switched off while loops keep running, which is why holding the
  /// assertion also starts a slow re-check — and only while it is held, so a daemon with
  /// this switched off, or with nothing running, still keeps no timer at all.
  private func refreshAwakeAssertion() async {
    var running = 0
    for store in stores.values { running += await store.runningLoopCount() }
    let enabled = GraphcodeSettingsStore.load().keepsMacAwakeWhileLoopsRun
    let shouldHold = AwakeAssertion.shouldStayAwake(runningLoops: running, enabled: enabled)
    await AwakeAssertion.shared.apply(shouldHold: shouldHold, runningLoops: running)
    if shouldHold { startAwakeRecheck() } else { stopAwakeRecheck() }
  }

  static let awakeRecheckInterval: Duration = .seconds(60)

  private func startAwakeRecheck() {
    guard awakeRecheck == nil else { return }
    awakeRecheck = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.awakeRecheckInterval)
        guard !Task.isCancelled else { return }
        await self?.refreshAwakeAssertion()
      }
    }
  }

  private func stopAwakeRecheck() {
    awakeRecheck?.cancel()
    awakeRecheck = nil
  }

  /// Sequential rather than concurrent across projects: each store's poll already spawns
  /// one subprocess per loop, and firing every project's at once would turn a quiet
  /// background tick into a burst of them.
  /// One pass for the shared session listing too, so the whole tick costs one `zmx ls`
  /// however many loops it reads (`ZmxSessionLauncher.SessionListing`).
  private func pollPresence() async {
    await ZmxSessionLauncher.SessionListing.shared.beginPass()
    for store in stores.values {
      await store.pollPresence()
    }
    await readQuickChats()
    await ZmxSessionLauncher.SessionListing.shared.endPass()
  }

  /// What each chat is doing, told when it changed. A chat at work is a chat in use.
  func readQuickChats() async {
    guard let readPresence else { return }
    for chat in savedQuickChats() ?? [] {
      let node = quickChatNode(chat)
      var reading = await readPresence(node, nil)
      // Copilot says the same when it has finished an answer and when it asks something.
      if chat.backend == .copilotCLI, reading.presence == .awaitingInput,
        await !CopilotSessionLog.awaitingDecision(of: node, projectPath: nil)
      {
        reading.presence = .idle
      }
      guard reading.presence != .unknown, !quickChatsBeingDeleted.contains(chat.id) else {
        continue
      }
      let before = chatPresence.updateValue(reading, forKey: chat.id)
      let wasAtWork = before?.presence == .busy
      let isAtWork = reading.presence == .busy
      let isLongAgo = Date().timeIntervalSince(chat.lastUsedAt ?? .distantPast) > 600
      if isAtWork != wasAtWork || (isAtWork && isLongAgo) {
        _ = try? quickChatStore.noteUse(id: chat.id)
      }
      guard before != reading else { continue }
      _ = await updateQuickChatActivity(
        id: chat.id, text: chat.activity?.text, presence: reading)
    }
  }

  // MARK: - Commands

  /// With a `replyID` the client also hears what became of this very command.
  public func handle(
    _ command: DaemonCommand, connectionID: UUID, replyID: UUID? = nil
  ) async {
    let reply = replyID.map { id in
      ReplySlip { [weak self] in await self?.send(.reply(id: id, $0), to: connectionID) }
    }
    if let replyID, command.pathToOpen != nil {
      await send(.reply(id: replyID, .received), to: connectionID)
    }
    let command = (try? translated(command)) ?? command
    await noteArrival(of: command)
    if runApart(command, connectionID: connectionID, reply: reply) { return }
    if let outcome = await runThroughHub(command, connectionID: connectionID) {
      await reply?.give(outcome)
      return
    }
    let result = await carryOut(command, connectionID: connectionID, reply: reply)
    await reply?.give(result?.reply ?? .refused("the connection is no longer registered"))
  }

  /// Refuses a command that this daemon cannot read, when its frame had a `replyID`.
  public func refuse(_ replyID: UUID?, _ reason: String, to connectionID: UUID) async {
    guard let replyID else { return }
    await send(.reply(id: replyID, .refused(reason)), to: connectionID)
  }

  private func carryOut(
    _ command: DaemonCommand, connectionID: UUID, reply: ReplySlip?
  ) async -> ProjectRegistryCommandResult? {
    let isAbandoned = connections[connectionID] == nil
    let result =
      isAbandoned
      ? await carryOut(abandoned: command, from: connectionID)
      : await apply(command, connectionID: connectionID, reply: reply)
    guard let message = result?.error else { return result }
    noteRefusal(of: command, from: connectionID, message)
    guard !isAbandoned, let channel = connections[connectionID], case .v1 = channel.mode
    else { return result }
    if result?.isHeld != true, case .graphCommand(let path, _) = command,
      stores[Self.canonicalize(path, platformPaths: platformPaths)] != nil
    {
      // GraphStore has already emitted this rejection to its v1 subscribers.
      return result
    }
    await send(.errorOccurred(message), to: connectionID)
    return result
  }

  /// A client may hang up once it has sent its command, and a broadcast that fails then removes
  /// its connection. The command still counts: only the answer falls away.
  private func carryOut(
    abandoned command: DaemonCommand, from connectionID: UUID
  ) async -> ProjectRegistryCommandResult? {
    guard case .graphCommand(let path, let inner) = command else { return nil }
    DaemonLog.shared.record(
      "sender-gone",
      DaemonRequestContext.fields + [
        ("kind", command.kindName), ("connection", connectionID.tag),
      ])
    return await run(inner, at: path, for: connectionID, mode: .v1, isAbandoned: true)
  }

  private func noteRefusal(
    of command: DaemonCommand, from connectionID: UUID, _ reason: String
  ) {
    guard case .graphCommand = command else { return }
    DaemonLog.shared.record(
      "refused",
      DaemonRequestContext.fields + [
        ("kind", command.kindName), ("connection", connectionID.tag),
        ("sender", connections[connectionID] == nil ? "gone" : "connected"),
        ("reason", String(reason.prefix(200))),
      ])
  }

  /// The mode of a v1 client, or of one that hung up after sending a graph command.
  private func v1Mode(of connectionID: UUID, for command: DaemonCommand) -> DaemonProtocolMode? {
    guard let channel = connections[connectionID] else {
      if case .graphCommand = command { return .v1 }
      return nil
    }
    guard case .v1 = channel.mode else { return nil }
    return .v1
  }

  /// Called by the daemon's session/activity poller. Sequence numbers are persisted with
  /// the chat so reconnecting clients can order updates deterministically.
  public func updateQuickChatActivity(
    id: UUID,
    text: String?,
    presence: PresenceReading?
  ) async -> Bool {
    guard let chat = quickChatStore.chat(id: id) else { return false }
    let sequence = (chat.activity?.sequence ?? 0) + 1
    let activity = QuickChatActivity(sequence: sequence, text: text, presence: presence)
    guard (try? quickChatStore.updateActivity(id: id, activity: activity)) != nil else {
      return false
    }
    await broadcast(.quickChatActivity(id: id, activity: activity))
    return true
  }

  /// Applies a command and snapshots its correlated result before returning to the
  /// daemon read loop. Keeping mutation and response selection together prevents a
  /// concurrent disconnect or command from turning a rejected mutation into a stale
  /// successful graph response.
  public func apply(
    _ named: DaemonCommand,
    connectionID: UUID
  ) async -> ProjectRegistryCommandResult? {
    await apply(named, connectionID: connectionID, reply: nil)
  }

  private func apply(
    _ named: DaemonCommand, connectionID: UUID, reply: ReplySlip?
  ) async -> ProjectRegistryCommandResult? {
    guard let channel = connections[connectionID] else { return nil }
    let command: DaemonCommand
    do {
      command = try translated(named)
    } catch {
      return ProjectRegistryCommandResult(
        error: "this names a project that is not on this machine: \(error)")
    }
    var response: DaemonEvent? = nil
    var error: String? = nil

    switch command {
    case .listRecentProjects:
      let recentProjects = persistence.loadRecentProjects()
      if case .v1 = channel.mode {
        await send(.recentProjectsListed(recentProjects), to: connectionID)
      }
      response = .recentProjectsListed(recentProjects)
      error = nil

    case .openProject(let path):
      switch routing(for: path, isSidebar: sidebarConnections.contains(connectionID)) {
      case .project(let canonicalPath):
        switch await openAnywhere(canonicalPath, for: connectionID, channel: channel) {
        case .success(let snapshot): response = .graphChanged(snapshot)
        case .failure(let refusal): error = refusal.reason
        }
      case .refused(let reason):
        error = reason
      }

    case .readProjectGraph(let path):
      // Read-only by construction: no `open`, no `routing` (which would redirect a nested
      // path to its container), no persistence, no sidebar join. Only a project this very
      // connection already joined, spelled canonically, is answered.
      guard case .v2 = channel.mode else {
        error = "readProjectGraph requires daemon protocol v2."
        break
      }
      // Refused before any membership or store lookup: the global graph and ssh:// remote
      // projects are joined by other means and are not this command's to serve.
      guard path != LoopGraphScope.globalPath,
        RemoteProjectLocation.parse(projectPath: path) == nil,
        Self.isWellFormedProjectPath(path, platformPaths: platformPaths)
      else {
        error = "\(path) isn't a local project path."
        break
      }
      let canonicalPath = Self.canonicalize(path, platformPaths: platformPaths)
      if holds.reason(canonicalPath) != nil, path == canonicalPath,
        connectionProjectPaths[connectionID]?.contains(canonicalPath) == true
      {
        response = .graphChanged(await lastGraph(canonicalPath))
        break
      }
      guard path == canonicalPath, !closingProjectPaths.contains(canonicalPath),
        connectionProjectPaths[connectionID]?.contains(canonicalPath) == true,
        let store = stores[canonicalPath]
      else {
        error = "\(path) isn't open on this connection — open it first."
        break
      }
      let result = await store.readSnapshot(connectionID: connectionID, channel: channel)
      guard !closingProjectPaths.contains(canonicalPath), stores[canonicalPath] === store,
        connectionProjectPaths[connectionID]?.contains(canonicalPath) == true,
        connections[connectionID] === channel
      else {
        error = "The project changed while reading its graph."
        break
      }
      switch result {
      case .applied(let graph): response = .graphChanged(graph)
      case .rejected(let message, _): error = message
      }

    case .projectSnapshot(let path, let token):
      switch transferPath(path, connectionID: connectionID, channel: channel) {
      case .project(let root):
        guard let store = stores[root], let lease = transferOpens[root]?.lease else {
          error = "The transfer project is no longer open."
          break
        }
        let result = await store.snapshotForProjectTransfer(
          connectionID: connectionID, token: token, channel: channel)
        guard
          currentOpen(
            root, connectionID: connectionID, channel: channel, store: store, lease: lease)
        else {
          error = "The transfer project changed while reading its snapshot."
          break
        }
        switch result {
        case .applied(let graph): response = .graphChanged(graph)
        case .rejected(let message, _): error = message
        }
      case .refused(let reason): error = reason
      }

    case .validateProjectTransfer(let path, let graphID, let token):
      switch transferPath(path, connectionID: connectionID, channel: channel) {
      case .project(let root):
        guard let store = stores[root], let lease = transferOpens[root]?.lease else {
          error = "The transfer project is no longer open."
          break
        }
        let result = await store.validateProjectTransfer(
          expectedGraphID: graphID, snapshotToken: token, connectionID: connectionID,
          channel: channel)
        guard
          currentOpen(
            root, connectionID: connectionID, channel: channel, store: store, lease: lease)
        else {
          error = "The transfer project changed while validating."
          break
        }
        switch result {
        case .applied(let graph): response = .graphChanged(graph)
        case .rejected(let message, _): error = message
        }
      case .refused(let reason): error = reason
      }

    case .importProjectChecked(let path, let graphID, let token, let request):
      switch transferPath(path, connectionID: connectionID, channel: channel) {
      case .project(let root):
        guard let store = stores[root] else {
          error = "The transfer project is no longer open."
          break
        }
        let result = await store.importProjectChecked(
          request, expectedGraphID: graphID, snapshotToken: token, connectionID: connectionID,
          channel: channel)
        // A close can win after the store's atomic commit but before this actor
        // resumes. The correlated result must still describe the command that ran.
        switch result {
        case .applied(let graph): response = .graphChanged(graph)
        case .rejected(let message, _): error = message
        }
      case .refused(let reason): error = reason
      }

    case .restoreOpenProjects:
      // Each of these broadcasts a `.graphChanged` exactly as `.openProject` would, so
      // the app reuses its ordinary "graph for a project I don't know yet = project
      // opened" path instead of needing a restore-shaped event of its own.
      //
      // Only the spelling is re-checked here, not whether the directory is there: these
      // paths were openable when they were added, and a project on an unmounted volume
      // has to come back when the volume does. Nothing is deleted from the stored set
      // either way — `close` is the only thing that removes from it.
      // Asking for the whole open set is what marks a client as a sidebar: from here on
      // it is joined to projects *other* clients open, so `graphcode status <new folder>`
      // puts a row in a running app instead of one that only appears next launch.
      sidebarConnections.insert(connectionID)
      var ownerUnknown: String?
      for path in prunedOpenProjects()
      where Self.isWellFormedProjectPath(path, platformPaths: platformPaths)
        && !closingProjectPaths.contains(Self.canonicalize(path, platformPaths: platformPaths))
      {
        let opened = await openAnywhere(
          Self.canonicalize(path, platformPaths: platformPaths),
          for: connectionID,
          channel: channel)
        if case .failure(let refusal) = opened, refusal.ownerUnknown {
          ownerUnknown = refusal.reason
        }
      }
      if let ownerUnknown { await send(.errorOccurred(ownerUnknown), to: connectionID) }
      response = .recentProjectsListed(persistence.loadRecentProjects())
      error = nil

    case .openGlobalGraph:
      if let snapshot = await open(LoopGraphScope.globalPath, for: connectionID, channel: channel) {
        response = .graphChanged(snapshot)
      } else {
        error = "The connection changed while opening the global graph."
      }

    case .closeProject(let path):
      let root = Self.canonicalize(path, platformPaths: platformPaths)
      if let held = await heldRefusal(root) { return held }
      guard closingProjectPaths.insert(root).inserted else {
        return ProjectRegistryCommandResult(error: "The project is already closing.")
      }
      invalidateTransfer(root)
      defer { closingProjectPaths.remove(root) }
      let snapshot = await close(
        root,
        for: connectionID)
      response = snapshot.map(DaemonEvent.graphChanged)
      error = nil

    case .forgetProject(let path):
      let canonicalPath = Self.canonicalize(path, platformPaths: platformPaths)
      if let held = await heldRefusal(canonicalPath) { return held }
      guard closingProjectPaths.insert(canonicalPath).inserted else {
        return ProjectRegistryCommandResult(error: "The project is already closing.")
      }
      invalidateTransfer(canonicalPath)
      defer { closingProjectPaths.remove(canonicalPath) }
      _ = await close(canonicalPath, for: connectionID)
      persistence.forgetProject(path: canonicalPath)
      try? arrivals.forget(canonicalPath)
      if path != canonicalPath { persistence.forgetProject(path: path) }
      if hub.owner(of: canonicalPath) == .mac { await releaseHost(of: canonicalPath) }
      error = nil

    case .deleteProjectGraph(let path):
      let canonicalPath = Self.canonicalize(path, platformPaths: platformPaths)
      switch await place(of: canonicalPath) {
      case .here, .held: break
      case .hosted(let project):
        return await deleteLoops(of: project, for: connectionID, mode: channel.mode)
      case .unknown(let reason): return ProjectRegistryCommandResult(error: reason)
      }
      if let held = await heldRefusal(canonicalPath) { return held }
      guard closingProjectPaths.insert(canonicalPath).inserted else {
        return ProjectRegistryCommandResult(error: "The project is already closing.")
      }
      invalidateTransfer(canonicalPath)
      defer { closingProjectPaths.remove(canonicalPath) }
      _ = await close(canonicalPath, for: connectionID)
      persistence.forgetProject(path: canonicalPath)
      try? arrivals.forget(canonicalPath)
      // The graph is the only handle on every loop's detached session, so its deletion
      // has to end them first — dropping it with the sessions alive left every agent in
      // the project running forever with nothing pointing at it. Read from the resident
      // store when there is one, else straight from disk: going through
      // `store(forProjectPath:)` would run its load-time `ensureUnattendedSessions`,
      // *starting* sessions on the way to killing them. Memory goes with each loop, the
      // same as single-node deletion.
      // A checked import that committed just before invalidation must finish its
      // callbacks and queued save before writer.forget, or it could resurrect the file.
      await stores[canonicalPath]?.finishQueuedCommands()
      let graph = await stores[canonicalPath]?.graph ?? writer.load(path: canonicalPath)
      let removeMemory = memoryRemover
      for node in graph?.nodesAtAnyDepth ?? [] {
        terminateSession?(node, canonicalPath)
        removeMemory(node.id, canonicalPath)
        RemoteAttachmentUpload.removeRemoteMemory(projectPath: canonicalPath, nodeID: node.id)
      }
      // Drop the in-memory store too, or a later reopen would resurrect the graph we
      // just deleted from the one still sitting in `stores`.
      stores.removeValue(forKey: canonicalPath)
      // Before the file goes, so a save still in the writer's queue cannot land after the
      // delete and put the graph back.
      writer.forget(path: canonicalPath)
      persistence.deleteGraph(path: canonicalPath)
      await releaseHost(of: canonicalPath)
      response = .recentProjectsListed(persistence.loadRecentProjects())
      error = nil

    case .listQuickChats:
      guard let chats = try? quickChatStore.loadResult() else {
        error = "quick chat store is corrupt or unreadable"
        break
      }
      switch chats {
      case .missing: response = .quickChatsListed([])
      case .loaded(let values): response = .quickChatsListed(values)
      }
      await broadcast(response!)

    case .createQuickChat(let title, let backend):
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        error = "quick chat title must not be empty"
        break
      }
      let chat = QuickChat(title: trimmed, backend: backend)
      do {
        try quickChatStore.create(chat)
      } catch _ {
        error = "quick chat persistence failed"
        break
      }
      response = .quickChatChanged(chat)
      await broadcast(response!)

    case .openQuickChat(let id):
      guard let chat = quickChatStore.chat(id: id) else {
        error = "quick chat not found"
        break
      }
      await quickChatStarted(id)
      switch await ensureQuickChatSession(chat) {
      case .failure(let failure):
        error = "quick chat session unavailable: \(failure)"
        break
      case .success:
        response = .quickChatChanged(chat)
        await broadcast(response!)
      }
      if error != nil { break }

    case .renameQuickChat(let id, let title):
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        error = "quick chat title must not be empty"
        break
      }
      guard let chat = (try? quickChatStore.rename(id: id, title: trimmed)) ?? nil else {
        error = "quick chat not found"
        break
      }
      response = .quickChatChanged(chat)
      await broadcast(response!)

    case .deleteQuickChat(let id):
      guard let chat = quickChatStore.chat(id: id) else {
        error = "quick chat not found"
        break
      }
      quickChatsBeingDeleted.insert(id)
      defer { quickChatsBeingDeleted.remove(id) }
      // A start under way would bring the session back after its end.
      await quickChatStarted(id)
      // Stop and confirm first. The record remains durable on failure so reconnect
      // can retry rather than leaving an untracked live session.
      guard case .success = await terminateQuickChatSession(chat) else {
        error = "quick chat session termination failed"
        break
      }
      do {
        _ = try quickChatStore.delete(id: id)
      } catch _ {
        _ = await ensureQuickChatSession(chat)
        error = "quick chat persistence failed"
        break
      }
      response = .quickChatDeleted(id)
      await broadcast(response!)

    case .graphCommand(let path, let inner):
      return await run(inner, at: path, for: connectionID, mode: channel.mode, reply: reply)

    case .announce(let capabilities):
      // Reaches every store this connection has already joined too: the app's launch
      // sends its joins and its announcement together, and which lands first must not
      // decide what the client is sent.
      let announced = Set(capabilities)
      connectionCapabilities[connectionID] = announced
      for path in connectionProjectPaths[connectionID] ?? [] {
        await stores[path]?.setCapabilities(announced, for: connectionID)
        await hostedProjects[path]?.setCapabilities(announced, for: connectionID)
      }
      await handoverDesk.announced(announced, by: connectionID)
      await hostBoard.announced(announced, by: connectionID)
      response = nil
      error = nil

    case .handover(let request):
      let refusal = await handoverDesk.take(request, from: connectionID)
      return ProjectRegistryCommandResult(error: refusal)

    case .relayedCommand(let relayed):
      return await relay(relayed, mode: channel.mode)

    case .nameProjects(let pairs):
      guard case .v2 = channel.mode, RemoteDaemons.isHost(directory: persistenceDirectory) else {
        return ProjectRegistryCommandResult(error: DaemonWireProtocol.unrecognizedCommandMessage)
      }
      do {
        try hubNames.replace(with: pairs)
      } catch {
        return ProjectRegistryCommandResult(error: "the names could not be taken: \(error)")
      }

    case .hostHandover(let command):
      guard case .v2 = channel.mode, RemoteDaemons.isHost(directory: persistenceDirectory) else {
        return ProjectRegistryCommandResult(error: DaemonWireProtocol.unrecognizedCommandMessage)
      }
      return await handle(command)

    case .hostSettings, .followedTemplates:
      guard case .v2 = channel.mode, RemoteDaemons.isHost(directory: persistenceDirectory) else {
        return ProjectRegistryCommandResult(error: DaemonWireProtocol.unrecognizedCommandMessage)
      }
      if let refusal = await HostSupplies.keep(command, in: persistenceDirectory) {
        return ProjectRegistryCommandResult(error: refusal)
      }
      if case .followedTemplates(let templates) = command {
        await stores[templates.projectPath]?.recheckMissingTemplates()
      } else {
        for store in stores.values { await store.recheckStrictReasons() }
      }

    case .nod(let path, let nodeID, let request):
      guard case .v2 = channel.mode else {
        return ProjectRegistryCommandResult(error: DaemonWireProtocol.unrecognizedCommandMessage)
      }
      return await answer(request, about: nodeID, in: path, for: channel)

    case .nodModels(let path, let wish):
      let result = await nodModels(wish, for: path, mode: channel.mode)
      if case .v1 = channel.mode, let event = result.response {
        await send(event, to: connectionID)
      }
      return result

    case .mailbox(let path, let query):
      // Routed and gated exactly as a `.graphCommand`: the room belongs to the project
      // the open landed on, and a query against a project this connection never
      // opened is answered the way a command against one is.
      switch routing(for: path, isSidebar: sidebarConnections.contains(connectionID)) {
      case .project(let canonicalPath):
        switch await place(of: canonicalPath) {
        case .here: break
        case .unknown(let reason): return ProjectRegistryCommandResult(error: reason)
        case .held(let reason):
          return ProjectRegistryCommandResult(
            error: HandoverGate.Held(reason: reason).description)
        case .hosted(let project):
          return await read(query, in: project, for: connectionID, mode: channel.mode)
        }
        guard let store = stores[canonicalPath] else {
          return ProjectRegistryCommandResult(error: "\(path) isn't open — open it first.")
        }
        do {
          let event = DaemonEvent.mailbox(
            projectPath: canonicalPath, mailbox: try await store.mailbox(query))
          if case .v1 = channel.mode {
            await send(event, to: connectionID)
          }
          response = event
          error = nil
        } catch let refusal as GraphStore.MailboxRefusal {
          error = refusal.message
        } catch let caught {
          error = "\(caught)"
        }
      case .refused(let reason):
        error = reason
      }
    }

    return ProjectRegistryCommandResult(response: error == nil ? response : nil, error: error)
  }

  /// Produces a correlated v2 response after the command has been applied. The v1
  /// protocol continues to use its existing broadcast-only acknowledgement path.
  public func responseEvent(for command: DaemonCommand) async -> DaemonEvent? {
    switch command {
    case .listRecentProjects:
      return .recentProjectsListed(persistence.loadRecentProjects())
    case .restoreOpenProjects:
      return .recentProjectsListed(persistence.loadRecentProjects())
    case .openProject(let path), .closeProject(let path), .forgetProject(let path):
      let canonical = Self.canonicalize(path, platformPaths: platformPaths)
      guard let store = stores[canonical] else { return nil }
      return .graphChanged(await store.graph)
    case .deleteProjectGraph:
      return .recentProjectsListed(persistence.loadRecentProjects())
    case .listQuickChats:
      guard let chats = try? quickChatStore.loadResult() else { return nil }
      switch chats {
      case .missing: return .quickChatsListed([])
      case .loaded(let values): return .quickChatsListed(values)
      }
    case .createQuickChat, .openQuickChat, .renameQuickChat:
      return nil
    case .deleteQuickChat(let id):
      return .quickChatDeleted(id)
    case .openGlobalGraph:
      guard let store = stores[LoopGraphScope.globalPath] else { return nil }
      return .graphChanged(await store.graph)
    case .graphCommand(let path, _):
      guard let store = stores[Self.canonicalize(path, platformPaths: platformPaths)] else {
        return nil
      }
      return .graphChanged(await store.graph)
    case .announce, .mailbox, .readProjectGraph, .projectSnapshot, .validateProjectTransfer,
      .importProjectChecked, .relayedCommand, .nameProjects, .hostHandover, .hostSettings,
      .followedTemplates, .nod, .nodModels,
      .handover:
      return nil
    }
  }

  /// Only `relayRefused` makes the sender give the command up; it keeps it on any other
  /// error.
  private func relay(
    _ relayed: RelayedCommand, mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    guard RemoteDaemons.isServing else {
      return ProjectRegistryCommandResult(error: DaemonWireProtocol.unrecognizedCommandMessage)
    }
    guard case .v2 = mode else {
      return ProjectRegistryCommandResult(error: "relayed commands require daemon protocol v2.")
    }
    guard case .project(let project) = routing(for: relayed.projectPath, isSidebar: false) else {
      return Self.result(of: await self.receive(relayed))
    }
    do {
      return try await gate.work(on: project) {
        if await self.hub.owner(of: project) == .host {
          return await self.forward(relayed, to: project)
        }
        return Self.result(of: await self.receive(relayed))
      }
    } catch {
      return ProjectRegistryCommandResult(error: "\(error)")
    }
  }

  /// One that a host's removed daemon had saved for this Mac: as if it came over the link.
  func applyLeftover(_ relayed: RelayedCommand) async -> RelayReply {
    let result = await relay(relayed, mode: .v2(version: DaemonWireProtocol.currentVersion))
    guard let reason = result.error else { return .applied }
    return result.errorCode == .relayRefused ? .refused(reason) : .retryLater(reason)
  }

  private static func result(of reply: RelayReply) -> ProjectRegistryCommandResult {
    switch reply {
    case .applied: return ProjectRegistryCommandResult()
    case .refused(let reason):
      return ProjectRegistryCommandResult(error: reason, errorCode: .relayRefused)
    case .retryLater(let reason): return ProjectRegistryCommandResult(error: reason)
    case .unreachable: return ProjectRegistryCommandResult(error: "the command was not applied")
    }
  }

  /// A message from one host to a project another one owns. It is on this Mac's disk before
  /// the sending host hears that it arrived.
  private func forward(
    _ relayed: RelayedCommand, to project: String
  ) async -> ProjectRegistryCommandResult {
    // Applied here before the project was handed over, and the answer was lost. The host
    // that owns it now has never seen the id.
    if await relayLedger?.contains(relayed.id) == true { return ProjectRegistryCommandResult() }
    let (reply, waitsFor) = await hub.forward(relayed, to: project)
    switch reply {
    case .applied:
      guard let waitsFor else { return ProjectRegistryCommandResult() }
      var graph = LoopGraph.unseen(relayed.projectPath)
      graph.waitsForHost = waitsFor
      return ProjectRegistryCommandResult(response: .graphChanged(graph))
    case .refused(let reason):
      return ProjectRegistryCommandResult(error: reason, errorCode: .relayRefused)
    case .retryLater(let reason): return ProjectRegistryCommandResult(error: reason)
    case .unreachable: return ProjectRegistryCommandResult(error: "\(project) did not answer")
    }
  }

  /// Every relayed command goes through here, so none is applied before this machine knows what
  /// the last owner of its project has applied.
  private func receive(_ relayed: RelayedCommand) async -> RelayReply {
    let receiver: RelayReceiver
    do {
      receiver = try openRelayReceiver()
      try await learnApplied(Self.canonicalize(relayed.projectPath, platformPaths: platformPaths))
    } catch {
      return .retryLater("the record of applied commands could not be opened: \(error)")
    }
    return await receiver.receive(relayed)
  }

  private func openRelayReceiver() throws -> RelayReceiver {
    if let relayReceiver { return relayReceiver }
    let ledger = try RelayLedger(
      directory: persistenceDirectory.appendingPathComponent("relay", isDirectory: true))
    let receiver = RelayReceiver(ledger: ledger) { [weak self] path in
      await self?.relayDestination(path) ?? .notNow("the daemon is stopping")
    }
    relayReceiver = receiver
    relayLedger = ledger
    return receiver
  }

  private func relayDestination(_ path: String) async -> RelayReceiver.Destination {
    switch routing(for: path, isSidebar: false) {
    case .refused(let reason): return .never(reason)
    case .project(let project):
      guard !closingProjectPaths.contains(project) else {
        return .notNow("\(path) is closing")
      }
      guard hub.owner(of: project) == .mac else {
        return .notNow("\(path) is on another machine")
      }
      if releasing.contains(project), let store = stores[project] { return .store(store) }
      if let refusal = ownership.refusal(project) ?? holds.reason(project) {
        return .notNow(refusal)
      }
      if let store = stores[project], !ownership.isUnsettled(project) { return .store(store) }
      // Loading a project starts its loops, so one that a person closed stays closed.
      guard
        project == LoopGraphScope.globalPath
          || persistence.loadOpenProjects().contains(where: {
            Self.canonicalize($0, platformPaths: platformPaths) == project
          })
      else { return .notNow("\(path) isn't open on this machine") }
      if ownership.isUnsettled(project) {
        askOwner(of: project)
        return .notNow("the host of \(path) has not said yet who runs it")
      }
      return .store(await store(forProjectPath: project))
    }
  }

  private func open(
    _ canonicalPath: String, for connectionID: UUID, channel: DaemonConnectionChannel
  ) async -> LoopGraph? {
    guard !closingProjectPaths.contains(canonicalPath), connections[connectionID] === channel
    else { return nil }
    let state: TransferOpen?
    if canonicalPath == LoopGraphScope.globalPath {
      state = nil
    } else if let existing = transferOpens[canonicalPath] {
      state = existing
    } else {
      let created = TransferOpen()
      transferOpens[canonicalPath] = created
      state = created
    }
    state?.inFlight += 1
    defer {
      if let state {
        state.inFlight -= 1
        if state.inFlight == 0 && !state.committed {
          if transferOpens[canonicalPath] === state {
            transferOpens.removeValue(forKey: canonicalPath)
          }
          state.lease.invalidate()
        }
      }
    }
    // Before the store loads: loading ensures the project's sessions, which forwards to
    // its host.
    let wasRemoved = removedRemotePaths.remove(canonicalPath) != nil
    if let location = RemoteProjectLocation.parse(projectPath: canonicalPath) {
      // A window is a human asking for the codespace. A CLI call is not: a loop makes those.
      if sidebarConnections.contains(connectionID),
        CodespaceDialGuard.shared.remove(location.host)
      {
        Task { await RemoteSocketForwarder.shared.restart(location) }
      }
      await admitRemoteHost?(location)
    }
    guard holds.reason(canonicalPath) == nil else { return nil }
    let store = await store(forProjectPath: canonicalPath)
    guard
      currentOpen(
        canonicalPath, connectionID: connectionID, channel: channel, store: store,
        lease: state?.lease)
    else { return nil }
    // A store that stayed in memory is not loaded again, so nothing has ensured its
    // sessions since the sweep began skipping it.
    if wasRemoved { await store.ensureUnattendedSessionsAlive() }
    connectionProjectPaths[connectionID, default: []].insert(canonicalPath)
    let snapshot = await store.addConnection(id: connectionID, channel: channel)
    guard
      currentOpen(
        canonicalPath, connectionID: connectionID, channel: channel, store: store,
        lease: state?.lease)
    else {
      if RemoteDaemons.isServing, connections[connectionID] !== channel {
        await store.removeConnection(connectionID)
      }
      return nil
    }
    await store.setCapabilities(connectionCapabilities[connectionID] ?? [], for: connectionID)
    guard
      currentOpen(
        canonicalPath, connectionID: connectionID, channel: channel, store: store,
        lease: state?.lease)
    else { return nil }
    // The global graph is always resident and isn't a folder anyone opened, so it stays
    // out of both the recents list and the restore-on-launch set — the app asks for it
    // by name every launch instead.
    guard canonicalPath != LoopGraphScope.globalPath else { return snapshot }
    if let state, RemoteProjectLocation.parse(projectPath: canonicalPath) == nil {
      guard await store.activateProjectTransfer(using: state.lease),
        currentOpen(
          canonicalPath, connectionID: connectionID, channel: channel, store: store,
          lease: state.lease)
      else { return nil }
    }
    let project = snapshot.project
    persistence.recordOpened(
      ProjectRef(path: project.path, name: project.name, lastOpenedAt: Date()))
    let newlyOpened = rememberOpen(canonicalPath)
    state?.committed = true
    if let location = RemoteProjectLocation.parse(projectPath: canonicalPath) {
      onRemoteOpened?(location)
    }
    guard newlyOpened else { return snapshot }
    await joinSidebars(
      to: store, at: canonicalPath, excluding: connectionID, lease: state?.lease)
    guard
      currentOpen(
        canonicalPath, connectionID: connectionID, channel: channel, store: store,
        lease: state?.lease)
    else { return nil }
    return snapshot
  }

  private func currentOpen(
    _ path: String, connectionID: UUID, channel: DaemonConnectionChannel,
    store: GraphStore, lease: ProjectTransferLease?
  ) -> Bool {
    connections[connectionID] === channel && currentProjectOpen(path, store: store, lease: lease)
  }

  private func currentProjectOpen(
    _ path: String, store: GraphStore, lease: ProjectTransferLease?
  ) -> Bool {
    guard !closingProjectPaths.contains(path), stores[path] === store else { return false }
    if path == LoopGraphScope.globalPath { return true }
    guard let lease else { return false }
    return transferOpens[path]?.lease === lease && lease.isActive
  }

  private func invalidateTransfer(_ path: String) {
    transferOpens.removeValue(forKey: path)?.lease.invalidate()
  }

  /// Joins every attached sidebar client to a project one of *them* — or the CLI, or a
  /// plugin driving it — just added to the open set, so it arrives as an ordinary
  /// `.graphChanged` snapshot.
  ///
  /// The open set is one shared list, not a per-connection view: `graphcode status
  /// <folder>` persists the folder for everyone, and every sidebar restores the same set
  /// at launch. Without this that shared list only reached a *running* app on relaunch,
  /// which is precisely how a folder added from outside the app looked like it hadn't
  /// been added at all.
  ///
  /// Only sidebars, and only on the open that was new. A one-shot CLI connection reads
  /// frames until the `.graphChanged` for the project it named (`runAndPrintGraph`, and
  /// the same loop in the remote python shim), so joining it to an unrelated project
  /// would hand it another project's graph to print.
  private func joinSidebars(
    to store: GraphStore, at path: String, excluding opener: UUID, lease: ProjectTransferLease?
  ) async {
    for id in sidebarConnections where id != opener {
      guard currentProjectOpen(path, store: store, lease: lease) else { return }
      guard let channel = connections[id] else { continue }
      connectionProjectPaths[id, default: []].insert(path)
      _ = await store.addConnection(id: id, channel: channel)
      if RemoteDaemons.isServing, connections[id] !== channel {
        await store.removeConnection(id)
        continue
      }
      guard currentProjectOpen(path, store: store, lease: lease) else { return }
      guard connections[id] === channel else { continue }
      await store.setCapabilities(connectionCapabilities[id] ?? [], for: id)
      guard currentProjectOpen(path, store: store, lease: lease) else { return }
    }
  }

  /// Gives a removed remote project's host up, so another workspace can use it — unless
  /// another project here is still on that host. Closing a project does not come here:
  /// that keeps its loops running, and they need the host.
  private func releaseHost(of canonicalPath: String) async {
    guard let location = RemoteProjectLocation.parse(projectPath: canonicalPath) else { return }
    removedRemotePaths.insert(canonicalPath)
    let isStillUsed = stores.keys.contains { path in
      !removedRemotePaths.contains(path)
        && RemoteProjectLocation.parse(projectPath: path)?.authority == location.authority
    }
    guard !isStillUsed else { return }
    await releaseRemoteHost?(location)
  }

  private func close(_ canonicalPath: String, for connectionID: UUID) async -> LoopGraph? {
    var snapshot: LoopGraph?
    if let store = stores[canonicalPath] {
      await store.invalidateProjectTransfer()
      snapshot = await store.removeConnection(connectionID, leaveReplay: true)
    } else if let project = hostedProjects[canonicalPath] {
      snapshot = await project.leave(connectionID, leaveReplay: true)
    }
    connectionProjectPaths[connectionID]?.remove(canonicalPath)
    // Compared canonically, not literally: a project added before remote paths were
    // normalized is stored under the spelling it arrived with, and closing it sends that
    // spelling back through `canonicalize`. Filtering on the raw string left those rows
    // in the open set and un-closable.
    persistence.saveOpenProjects(
      persistence.loadOpenProjects().filter {
        Self.canonicalize($0, platformPaths: platformPaths) != canonicalPath
      })
    return snapshot
  }

  /// Clears out the empty twins a pre-normalization daemon left in the sidebar: a stored
  /// path that is only another stored path spelled differently — a trailing slash, a
  /// doubled separator — and whose graph never received a loop or a board post.
  ///
  /// Deliberately timid. A twin with anything in it is left exactly where it is: it is
  /// somebody's work, and folding it into the project it duplicates would make those
  /// loops vanish rather than be found. Its graph file is kept either way; only the
  /// sidebar entry and the recents row go, and re-opening the path brings both back.
  private func prunedOpenProjects() -> [String] {
    let stored = persistence.loadOpenProjects()
    let kept = stored.filter { path in
      let canonical = Self.canonicalize(path, platformPaths: platformPaths)
      // Only ever a *later* twin, so the first spelling of a project always survives even
      // when every stored spelling of it is a variant.
      guard path != canonical,
        stored.prefix(while: { $0 != path }).contains(where: {
          Self.canonicalize($0, platformPaths: platformPaths) == canonical
        })
      else { return true }
      let graph = writer.load(path: path)
      let isEmpty = (graph?.nodesAtAnyDepth.isEmpty ?? true) && (graph?.mailroom.isEmpty ?? true)
      if isEmpty { persistence.forgetProject(path: path) }
      return !isEmpty
    }
    if kept != stored { persistence.saveOpenProjects(kept) }
    return kept
  }

  /// Append rather than insert-at-front: the sidebar should come back in the order it
  /// was built up, not most-recent-first — that's what the recents list is for.
  ///
  /// Returns whether this was the open that added the project, which is what tells
  /// `open` there is news to push to the other sidebars: a re-open of something already
  /// in the set (every restored project, every `graphcode status` on a folder the app is
  /// already showing) is not.
  @discardableResult
  private func rememberOpen(_ canonicalPath: String) -> Bool {
    var open = persistence.loadOpenProjects()
    guard !open.contains(canonicalPath) else { return false }
    open.append(canonicalPath)
    persistence.saveOpenProjects(open)
    return true
  }

  // MARK: - Projects on another machine

  private enum Place {
    case here
    case hosted(HostedProject)
    /// It is being handed over. No store may be made for it.
    case held(String)
    case unknown(String)
  }

  private struct OpenRefusal: Error {
    let reason: String
    var ownerUnknown = false
  }

  /// Test seam: how a host is reached. Set before the first project is opened.
  func setHostLinkMaker(_ make: @escaping ProjectHub.MakeLink) { makeHostLink = make }

  func setWorkspaces(_ all: [Workspace]) { workspaces = all }

  private func place(of path: String) async -> Place {
    switch hub.owner(of: path) {
    case .mac:
      if hostedProjects[path] != nil { await followHosts() }
      if let refusal = ownership.refusal(path) {
        await letGo(path)
        return .unknown(refusal)
      }
      return holds.reason(path).map(Place.held) ?? .here
    case .host:
      if hostedProjects[path] == nil || stores[path] != nil { await followHosts() }
    case .unknown:
      // Only this process changes the list, so what it was when last read still holds.
      if stores[path] != nil { return .here }
    }
    if let project = hostedProjects[path] { return .hosted(project) }
    return .unknown(
      "graphcode cannot read which projects other machines own (\(DelegatedProjects.fileName)), "
        + "so it will not open \(path).")
  }

  /// The host deletes the loops and goes on owning the project. This machine's own copy from
  /// before the handover goes only once the host has answered: it is what would come back, and
  /// start, if the project were ever taken off the list.
  private func deleteLoops(
    of project: HostedProject, for connectionID: UUID, mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    do {
      return try await gate.work(on: project.path) {
        await self.deleteLoopsThere(of: project, for: connectionID, mode: mode)
      }
    } catch {
      return ProjectRegistryCommandResult(error: "\(error)")
    }
  }

  private func deleteLoopsThere(
    of project: HostedProject, for connectionID: UUID, mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    let path = project.path
    guard closingProjectPaths.insert(path).inserted else {
      return ProjectRegistryCommandResult(error: "The project is already closing.")
    }
    defer { closingProjectPaths.remove(path) }
    if let reason = await hub.deleteLoops(of: path, limit: Self.hostLimit(mode)) {
      return ProjectRegistryCommandResult(error: reason)
    }
    _ = await close(path, for: connectionID)
    persistence.forgetProject(path: path)
    for node in writer.load(path: path)?.nodesAtAnyDepth ?? [] {
      NodeMemory.remove(projectPath: path, nodeID: node.id)
    }
    writer.forget(path: path)
    persistence.deleteGraph(path: path)
    let listed = DaemonEvent.recentProjectsListed(persistence.loadRecentProjects())
    if case .v1 = mode { await send(listed, to: connectionID) }
    return ProjectRegistryCommandResult(response: listed)
  }

  /// Within the 10 seconds a v1 client reads for, with room for the answer to travel.
  private static let v1HostLimit: Duration = .seconds(8)
  private static let v2HostLimit: Duration = .seconds(30)

  private static func hostLimit(_ mode: DaemonProtocolMode) -> Duration {
    if case .v1 = mode { v1HostLimit } else { v2HostLimit }
  }

  /// Runs a v1 client's command to another machine beside its other commands, in order among
  /// themselves. One window sends everything over one connection, and a slow host must not
  /// hold up what it asks of a project on this machine.
  private func runApart(
    _ command: DaemonCommand, connectionID: UUID, reply: ReplySlip?
  ) -> Bool {
    let named: String
    switch command {
    case .graphCommand(let path, _), .mailbox(let path, _), .deleteProjectGraph(let path):
      named = path
    default: return false
    }
    guard !hostedProjects.isEmpty, RemoteProjectLocation.parse(projectPath: named) != nil,
      v1Mode(of: connectionID, for: command) != nil,
      case .project(let path) = routing(
        for: named, isSidebar: sidebarConnections.contains(connectionID)),
      let project = hostedProjects[path], hub.owner(of: path) == .host
    else { return false }
    let id = UUID()
    let before = hostedTails[connectionID]?.task
    let task = Task {
      await before?.value
      let result: ProjectRegistryCommandResult
      switch command {
      case .graphCommand(_, let inner):
        await project.hold(connectionID)
        result = await run(inner, in: project, for: connectionID, mode: .v1)
      case .mailbox(_, let query):
        result = await read(query, in: project, for: connectionID, mode: .v1)
      case .deleteProjectGraph:
        result = await deleteLoops(of: project, for: connectionID, mode: .v1)
      default: return
      }
      if let error = result.error {
        noteRefusal(of: command, from: connectionID, error)
        await send(.errorOccurred(error), to: connectionID)
      }
      await reply?.give(result.reply)
      // After the error, which a client that reads one frame has to read first.
      await project.release(connectionID)
      if hostedTails[connectionID]?.id == id { hostedTails.removeValue(forKey: connectionID) }
    }
    hostedTails[connectionID] = (id, task)
    return true
  }

  private func run(
    _ inner: GraphCommand, at path: String, for connectionID: UUID, mode: DaemonProtocolMode,
    isAbandoned: Bool = false, reply: ReplySlip? = nil
  ) async -> ProjectRegistryCommandResult {
    // Nobody but its sender should hear why an abandoned command was refused.
    let broadcastErrors: Bool = if case .v1 = mode { !isAbandoned } else { false }
    // Routed the same way the open was, so a client that had its path redirected to the
    // project containing it addresses that project here too. Without the second half,
    // the open would land on one graph and every command after it on nothing at all —
    // silently, which is how a `node create` could look like it hung.
    switch routing(for: path, isSidebar: sidebarConnections.contains(connectionID)) {
    case .project(let canonicalPath):
      switch await place(of: canonicalPath) {
      case .here, .held: break
      case .unknown(let reason):
        let refused = ProjectRegistryCommandResult(error: reason)
        // Older messages for the new owner are still held here, and it goes behind them.
        guard inner.maySaveForLater, holds.reason(canonicalPath) != nil else { return refused }
        return await gated(inner, in: canonicalPath, for: connectionID, mode: mode) {
          refused
        }
      case .hosted(let project):
        return await run(inner, in: project, for: connectionID, mode: mode)
      }
      return await gated(inner, in: canonicalPath, for: connectionID, mode: mode) {
        guard let store = await self.stores[canonicalPath] else {
          return ProjectRegistryCommandResult(error: "\(path) isn't open — open it first.")
        }
        if inner.maySaveForLater, !isAbandoned, await self.isEnding {
          var refused = ProjectRegistryCommandResult(
            error: "not accepted: graphcoded is ending, as it does at an update. "
              + "Send it again in a few seconds.")
          refused.isHeld = true
          return refused
        }
        let v2PayloadLimit: Int? =
          if case .v2 = mode { FramedMessageIO.v2MaxPayloadBytes } else { nil }
        let requester: UUID? = if case .v1 = mode, !isAbandoned { connectionID } else { nil }
        let result = await store.handle(
          inner, from: requester,
          serializeCommands: true,
          broadcastErrors: broadcastErrors,
          v2PayloadLimit: v2PayloadLimit,
          reply: reply)
        switch result {
        case .applied(let graph):
          return ProjectRegistryCommandResult(response: .graphChanged(graph))
        case .rejected(let message, _): return ProjectRegistryCommandResult(error: message)
        }
      }
    case .refused(let reason):
      return ProjectRegistryCommandResult(error: reason)
    }
  }

  private func run(
    _ command: GraphCommand, in project: HostedProject, for connectionID: UUID,
    mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    await gated(command, in: project.path, for: connectionID, mode: mode) {
      await self.runThere(command, in: project, for: connectionID, mode: mode)
    }
  }

  private func runThere(
    _ command: GraphCommand, in project: HostedProject, for connectionID: UUID,
    mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    // A message is saved before this waits, so its sender need not wait as long.
    let limit = command.maySaveForLater ? Self.v1HostLimit : Self.hostLimit(mode)
    let waitsForHost: String?
    switch await hub.run(command, in: project.path, limit: limit) {
    case .failed(let reason): return ProjectRegistryCommandResult(error: reason)
    case .unknown(let reason): return .unknown(reason)
    case .done: waitsForHost = nil
    case .waitsFor(let host): waitsForHost = host
    case .saved:
      waitsForHost = RemoteProjectLocation.parse(projectPath: project.path)
        .map(DelegatedProjects.host)
    }
    var graph: LoopGraph?
    if case .v1 = mode {
      graph = await project.answer(connectionID, waitsForHost: waitsForHost)
    } else {
      graph = await project.current
      graph?.waitsForHost = waitsForHost
    }
    return ProjectRegistryCommandResult(response: graph.map(DaemonEvent.graphChanged))
  }

  private func nodModels(
    _ wish: NodWish?, for path: String?, mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    if let path {
      switch routing(for: path, isSidebar: false) {
      case .refused(let reason): return ProjectRegistryCommandResult(error: reason)
      case .project(let project):
        switch await place(of: project) {
        case .here: break
        case .unknown(let reason): return ProjectRegistryCommandResult(error: reason)
        case .held(let reason):
          return ProjectRegistryCommandResult(
            error: HandoverGate.Held(reason: reason).description)
        case .hosted:
          let answer = await hub.ask(
            .nodModels(projectPath: project, wish: wish), about: project,
            limit: Self.hostLimit(mode), catchesUp: false)
          switch answer {
          case .success(.nodModels(let told)?):
            return ProjectRegistryCommandResult(response: .nodModels(told))
          case .success: return ProjectRegistryCommandResult(error: "\(project) did not answer")
          case .failure(let failure): return ProjectRegistryCommandResult(error: failure.reason)
          }
        }
        if let refusal = NodAvailability.refusal(forProjectAt: project) {
          return ProjectRegistryCommandResult(error: refusal.sentence)
        }
      }
    } else if let refusal = NodAvailability.refusal(forProjectAt: nil) {
      return ProjectRegistryCommandResult(error: refusal.sentence)
    }
    return ProjectRegistryCommandResult(
      response: .nodModels(NodModelDesk.here(directory: persistenceDirectory).answer(wish)))
  }

  private lazy var nodDesk = NodHostDesk(directory: persistenceDirectory)

  private func read(
    _ query: MailboxQuery, in project: HostedProject, for connectionID: UUID,
    mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    let answer = await hub.posts(query, in: project.path, limit: Self.hostLimit(mode))
    switch answer {
    case .failure(let failure):
      return failure.isUnknown
        ? .unknown(failure.reason) : ProjectRegistryCommandResult(error: failure.reason)
    case .success(let event):
      guard case .mailbox = event, let event else {
        return ProjectRegistryCommandResult(error: "\(project.path) returned no mail")
      }
      if case .v1 = mode { await send(event, to: connectionID) }
      return ProjectRegistryCommandResult(response: event)
    }
  }

  /// On the Mac this passes the request on, and on the host it is answered.
  private func answer(
    _ request: NodHostRequest, about nodeID: UUID, in path: String,
    for channel: DaemonConnectionChannel
  ) async -> ProjectRegistryCommandResult {
    guard NodRuntimeLocator.isRampedOn else {
      return ProjectRegistryCommandResult(error: NodAvailability.Refusal.notEnabled.sentence)
    }
    switch routing(for: path, isSidebar: false) {
    case .refused(let reason): return ProjectRegistryCommandResult(error: reason)
    case .project(let project):
      switch await place(of: project) {
      case .unknown(let reason): return ProjectRegistryCommandResult(error: reason)
      case .held(let reason):
        return ProjectRegistryCommandResult(error: HandoverGate.Held(reason: reason).description)
      case .hosted:
        // A host reaches this Mac's daemon through `hub.sock`, and could answer for the person
        // what a chat on another host asks.
        guard await channel.isFromApp else {
          return ProjectRegistryCommandResult(
            error: "only GraphCode itself can use a chat on another machine; if it was just "
              + "updated, relaunch it")
        }
        let answer = await hub.ask(
          .nod(projectPath: project, nodeID: nodeID, request: request), about: project,
          limit: .seconds(15), catchesUp: false)
        switch answer {
        case .success(.nod(let told)?): return ProjectRegistryCommandResult(response: .nod(told))
        case .success: return ProjectRegistryCommandResult(error: "\(project) did not answer")
        case .failure(let failure):
          if failure.isUnknown, case .command = request {
            return ProjectRegistryCommandResult(response: .nod(.command(.unknown)))
          }
          return ProjectRegistryCommandResult(error: failure.reason)
        }
      case .here:
        guard RemoteDaemons.isHost(directory: persistenceDirectory),
          let loop = await stores[project]?.graph.nodesAtAnyDepth.first(where: { $0.id == nodeID }),
          loop.backend == .nod
        else { return ProjectRegistryCommandResult(error: "there is no such Nod loop there") }
        do {
          return ProjectRegistryCommandResult(
            response: .nod(try await nodDesk.answer(request, about: nodeID, in: project)))
        } catch let refusal as NodHostDesk.Refusal {
          return ProjectRegistryCommandResult(error: refusal.reason)
        } catch {
          return ProjectRegistryCommandResult(error: error.localizedDescription)
        }
      }
    }
  }

  /// On a host, answers a v1 client's command about anything this machine does not own.
  /// The Mac's own link speaks v2 and never comes here. Nil when the command is for this
  /// machine to carry out.
  private func runThroughHub(_ command: DaemonCommand, connectionID: UUID) async -> OwnReply? {
    guard RemoteDaemons.isHost(directory: persistenceDirectory),
      let mode = v1Mode(of: connectionID, for: command)
    else { return nil }
    let channel = connections[connectionID]
    let deadline = HubGateway.answerBy
    var command = command
    var mayOpen = true
    switch command {
    case .listRecentProjects:
      let own = persistence.loadRecentProjects()
      let known = Set(own.map(\.path))
      let theirs = await gateway.recentProjects().filter { !known.contains($0.path) }
      await send(.recentProjectsListed(own + theirs), to: connectionID)
      return .accepted(waitsForHost: nil)
    case .openGlobalGraph: break
    default:
      guard let path = command.projectPath else { return nil }
      if !HubGateway.isForeign(path) {
        guard !sidebarConnections.contains(connectionID), !isKnownHere(path) else { return nil }
        switch await gateway.reach(folder: path) {
        case .refused(let reason):
          noteRefusal(of: command, from: connectionID, reason)
          await send(.errorOccurred(reason), to: connectionID)
          return .refused(reason)
        // The Mac refuses to open an unknown name of a remote project, but not of a folder.
        case .name(path, let isCurrent): mayOpen = isCurrent
        case .name(let name, _):
          let names = ProjectNames([.init(macName: name, hostName: path)])
          do {
            command = try names.translate(command, to: .mac)
          } catch {
            let reason = "this cannot be sent to the Mac: \(error)"
            await send(.errorOccurred(reason), to: connectionID)
            return .refused(reason)
          }
        }
      }
    }
    if let queued = await queueBehindHeld(command, for: connectionID, mode: mode) { return queued }
    let sent = command
    let outcome = await gateway.run(
      sent, mayOpen: mayOpen, for: connectionID, by: deadline
    ) { data in
      do {
        guard let channel else { throw FramedMessageIO.IOError.connectionClosed }
        try await channel.sendEncodedV1Event(data)
      } catch {
        guard
          case .errorOccurred(let reason) = try? JSONDecoder().decode(DaemonEvent.self, from: data)
        else { return }
        await self.noteRefusal(of: sent, from: connectionID, reason)
      }
    }
    // It may have left while the Mac was thinking, and then nothing else ends its passage.
    if channel == nil || connections[connectionID] !== channel { await gateway.leave(connectionID) }
    return outcome
  }

  private func isKnownHere(_ path: String) -> Bool {
    let canonicalPath = Self.canonicalize(path, platformPaths: platformPaths)
    let known = knownProjectPaths()
    return known.contains(canonicalPath)
      || Self.project(containing: canonicalPath, in: known) != nil
  }

  /// A message whose sender was told that it is saved, and that will never arrive.
  func tellSender(of command: GraphCommand, _ reason: String) async {
    let sender = command.sendingLoop
    DaemonLog.shared.record(
      "message-given-up",
      [
        ("command", command.kindName), ("from", sender?.uuidString ?? "a person"),
        ("reason", reason),
      ])
    if let sender, await tell(sender, reason) { return }
    for id in sidebarConnections {
      await send(
        .errorOccurred("A message that was saved could not be delivered: \(reason)"), to: id)
    }
  }

  /// Which messages they are is only known on the host.
  func leftoversGivenUp(on host: String) async {
    for id in sidebarConnections {
      await send(
        .errorOccurred(
          "\(host) could not be reached for 30 days. Messages that were saved there may be lost."),
        to: id)
    }
  }

  /// Tells a loop, here or on a host, that a message it sent earlier will never arrive. False
  /// when it is gone.
  private func tell(_ sender: UUID, _ reason: String) async -> Bool {
    for (path, store) in stores
    where await store.graph.nodesAtAnyDepth.contains(where: { $0.id == sender }) {
      NodeMemory.append(
        "A message you sent to another machine was not delivered: \(reason)", projectPath: path,
        nodeID: sender, baseURL: persistenceDirectory)
      return true
    }
    for (path, project) in hostedProjects {
      guard await project.current?.nodesAtAnyDepth.contains(where: { $0.id == sender }) == true
      else { continue }
      let notice = GraphCommand.messageNode(
        sender, text: "A message you sent to another machine was not delivered: \(reason)",
        from: nil, followUp: true)
      // Not awaited: the caller is an outbox in the middle of a pass, perhaps this host's own.
      Task { await hub.run(notice, in: path, limit: Self.v1HostLimit) }
      return true
    }
    return false
  }

  /// Follows the list of handed-over projects: one that a host now owns gives up its store,
  /// and one that came back gets a store again. Costs one look for the file while nothing
  /// was ever handed over, and never waits for a host.
  func followHosts() async {
    await followOwners()
    guard !hostedProjects.isEmpty || hub.hasList else { return }
    let writer = self.writer
    let now = await hub.follow { writer.load(path: $0) }
    if now.pass > hubPass {
      hubPass = now.pass
      hostedProjects = now.projects
    }
    for (path, project) in hostedProjects {
      if let store = stores.removeValue(forKey: path) {
        await move(path, from: store, to: project)
      } else if settledPaths.remove(path) != nil {
        for id in clients(of: path) { await join(id, to: project) }
      }
    }
    await handoverDesk.bringNod()
    for path in now.returned {
      // What the host left in the file is newer.
      writer.dropFailed(path: path)
      // Loading a remote project dials its host.
      Task { await self.takeBack(path) }
    }
  }

  /// An app can ask before anything else made this daemon read who runs what. Only then,
  /// because every look at the list is itself a change that is told.
  private func hostStatuses() async -> [HostStatus] {
    if hubPass == 0 { await followHosts() }
    var statuses = await hub.statuses()
    for index in statuses.indices { statuses[index].update = hostUpdates[statuses[index].host] }
    return statuses
  }

  func show(_ update: HostStatus.Update?, of host: String) async {
    guard hostUpdates[host] != update else { return }
    hostUpdates[host] = update
    await hostBoard.changed()
  }

  private func move(_ path: String, from store: GraphStore, to project: HostedProject) async {
    writer.dropFailed(path: path)
    for id in clients(of: path) {
      await store.removeConnection(id)
      await join(id, to: project)
    }
    Task { await store.finishQueuedCommands() }
  }

  private func takeBack(_ path: String) async {
    guard hub.owner(of: path) == .mac, ownership.refusal(path) == nil, holds.reason(path) == nil,
      !closingProjectPaths.contains(path),
      persistence.loadOpenProjects().contains(where: {
        Self.canonicalize($0, platformPaths: platformPaths) == path
      })
    else { return }
    await openForClients(path)
  }

  private func openForClients(_ path: String) async {
    let store = await store(forProjectPath: path)
    for id in clients(of: path) {
      guard stores[path] === store, let channel = connections[id] else { continue }
      await store.addConnection(
        id: id, channel: channel, capabilities: connectionCapabilities[id] ?? [])
      if connections[id] !== channel { await store.removeConnection(id) }
    }
  }

  /// Gives up the stores of projects whose record names the other side, and opens those again
  /// that are this machine's once more. Never waits for a host.
  private func followOwners() async {
    for path in stores.keys where ownership.refusal(path) != nil { await letGo(path) }
    for path in letGoPaths where ownership.refusal(path) == nil {
      letGoPaths.remove(path)
      Task { await self.takeBack(path) }
    }
    for path in ownership.takePostponed() { askOwner(of: path) }
  }

  /// A launch script on the project's host refused to act for this Mac (`OutdatedNotices`).
  public func hostSaysOutdated(_ projectPath: String) {
    let path = Self.canonicalize(projectPath, platformPaths: platformPaths)
    guard hub.owner(of: path) == .mac, !removedRemotePaths.contains(path) else { return }
    ownership.noteOutdated(path)
    askOwner(of: path)
  }

  private func letGo(_ path: String) async {
    guard let store = stores.removeValue(forKey: path) else { return }
    letGoPaths.insert(path)
    if ownership.right(toWrite: path) == .gone { writer.dropFailed(path: path) }
    invalidateTransfer(path)
    for id in clients(of: path) { await store.removeConnection(id) }
    Task { await store.finishQueuedCommands() }
  }

  private func askOwners() {
    for path in letGoPaths.union(stores.keys)
    where !removedRemotePaths.contains(path) && hub.owner(of: path) == .mac {
      askOwner(of: path)
    }
  }

  private func askOwner(of path: String) {
    Task {
      let before = ownership.refusal(path)
      await ownership.askHost(about: path)
      let refusal = ownership.refusal(path)
      guard refusal != before else { return }
      await followOwners()
      guard let refusal else { return }
      for id in clients(of: path) where sidebarConnections.contains(id) {
        await send(.errorOccurred(refusal), to: id)
      }
    }
  }

  // MARK: - As the host of a handover

  private func handle(_ command: HostHandoverCommand) async -> ProjectRegistryCommandResult {
    let path = Self.canonicalize(command.projectPath, platformPaths: platformPaths)
    guard RemoteProjectLocation.parse(projectPath: path) == nil else {
      return ProjectRegistryCommandResult(error: "This is not a project on this machine.")
    }
    do {
      switch command.action {
      case .freeze:
        try await settleArrival(path, within: .seconds(min(max(command.limit, 1), 3_600)))
        try await freeze(
          path, because: "The project is being taken back by a Mac.",
          within: .seconds(min(max(command.limit, 1), 3_600)))
      case .thaw: try await thaw(path)
      case .start: try await startOwned(path)
      case .letGo: try await handBack(path)
      case .delivered:
        guard arrivals.owned(path) != nil else { break }
        try arrivals.reach(.delivered, for: path)
        Task { await trySettling(path) }
      }
      return ProjectRegistryCommandResult()
    } catch HandoverFailure.refused(let reason) {
      return ProjectRegistryCommandResult(error: reason)
    } catch {
      return ProjectRegistryCommandResult(error: "\(error)")
    }
  }

  private func startOwned(_ path: String) async throws {
    guard (try? ProjectOwnership.read(path: path, in: persistenceDirectory))?.owner == .host else {
      throw HandoverFailure.refused("This machine does not own \(path).")
    }
    // An empty project in its place would look like lost work.
    guard writer.load(path: path) != nil else {
      throw HandoverFailure.refused("\(path) has no graph on this machine that can be read.")
    }
    remember(path)
    guard await holdBackMessages(path) else { return try await thaw(path) }
    try await start(path)
  }

  private func remember(_ path: String) {
    persistence.recordOpened(
      ProjectRef(path: path, name: Self.displayName(for: path), lastOpenedAt: Date()))
    rememberOpen(path)
  }

  /// Forgets a project that a Mac has taken back. Its files stay.
  private func handBack(_ path: String) async throws {
    guard case .theirs(.mac) = ProjectOwnership.hostVerdict(path: path, in: persistenceDirectory)
    else { throw HandoverFailure.refused("This machine still owns \(path).") }
    await letGo(path)
    let names = ProjectNames(
      hubNames.names.pairs + (arrivals.load(path)?.names.pairs ?? []))
    let gateway = self.gateway
    // On the disk for the Mac before the project is forgotten.
    try await gate.release(path) { held in
      guard names.macName(forHostName: path) != nil,
        case .relayedCommand(let renamed)? = try? names.translate(.relayedCommand(held), to: .mac)
      else { return .retryLater("this machine does not know what the Mac calls \(path)") }
      return await gateway.pass(renamed)
    } onRefused: { [weak self] held, reason in
      await self?.tellSender(of: held.command, reason)
    }
    holds.open(path)
    letGoPaths.remove(path)
    settledPaths.remove(path)
    persistence.saveOpenProjects(
      persistence.loadOpenProjects().filter {
        Self.canonicalize($0, platformPaths: platformPaths) != path
      })
    persistence.forgetProject(path: path)
    try arrivals.forget(path)
    try? appliedRecord(path).forgetApplied()
    heldSince[path] = nil
    try hubNames.replace(with: hubNames.names.pairs.filter { $0.hostName != path })
  }

  /// Opens what this machine owns and nobody has opened: the Mac can go away right after the
  /// owner has changed. One that a person closed here is still among the recent ones.
  private func adoptOwned() {
    let known = Set(persistence.loadRecentProjects().map(\.path) + persistence.loadOpenProjects())
    for record in ProjectOwnership.ownedByHost(in: persistenceDirectory) {
      let path = Self.canonicalize(record.path, platformPaths: platformPaths)
      guard !known.contains(path) else { continue }
      guard writer.load(path: path) != nil else {
        if unreadableOwned.insert(path).inserted {
          DaemonLog.shared.record("handover", [("owned_without_graph", path)])
        }
        continue
      }
      remember(path)
    }
  }

  /// Loops that were started before the handover call the project what the Mac calls it, and the
  /// Mac tells the names of its projects only after the owner has changed.
  private func translated(_ command: DaemonCommand) throws -> DaemonCommand {
    guard let path = command.projectPath, HubGateway.isForeign(path),
      hubNames.names.hostName(forMacName: path) == nil,
      RemoteDaemons.isHost(directory: persistenceDirectory),
      let arrival = arrivals.owned(macName: path)
    else { return try hubNames.translate(command) }
    return try ProjectNames(hubNames.names.pairs + arrival.names.pairs)
      .translate(command, to: .host)
  }

  /// A message for a project that a Mac has taken back, while older ones are still held here for
  /// it: it has to queue behind those. Nil when nothing is held any more.
  private func queueBehindHeld(
    _ command: DaemonCommand, for connectionID: UUID, mode: DaemonProtocolMode
  ) async -> OwnReply? {
    guard case .graphCommand(let macName, let message) = command, message.maySaveForLater,
      let arrival = arrivals.all(macName: macName).first(where: {
        holds.reason($0.project) != nil
      }),
      case .graphCommand(let path, let renamed)? = try? ProjectNames(
        hubNames.names.pairs + arrival.names.pairs
      ).translate(command, to: .host)
    else { return nil }
    let relayed = RelayedCommand(origin: "handover", projectPath: path, command: renamed)
    do {
      if try await gate.perform(relayed, { true }) == true { return nil }
      return await answerSaved(in: path, for: connectionID, mode: mode).reply
    } catch {
      await send(.errorOccurred("\(error)"), to: connectionID)
      return .refused("\(error)")
    }
  }

  /// Opens a project for its first command when `adoptOwned` has not come by yet.
  private func noteArrival(of command: DaemonCommand) async {
    guard let named = command.projectPath, !HubGateway.isForeign(named),
      RemoteDaemons.isHost(directory: persistenceDirectory)
    else { return }
    let path = Self.canonicalize(named, platformPaths: platformPaths)
    await holdBackMessages(path)
    guard stores[path] == nil, !isKnownHere(path), arrivals.owned(path) != nil else { return }
    adoptOwned()
    guard isKnownHere(path), holds.reason(path) == nil, ownership.refusal(path) == nil else {
      return
    }
    await openForClients(path)
  }

  /// From the moment this host owns a project until everything older has reached it. False when
  /// that is over, or there is nothing to wait for.
  @discardableResult
  private func holdBackMessages(_ path: String) async -> Bool {
    let arrivals = self.arrivals
    let isArriving = { @Sendable in arrivals.owned(path).map { $0.stage != .settled } ?? false }
    guard isArriving() else { return false }
    if heldSince[path] == nil { heldSince[path] = .now }
    return await gate.saveMessages(path, if: isArriving)
  }

  func followArrivals(now: ContinuousClock.Instant = .now) async {
    for arrival in arrivals.allOwned() where arrival.stage != .settled {
      let path = arrival.project
      guard await holdBackMessages(path), holds.reason(path) == nil, isReadyToSettle(arrival, now)
      else { continue }
      // Beside this pass, which has other projects to look after.
      let since = heldSince[path] ?? now
      let isOverdue = since.duration(to: now) >= .seconds(HandoverArrivals.longestSettling)
      Task { await trySettling(path, givingUpOnOlder: isOverdue) }
    }
  }

  private func trySettling(_ path: String, givingUpOnOlder: Bool = false) async {
    // Another pass is at it, which is no trouble unless it lasts.
    if !givingUpOnOlder, settling.contains(path) || releasing.contains(path) { return }
    do {
      try await settleArrival(path, givingUpOnOlder: givingUpOnOlder)
      settlingTrouble[path] = nil
    } catch {
      let reason = "\(error)"
      guard settlingTrouble.updateValue(reason, forKey: path) != reason else { return }
      let older = await gateway.waitingCount(for: arrivals.load(path)?.macName ?? path)
      let held = try? await gate.saved(path).count
      DaemonLog.shared.record(
        "arrival-waits",
        [
          ("path", path), ("older", older.map(String.init) ?? "unknown"),
          ("held", held.map(String.init) ?? "unknown"), ("reason", reason),
        ])
    }
  }

  /// By the clock of the wall, so that a restart does not begin again, and by this daemon's own
  /// time, so that a wrong clock does not make it longer. Whichever ends first.
  private func isReadyToSettle(
    _ arrival: HandoverArrivals.Arrival, _ now: ContinuousClock.Instant
  ) -> Bool {
    if arrival.stage != .waiting || arrivals.hasWaitedLongEnough(arrival.project) { return true }
    guard let since = heldSince[arrival.project] else { return false }
    return since.duration(to: now) >= .seconds(HandoverArrivals.longestWait)
  }

  /// Brings what loops sent to the Mac before this host owned the project, and then what they
  /// sent since. Everything it rests on is on the disk, so a killed daemon goes on with it.
  ///
  /// `givingUpOnOlder` lets the new ones go although some that waited for the Mac cannot be
  /// applied yet. Those stay saved, and come later.
  private func settleArrival(
    _ path: String, within limit: Duration = .zero, givingUpOnOlder: Bool = false
  ) async throws {
    let deadline = ContinuousClock.now + limit
    while settling.contains(path) {
      guard ContinuousClock.now < deadline else {
        throw HandoverFailure.unreachable("the messages are being handed on already")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    guard let arrival = arrivals.owned(path), arrival.stage != .settled else { return }
    settling.insert(path)
    defer { settling.remove(path) }
    try arrivals.reach(.delivered, for: path)
    try await start(path)
    await gateway.drain()
    if !givingUpOnOlder, await gateway.isWaiting(for: arrival.macName) {
      throw HandoverFailure.unreachable("older messages could not be handed on yet")
    }
    try await release(path) { [arrivals] in try arrivals.reach(.settled, for: path) }
    heldSince[path] = nil
  }

  /// A message that was saved for the Mac about a project this host owns by now. Nil when it is
  /// for the Mac.
  private func applyHere(_ relayed: RelayedCommand) async -> RelayReply? {
    guard let arrival = arrivals.owned(macName: relayed.projectPath) else { return nil }
    guard arrival.stage != .waiting else {
      return .retryLater("the Mac may still bring older messages")
    }
    guard
      case .relayedCommand(let here)? = try? arrival.names.translate(
        .relayedCommand(relayed), to: .host)
    else { return .retryLater("\(arrival.project) cannot take it yet") }
    return await receive(here)
  }

  /// Works again on projects whose Mac has not been heard of for too long.
  func followHandovers(now: ContinuousClock.Instant = .now) async {
    #if !os(Windows)
      guard !isFollowingHandovers else { return }
      isFollowingHandovers = true
      defer { isFollowingHandovers = false }
      let freezes = HandoverFreezes(supportDirectory: persistenceDirectory)
      for record in ProjectOwnership.ownedByHost(in: persistenceDirectory) {
        let path = Self.canonicalize(record.path, platformPaths: platformPaths)
        let sign = freezes.sign(of: path)
        guard thawClock.isDue(path, sign: sign, now: now), let sign else { continue }
        let (raiseNumber, directory) = (raiseNumber, persistenceDirectory)
        let isOurs = await HandoverMarks(supportDirectory: directory).whileIdle {
          // Read again: a call that ended just now can have changed either.
          guard freezes.sign(of: path) == sign,
            let still = try? ProjectOwnership.read(path: record.path, in: directory),
            still.owner == .host, still.number == record.number,
            await raiseNumber(record.path, record.number)
          else { return false }
          try? freezes.thawItself(path, sign: sign)
          return !freezes.isFrozen(path)
        }
        guard isOurs == true else { continue }
        DaemonLog.shared.record("handover", [("thawed_itself", path)])
        try? await thaw(path)
      }
    #endif
  }

  func setRaiseNumber(_ raise: @escaping @Sendable (String, Int) async -> Bool) {
    raiseNumber = raise
  }

  // MARK: - Handing a project over

  /// Keeps `path` still: ends its work, saves it durably, and gives its store up. What says
  /// so after a restart is on the disk already.
  ///
  /// It throws when the project does not come to rest within `limit`, and the project then
  /// goes on as before. Again on a project that is still already, it writes the graph again.
  func freeze(_ path: String, because reason: String, within limit: Duration) async throws {
    let deadline = ContinuousClock.now + limit
    guard !closingProjectPaths.contains(path), !releasing.contains(path) else {
      throw HandoverFailure.refused("\(path) is being closed or released")
    }
    // First, and with no wait before it: from here on nobody makes a store for the project.
    holds.hold(path, because: reason)
    invalidateTransfer(path)
    await gate.hold(path, because: reason)
    do {
      try await gate.quiet(path, until: deadline)
      try await noteApplied(path)
      guard let store = stores[path] else { return try await saveAgain(path) }
      try await store.settle(within: ContinuousClock.now.duration(to: deadline))
      stores.removeValue(forKey: path)
      settledPaths.insert(path)
      for id in clients(of: path) { await store.removeConnection(id) }
    } catch {
      // Without a store it was still already, and only an undo may let it go.
      if stores[path] != nil {
        holds.open(path)
        try? await release(path)
      }
      throw error
    }
  }

  /// A file written by an older version lacks fields, and the copy would be refused.
  private func saveAgain(_ path: String) async throws {
    guard let graph = writer.load(path: path) else {
      throw HandoverFailure.refused("\(path) has no graph on the disk that can be read")
    }
    let writer = self.writer
    let isSaved = await withCheckedContinuation { continuation in
      writer.saveDurably(graph) { continuation.resume(returning: $0) }
    }
    guard isSaved else { throw HandoverFailure.refused("the project could not be saved to disk") }
  }

  private func appliedRecord(_ path: String) -> HandoverRelayed {
    HandoverRelayed(supportDirectory: persistenceDirectory, project: path)
  }

  /// Once the project is quiet, so that nothing for it is still being applied. What the owner
  /// before this one had applied goes on to the next.
  private func noteApplied(_ path: String) async throws {
    _ = try openRelayReceiver()
    try await learnApplied(path)
    guard let ids = await relayLedger?.idsByOrigin else { return }
    try appliedRecord(path).saveApplied(ids)
  }

  /// The file goes last: a daemon killed before that reads it again, which changes nothing.
  private func learnApplied(_ path: String) async throws {
    guard let ids = try appliedRecord(path).learnedIDs() else { return }
    _ = try openRelayReceiver()
    guard let ledger = relayLedger else { return }
    try await ledger.learn(ids)
    try appliedRecord(path).forgetLearned()
  }

  /// Opens a project that `freeze` kept still, from the disk. Commands are held until `release`.
  func start(_ path: String) async throws {
    // Read before the project is opened, or it would no longer count as held.
    _ = await gate.reason(path)
    if let refusal = ownership.refusal(path) { throw HandoverFailure.refused(refusal) }
    // Failing here is no reason to keep the project closed: `receive` asks again.
    try? await learnApplied(path)
    holds.open(path)
    guard stores[path] == nil else { return }
    let isOpen = persistence.loadOpenProjects().contains {
      Self.canonicalize($0, platformPaths: platformPaths) == path
    }
    // One that a person closed before a restart stays closed, unless it has mail to take.
    let hasMail = try await !gate.saved(path).isEmpty
    guard settledPaths.remove(path) != nil || isOpen || hasMail, stores[path] == nil else { return }
    await openForClients(path)
  }

  /// Gives the messages held on this machine to the project's store, then takes commands again.
  func release(
    _ path: String, onEmpty: @escaping @Sendable () throws -> Void = {}
  ) async throws {
    guard releasing.insert(path).inserted else {
      throw HandoverFailure.unreachable("the messages are being handed on already")
    }
    defer { releasing.remove(path) }
    try await gate.release(path) { [weak self] held in
      guard let self else { return .unreachable }
      if RemoteDaemons.isServing { return await self.receive(held) }
      // The flag went off, and nothing else here takes commands under an id.
      guard let store = await self.stores[path] else { return .unreachable }
      if case .rejected(let reason, _) = await store.handle(held.command, broadcastErrors: false) {
        return .refused(reason)
      }
      return .applied
    } onRefused: { [weak self] held, reason in
      await self?.tellSender(of: held.command, reason)
    } onEmpty: {
      try onEmpty()
    }
    try? appliedRecord(path).forgetApplied()
  }

  func thaw(_ path: String) async throws {
    try await start(path)
    try await release(path)
  }

  /// On the Mac, before a project is taken back: holds new commands for it, and waits until
  /// its host has the older ones. When that fails the project stays held.
  func holdForHost(_ path: String, because reason: String, within limit: Duration) async throws {
    let deadline = ContinuousClock.now + limit
    holds.hold(path, because: reason)
    await gate.hold(path, because: reason)
    try await gate.quiet(path, until: deadline)
    try await hub.sendAll(for: path, until: deadline)
  }

  /// Gives the messages held on this Mac to the project's host, then takes commands again.
  /// False when the host does not have them all by the time it stops waiting for them.
  func handOn(_ path: String) async throws -> Bool {
    guard releasing.insert(path).inserted else {
      throw HandoverFailure.unreachable("the messages are being handed on already")
    }
    defer { releasing.remove(path) }
    let hub = self.hub
    try await gate.release(path) { held in
      await hub.forward(held, to: path).reply
    } onRefused: { [weak self] held, reason in
      await self?.tellSender(of: held.command, reason)
    }
    try? appliedRecord(path).forgetApplied()
    holds.open(path)
    let deadline = ContinuousClock.now + .seconds(HandoverArrivals.longestWait)
    do { try await hub.sendAll(for: path, until: deadline) } catch { return false }
    return true
  }

  /// A daemon that died during a release left messages that nobody else comes back for.
  private func releaseUnfinished() async {
    guard gate.hasSavedAnything else { return }
    let open = prunedOpenProjects().map { Self.canonicalize($0, platformPaths: platformPaths) }
    for path in Set(open).union(stores.keys)
    where !releasing.contains(path) && hub.owner(of: path) == .mac
      && ownership.refusal(path) == nil
    {
      // Beside this pass: a host that is down holds a load up.
      if await gate.isUnfinished(path) { Task { try? await self.thaw(path) } }
    }
  }

  /// Runs `body` unless the project is held. A message is then saved here, and anything else
  /// is refused.
  private func gated(
    _ command: GraphCommand, in path: String, for connectionID: UUID, mode: DaemonProtocolMode,
    _ body: @Sendable () async -> ProjectRegistryCommandResult
  ) async -> ProjectRegistryCommandResult {
    do {
      let relayed = RelayedCommand(origin: "handover", projectPath: path, command: command)
      if let result = try await gate.perform(relayed, body) { return result }
    } catch {
      var refused = ProjectRegistryCommandResult(error: "\(error)")
      refused.isHeld = true
      return refused
    }
    return await answerSaved(in: path, for: connectionID, mode: mode)
  }

  private func answerSaved(
    in path: String, for connectionID: UUID, mode: DaemonProtocolMode
  ) async -> ProjectRegistryCommandResult {
    var graph = await lastGraph(path)
    if await gate.reason(path) != nil {
      graph.waitsForHost =
        RemoteProjectLocation.parse(projectPath: path).map(DelegatedProjects.host) ?? HubRelay.peer
    }
    if case .v1 = mode { await send(.graphChanged(graph), to: connectionID) }
    return ProjectRegistryCommandResult(response: .graphChanged(graph))
  }

  private func heldRefusal(_ path: String) async -> ProjectRegistryCommandResult? {
    let reason = await gate.reason(path)
    guard let reason = reason ?? holds.reason(path) else { return nil }
    return ProjectRegistryCommandResult(error: HandoverGate.Held(reason: reason).description)
  }

  /// What to show of a project that has no store here.
  private func lastGraph(_ path: String) async -> LoopGraph {
    if let graph = await hostedProjects[path]?.current { return graph }
    let scope = LoopGraphScope(projectPath: path, name: Self.displayName(for: path))
    return (writer.load(path: path) ?? LoopGraph(scope: scope)).wireSnapshot()
  }

  /// Joins a window to a project that is held. It gets the store once there is one.
  private func show(
    _ path: String, to connectionID: UUID, _ channel: DaemonConnectionChannel
  ) async -> LoopGraph {
    connectionProjectPaths[connectionID, default: []].insert(path)
    let graph = await lastGraph(path)
    await channel.join(projectPath: path)
    try? await channel.sendConnectionSnapshot(.graphChanged(graph))
    persistence.recordOpened(
      ProjectRef(path: path, name: graph.project.name, lastOpenedAt: Date()))
    rememberOpen(path)
    return graph
  }

  private func clients(of path: String) -> [UUID] {
    connectionProjectPaths.filter { $0.value.contains(path) }.map(\.key)
  }

  @discardableResult
  private func join(_ id: UUID, to project: HostedProject) async -> LoopGraph? {
    guard let channel = connections[id] else { return nil }
    let graph = await project.join(
      id, channel: channel, capabilities: connectionCapabilities[id] ?? [])
    guard connections[id] === channel, connectionProjectPaths[id]?.contains(project.path) == true
    else {
      _ = await project.leave(id)
      return nil
    }
    // It may have announced them while it was joining.
    await project.setCapabilities(connectionCapabilities[id] ?? [], for: id)
    return graph
  }

  /// See `ProjectHub.missingSettings(on:)`.
  func missingSettings(on location: RemoteProjectLocation) async -> String? {
    await hub.missingSettings(on: location)
  }

  /// A machine's daemon belongs to one workspace, and loops there would not find a project
  /// that another one added.
  private func refusalToAdd(_ path: String) -> String? {
    guard let location = RemoteProjectLocation.parse(projectPath: path),
      !knownProjectPaths().contains(path)
    else { return nil }
    do {
      return try HostWorkspaces(besides: persistenceDirectory, among: workspaces)
        .owning(location).map {
          "graphcode on \(location.host) works for the workspace \($0) on this Mac. "
            + "Add \(path) there."
        }
    } catch {
      return "\(path) was not added: \(error.localizedDescription)."
    }
  }

  private func openAnywhere(
    _ path: String, for connectionID: UUID, channel: DaemonConnectionChannel
  ) async -> Result<LoopGraph, OpenRefusal> {
    let changed = OpenRefusal(
      reason: "The project or connection changed while opening; open it again.")
    switch await place(of: path) {
    case .unknown(let reason):
      return .failure(OpenRefusal(reason: reason, ownerUnknown: true))
    case .here:
      if let reason = refusalToAdd(path) { return .failure(OpenRefusal(reason: reason)) }
      return await open(path, for: connectionID, channel: channel).map(Result.success)
        ?? .failure(changed)
    case .held:
      guard !closingProjectPaths.contains(path), connections[connectionID] === channel else {
        return .failure(changed)
      }
      return .success(await show(path, to: connectionID, channel))
    case .hosted(let project):
      guard !closingProjectPaths.contains(path), connections[connectionID] === channel else {
        return .failure(changed)
      }
      connectionProjectPaths[connectionID, default: []].insert(path)
      let graph = await join(connectionID, to: project)
      guard connections[connectionID] === channel,
        connectionProjectPaths[connectionID]?.contains(path) == true
      else { return .failure(changed) }
      persistence.recordOpened(
        ProjectRef(
          path: path, name: graph?.project.name ?? Self.displayName(for: path),
          lastOpenedAt: Date()))
      if rememberOpen(path) {
        for id in sidebarConnections where id != connectionID && connections[id] != nil {
          connectionProjectPaths[id, default: []].insert(path)
          await join(id, to: project)
        }
      }
      guard let graph else {
        let trouble = await hub.trouble(with: path)
        return .failure(
          OpenRefusal(reason: trouble ?? "\(path) has not been sent by its machine yet."))
      }
      return .success(graph)
    }
  }

  // MARK: - Which project a named path belongs to

  enum PathRouting: Equatable {
    case project(String)
    case refused(String)
  }

  private func transferPath(
    _ path: String, connectionID: UUID, channel: DaemonConnectionChannel
  ) -> PathRouting {
    guard case .v2 = channel.mode else {
      return .refused("Project transfer requires daemon protocol v2.")
    }
    guard Self.isWellFormedProjectPath(path, platformPaths: platformPaths),
      path != LoopGraphScope.globalPath,
      RemoteProjectLocation.parse(projectPath: path) == nil
    else { return .refused("Project transfer requires a local project root.") }
    let root = Self.canonicalize(path, platformPaths: platformPaths)
    if let refusal = ownership.refusal(root) { return .refused(refusal) }
    guard path == root, !closingProjectPaths.contains(root), stores[root] != nil,
      transferOpens[root]?.committed == true,
      transferOpens[root]?.lease.isActive == true,
      connectionProjectPaths[connectionID]?.contains(root) == true,
      persistence.loadOpenProjects().contains(where: {
        Self.canonicalize($0, platformPaths: platformPaths) == root
      })
    else {
      return .refused("The canonical project root is not open on this connection.")
    }
    return .project(root)
  }

  /// Where a path a client named should be routed, and whether it may become a *new*
  /// project rather than an existing one.
  ///
  /// Opening is create-if-missing, because that is how a folder becomes a project at all:
  /// `graphcode status <folder>` from a shell is a supported way to add one. What that
  /// missed is that most paths a *loop* names are not new projects — they are its own
  /// worktree, its working directory, or its project's path spelled slightly differently.
  /// Each of those quietly became a second project: its own graph, its own recents entry,
  /// its own row in the sidebar under the same name, with the loops the agent then created
  /// inside it where nobody was looking. A codespace made it trivial to hit, since a
  /// remote path is never checked against a filesystem: every spelling of one was openable.
  ///
  /// So two kinds of path are never a new project when a shell client names them:
  ///
  /// - **A folder inside a project that already exists** is that project — a worktree
  ///   under the repository, a subdirectory, the remote path of a codespace already added.
  /// - **A remote path this daemon has never seen.** Remote projects are added in the app,
  ///   which validates the connection over ssh first; nothing typed at a shell can be
  ///   checked that way, so an unknown one is a typo or a spelling variant of a known one.
  ///
  /// The app is exempt from both, and is told apart by having asked for the whole open set
  /// (`sidebarConnections`): opening a nested folder or adding a remote host is a
  /// deliberate human act there, and refusing it would break Add Folder.
  func routing(for path: String, isSidebar: Bool) -> PathRouting {
    guard Self.isWellFormedProjectPath(path, platformPaths: platformPaths) else {
      return .refused(
        "\(path) isn't a project path — name an absolute folder, an ssh:// or codespace:// "
          + "project, or \(LoopGraphScope.globalPath).")
    }
    let canonicalPath = Self.canonicalize(path, platformPaths: platformPaths)
    guard canonicalPath != LoopGraphScope.globalPath else { return .project(canonicalPath) }
    let known = knownProjectPaths()
    if known.contains(canonicalPath) { return .project(canonicalPath) }
    if !isSidebar, let container = Self.project(containing: canonicalPath, in: known) {
      return .project(container)
    }
    if RemoteProjectLocation.parse(projectPath: canonicalPath) != nil {
      #if os(Windows)
        return .project(canonicalPath)
      #else
        guard isSidebar else {
          return .refused(
            "graphcode doesn't know a project at \(canonicalPath). Run `graphcode projects` "
              + "for the exact path; a remote repository or codespace is added in the app.")
        }
        return .project(canonicalPath)
      #endif
    }
    guard Self.isOpenable(canonicalPath, platformPaths: platformPaths) else {
      return .refused(
        "there's no folder at \(canonicalPath). Run `graphcode projects` for the paths "
          + "graphcode knows.")
    }
    return .project(canonicalPath)
  }

  /// Every project this daemon knows about, canonically spelled: what the sidebar has
  /// open, what recents remembers, and whatever is resident.
  private func knownProjectPaths() -> Set<String> {
    var paths = Set(
      persistence.loadOpenProjects().map {
        Self.canonicalize($0, platformPaths: platformPaths)
      })
    paths.formUnion(
      persistence.loadRecentProjects().map {
        Self.canonicalize($0.path, platformPaths: platformPaths)
      })
    paths.formUnion(stores.keys)
    paths.formUnion(hostedProjects.keys)
    return paths
  }

  /// The deepest known project a path lies inside — deepest so that a nested project a
  /// human deliberately opened wins over the repository around it.
  static func project(containing path: String, in known: Set<String>) -> String? {
    known
      .filter {
        $0 != LoopGraphScope.globalPath
          && (path.hasPrefix($0 + "/") || path.hasPrefix($0 + "\\"))
      }
      .max { $0.count < $1.count }
  }

  // MARK: - The global Orchestrator Graph

  /// Loads the one always-resident global graph
  /// (docs/02-graph-of-loops.md#the-orchestrator-graph--global-vs-project-scope).
  ///
  /// It's just another store keyed by a reserved path, which is what keeps persistence,
  /// broadcasting, and command routing identical to a project's. What makes it global is
  /// where its `.spawn` edges are allowed to point, not a separate code path.
  public func openGlobalGraph(for connectionID: UUID) async {
    guard let channel = connections[connectionID] else { return }
    await open(LoopGraphScope.globalPath, for: connectionID, channel: channel)
  }

  /// Delivers a cross-graph spawn into its target project.
  ///
  /// The target has to already be open. That's a real constraint rather than an
  /// oversight: instantiating into a project nobody has opened would start sessions
  /// against a folder the human isn't looking at, and silently. A dropped spawn is
  /// visible next time they open it; a secret one never is.
  ///
  /// Non-recursive by construction — the global graph spawns into project graphs, and
  /// nothing spawns back. Enforced here rather than trusted: a project graph naming the
  /// global path as its spawn target is refused.
  private func spawnIntoProject(
    _ targetPath: String, draft: NodeDraft, from source: String
  ) async {
    let canonicalPath = Self.canonicalize(targetPath, platformPaths: platformPaths)
    guard canonicalPath != LoopGraphScope.globalPath else { return }
    switch await place(of: canonicalPath) {
    case .here, .held: break
    case .unknown(let reason):
      return await spawnFailed(draft, into: canonicalPath, from: source, reason)
    case .hosted(let project):
      do {
        let answer = try await gate.work(on: canonicalPath) {
          await self.hub.run(.createNode(draft), in: project.path, limit: Self.v2HostLimit)
        }
        switch answer {
        case .failed(let reason), .unknown(let reason):
          await spawnFailed(draft, into: canonicalPath, from: source, reason)
        case .done, .saved, .waitsFor: break
        }
      } catch {
        await spawnFailed(draft, into: canonicalPath, from: source, "\(error)")
      }
      return
    }
    do {
      let answer = try await gate.work(on: canonicalPath) {
        await self.stores[canonicalPath]?.handle(.createNode(draft))
      }
      if case .rejected(let reason, _) = answer {
        await spawnFailed(draft, into: canonicalPath, from: source, reason)
      }
    } catch {
      await spawnFailed(draft, into: canonicalPath, from: source, "\(error)")
    }
  }

  /// Nobody waits for a spawn's answer, so its own graph's Mailroom says that it failed.
  private func spawnFailed(
    _ draft: NodeDraft, into target: String, from source: String, _ reason: String
  ) async {
    DaemonLog.shared.record("spawn-dropped", [("reason", reason)])
    guard GraphcodeSettingsStore.load().mailroomEnabled, let store = stores[source] else { return }
    let title = draft.title.prefix(80)
    let text =
      "The loop \"\(title)\" was not started in \(target.prefix(300)): \(reason.prefix(300))"
    await store.handle(.mailroomPost(text: text, topic: nil, from: nil))
  }

  // MARK: - Store lookup

  private func store(forProjectPath path: String) async -> GraphStore {
    if let existing = stores[path] { return existing }
    let scope = LoopGraphScope(projectPath: path, name: Self.displayName(for: path))
    let graph = writer.load(path: path) ?? LoopGraph(scope: scope)
    let persistence = self.persistence
    let replayStore = self.replayStore
    // A cross-graph spawn arrives here as a plain request; hopping through an unstructured
    // `Task` is what lets this actor re-enter itself to reach a *different* store without
    // deadlocking on its own isolation.
    let spawnIntoProject: @Sendable (String, NodeDraft) -> Void = { [weak self] target, draft in
      Task { await self?.spawnIntoProject(target, draft: draft, from: path) }
    }
    let onConnectionFailure: @Sendable (UUID) -> Void = { [weak self] connectionID in
      Task { await self?.removeConnection(connectionID) }
    }
    let removeMemory = memoryRemover
    let newStore = GraphStore(
      graph: graph,
      onGraphChanged: { [weak self, writer, persistsSynchronously] updatedGraph in
        // Handed to the writer and done: this closure runs on the store's actor, and a
        // write of the whole graph held it for as long as the disk took (#307).
        writer.save(updatedGraph)
        if persistsSynchronously { writer.flush() }
        // Every state change is a chance for the last running loop to have stopped, or
        // the first to have started — see `refreshAwakeAssertion`.
        Task { await self?.refreshAwakeAssertion() }
      },
      onSave: { [writer] graph, completion in
        writer.save(graph, completion: completion)
      },
      onSaveDurably: { [writer] graph, completion in
        writer.saveDurably(graph, completion: completion)
      },
      onGraphEvent: { event in
        guard case .graphChanged(let updatedGraph) = event else { return [:] }
        return replayStore.append(
          event: event, projectPath: updatedGraph.project.path)
      },
      onConnectionFailure: onConnectionFailure,
      onEnsureSession: ensureSession.map { ensure in
        { [ownership] node, project in
          if ownership.refusal(path) == nil { ensure(node, project) }
        }
      },
      onHasSessionWork: { CLISessionBackend.detached.isRunning(path) },
      onRestoreRebootedSessions: restoreRebootedSessions.map { restore in
        { [ownership] nodes, project in
          if ownership.refusal(path) == nil { await restore(nodes, project) }
        }
      },
      onFindMissingProvider: { node, path in
        await ProviderPath.missingProvider(for: node, projectPath: path)
      },
      onTerminateSession: terminateSession,
      onRestartSession: restartSession.map { restart in
        { [ownership] node, project in
          guard ownership.refusal(path) == nil else { return false }
          return await restart(node, project)
        }
      },
      onEvaluatePredicate: evaluatePredicate,
      onCheckPredicate: checkPredicate,
      onDeliverMessage: deliverMessage,
      onDeliverHeartbeat: deliverHeartbeat,
      onAwaitRenameWindow: awaitRenameWindow,
      onCaptureScript: captureScript,
      onReadUsage: readUsage,
      onReadActivity: readActivity,
      onReadSummary: readSummary,
      onReadSessionTitle: readSessionTitle,
      onReadCurrentSessionTitle: readCurrentSessionTitle,
      onReadPresence: readPresence,
      onReadGoalVerdict: readGoalVerdict,
      onNodGoalDone: { node, _ in
        _ = await NodControlClient.send(
          NodControlClient.markGoalDoneCommand(for: node), toNodeID: node.id)
      },
      onNodGoalChanged: { node, _ in
        _ = NodRuntimeLocator.writeGoal(of: node)
        guard let summary = node.goal?.summary else { return }
        _ = await NodControlClient.send(.setGoal(.init(goal: summary)), toNodeID: node.id)
      },
      onSessionAlive: sessionAlive,
      onSessionLiveness: sessionLiveness,
      onEndSession: CLISessionBackend.endSession,
      onAttachedClients: CLISessionBackend.attachedClients,
      onRestsAtPrompt: { await CopilotSessionLog.restsAtPrompt($0, projectPath: $1) },
      onResumeSession: { [ownership] node, project in
        guard ownership.refusal(path) == nil else { return false }
        return await CLISessionBackend.resumeSession(node, project)
      },
      onReviveSession: { [weak self, ownership] node, project in
        guard ownership.refusal(path) == nil, let self else { return .failed }
        switch await self.recoverSession(node, project, true) {
        case .settled: return .resumed
        case .nothingToResume: return .nothingToResume
        case .notStarted, .directoryMissing, .failing: return .failed
        }
      },
      onSessionCrashed: { await SessionEnding.of($0) == .crashed },
      onShowsDialog: { await ZmxSessionLauncher.showsDialog($0, projectPath: $1) },
      onSpawnIntoProject: spawnIntoProject,
      // The node memory log (`NodeMemory`): episode records in, whole directory out
      // when the node is deleted. Keyed by this store's project path, captured here so
      // `GraphStore` stays unaware of where memory lives — the same split as sessions.
      onAppendMemory: { nodeID, entry in
        NodeMemory.append(entry, projectPath: path, nodeID: nodeID)
      },
      onRemoveMemory: { nodeID in
        removeMemory(nodeID, path)
        RemoteAttachmentUpload.removeRemoteMemory(projectPath: path, nodeID: nodeID)
      },
      onSyncSessionTitle: { nodeID, title in
        SessionNaming.writeDesiredTitle(title, forNodeID: nodeID)
      },
      onReadAppliedSessionTitle: { nodeID in
        SessionNaming.readAppliedTitle(forNodeID: nodeID)
      },
      onRecordAppliedSessionTitle: { nodeID, title in
        SessionNaming.writeAppliedTitle(title, forNodeID: nodeID)
      },
      onRemoveSessionTitle: { nodeID in
        SessionNaming.removeTitleState(forNodeID: nodeID)
      },
      onRefinePlaybook: { nodeID, text in
        NodeMemory.refinePlaybook(text, projectPath: path, nodeID: nodeID)
      },
      onRollbackPlaybook: { nodeID in
        NodeMemory.rollbackPlaybook(projectPath: path, nodeID: nodeID)
      },
      onHeartbeatEnabled: { GraphcodeSettingsStore.load().daemonHeartbeatEnabled },
      onResolvedSessionGrace: { GraphcodeSettingsStore.load().resolvedSessionGrace },
      onDefaultBackend: { GraphcodeSettingsStore.load().defaultBackend },
      onComposeBoard: composeBoard,
      onBoardsEnabled: {
        let settings = GraphcodeSettingsStore.load()
        // Both, and in this order: a board is drawn from the summary, so the picture is
        // meaningless without the reading that feeds it. Switching the rail off takes the
        // boards with it rather than leaving pictures of a run nothing is narrating.
        return settings.summarisesLoops && settings.visualisesSummaries
      },
      // What a following loop re-reads at its next run: home + this project's
      // `.graphcode/templates`, project winning on a filename collision. See
      // `TemplateStorage`.
      onResolveTemplate: { templateID, projectPath in
        TemplateStorage.shared.template(withID: templateID, projectPath: projectPath)
      },
      onReadStrictReason: { [persistenceDirectory] in
        HostSettingsFile(directory: persistenceDirectory).strictReason(for: $0)
      },
      // Read fresh per command, the way the heartbeat toggle is: the app resolving
      // the beta ramp (or a hand edit) applies to the next post with no restart.
      onMailroomEnabled: { GraphcodeSettingsStore.load().mailroomEnabled },
      // A Mac's pane for a project of this host only joins sessions.
      panesLaunchAttendedSessions: GraphStore.platformPanesLaunchAttendedSessions
        && !RemoteDaemons.isHost(directory: persistenceDirectory))
    stores[path] = newStore
    // Only on first load of this project — a time-based node's session outlives the app
    // but not a reboot, so something has to restart it, and this is the moment the
    // persisted graph is first seen. Already-running sessions are left untouched.
    await newStore.ensureUnattendedSessions()
    startChatRenewal()
    if ledger != nil, RemoteProjectLocation.parse(projectPath: path) == nil {
      for id in await newStore.unattendedLoopIDs { ledger?.expect(id) }
    }
    // The load-time ensure above is the *local* machine's reboot recovery. A remote host
    // reboots on its own schedule, so its loops need a repeating check as well.
    if RemoteProjectLocation.parse(projectPath: path) != nil {
      startRemoteLivenessSweep()
      askOwner(of: path)
    }
    return newStore
  }

  /// Removes a loop's memory folder. On a host also the one under the Mac's name for the
  /// project, which holds images from before the handover.
  private var memoryRemover: @Sendable (UUID, String) -> Void {
    { [persistenceDirectory] nodeID, path in
      NodeMemory.remove(projectPath: path, nodeID: nodeID)
      guard RemoteDaemons.isHost(directory: persistenceDirectory),
        let macName = HubNames(directory: persistenceDirectory).names.macName(forHostName: path)
      else { return }
      NodeMemory.remove(projectPath: macName, nodeID: nodeID)
    }
  }

  /// The global graph's reserved path is a `graphcode://` URL, and a remote project's
  /// is an `ssh://` one — neither is a folder, and running either through
  /// `fileURLWithPath` would mangle it into a relative path under the cwd and route its
  /// commands to a store that doesn't exist.
  /// Whether a path is even the *shape* of a project — checked before `canonicalize`,
  /// which is where the damage was done.
  ///
  /// `URL(fileURLWithPath:)` resolves a relative path against the process's working
  /// directory, and an empty one resolves to that directory outright. `graphcoded` runs
  /// under launchd, whose working directory is `/`, so an empty path arriving from any
  /// client — `graphcode status "$UNSET"` is all it takes — became the root directory,
  /// which exists, so it opened, persisted, and came back every launch as a folder
  /// called "/".
  ///
  /// The root is refused even when spelled out. A project is scanned by the worktree
  /// sweeper and by git; pointed at `/` that is the whole disk.
  static func isWellFormedProjectPath(
    _ path: String,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value
  ) -> Bool {
    if path == LoopGraphScope.globalPath { return true }
    if RemoteProjectLocation.parse(projectPath: path) != nil { return true }
    return (try? platformPaths.canonicalProjectPath(path)) != nil
  }

  /// Whether a path can be opened as a project right now: well-formed, and a directory
  /// that is actually there.
  ///
  /// The existence half is deliberately not applied when restoring. It is applied here
  /// because this is the door every client knocks on, and without it a mistyped or
  /// already-deleted path became a project with a store, a recents entry and a place in
  /// the restore set — `~/.graphcode/projects` accumulates one JSON per such ghost.
  static func isOpenable(
    _ path: String,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value
  ) -> Bool {
    guard isWellFormedProjectPath(path, platformPaths: platformPaths) else { return false }
    if path == LoopGraphScope.globalPath { return true }
    if RemoteProjectLocation.parse(projectPath: path) != nil { return true }
    guard let canonicalPath = try? platformPaths.canonicalProjectPath(path) else {
      return false
    }
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(
      atPath: canonicalPath, isDirectory: &isDirectory)
    return exists && isDirectory.boolValue
  }

  /// The one spelling of a project's path — every store, every persisted entry and every
  /// `.graphChanged` is keyed on it. Public because the app has to key on it too: a
  /// project it asked for by the path a folder picker handed it comes back named by this,
  /// and `/tmp` vs `/private/tmp` is enough to make the two look like different projects.
  public static func canonicalize(
    _ path: String,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value
  ) -> String {
    guard path != LoopGraphScope.globalPath else { return path }
    // A remote path gets the textual half of the same treatment. It cannot be resolved
    // against this filesystem — the directory is on another machine — but the spellings
    // that fork one project into two are all textual: a trailing slash, a doubled
    // separator, a `.` segment. Left unnormalized, `codespace://cs/workspaces/repo/` and
    // `codespace://cs/workspaces/repo` were two projects, two graphs, and two rows in the
    // sidebar with the same name.
    if let remote = RemoteProjectLocation.parse(projectPath: path) {
      var normalized = remote
      normalized.remotePath = RemoteProjectLocation.normalizedPath(remote.remotePath)
      return normalized.projectPath
    }
    return (try? platformPaths.canonicalProjectPath(path)) ?? path
  }

  private static func displayName(for path: String) -> String {
    if let remote = RemoteProjectLocation.parse(projectPath: path) {
      return remote.displayName
    }
    return URL(fileURLWithPath: path).lastPathComponent
  }

  // MARK: - Unicast reply

  private func send(_ event: DaemonEvent, to connectionID: UUID) async {
    let started = Date()
    guard let data = try? JSONEncoder().encode(event) else { return }
    DaemonLog.shared.record(
      "reply",
      DaemonRequestContext.fields + [
        ("kind", event.kindName), ("connection", connectionID.tag),
        ("bytes", String(data.count)),
        ("encode_ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
      ])
    guard let channel = connections[connectionID] else { return }
    do {
      try await channel.sendEvent(event)
    } catch {
      await removeConnection(connectionID)
    }
  }

  private func broadcast(_ event: DaemonEvent) async {
    for id in connections.keys {
      await send(event, to: id)
    }
  }
}
