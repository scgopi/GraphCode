import Foundation
import GraphcodeKit

#if os(Windows)
  import WinSDK
#endif

// Both platform daemons live in this one file because only `main.swift` may carry
// top-level code: a second file holding the Darwin entry point compiles on Windows,
// where it is excluded, and fails everywhere else.

#if os(Windows)
  private enum DaemonStartupHandoffError: Error {
    case missingReadyEvent
    case openStartupEvent(UInt32)
    case waitStartupEvent(DWORD)
    case openReadyEvent(UInt32)
  }

  private final class DaemonStartupHandoff: @unchecked Sendable {
    let startupEvent: HANDLE?
    let readyEvent: HANDLE?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
      guard let startupEventName = environment["GRAPHCODE_DAEMON_STARTUP_EVENT"] else {
        startupEvent = nil
        readyEvent = nil
        return
      }
      var startupName = Array(startupEventName.utf16)
      startupName.append(0)
      guard
        let startupEvent = startupName.withUnsafeBufferPointer({
          OpenEventW(DWORD(SYNCHRONIZE), false, $0.baseAddress)
        })
      else {
        throw DaemonStartupHandoffError.openStartupEvent(GetLastError())
      }
      let startupResult = WaitForSingleObject(startupEvent, 5_000)
      guard startupResult == WAIT_OBJECT_0 else {
        CloseHandle(startupEvent)
        throw DaemonStartupHandoffError.waitStartupEvent(startupResult)
      }

      guard let readyEventName = environment["GRAPHCODE_DAEMON_HANDOFF_READY_EVENT"] else {
        CloseHandle(startupEvent)
        throw DaemonStartupHandoffError.missingReadyEvent
      }
      var readyName = Array(readyEventName.utf16)
      readyName.append(0)
      guard
        let readyEvent = readyName.withUnsafeBufferPointer({
          OpenEventW(DWORD(EVENT_MODIFY_STATE), false, $0.baseAddress)
        })
      else {
        let code = GetLastError()
        CloseHandle(startupEvent)
        throw DaemonStartupHandoffError.openReadyEvent(code)
      }
      self.startupEvent = startupEvent
      self.readyEvent = readyEvent
    }

    var isParentHandoff: Bool { startupEvent != nil }

    func publish() -> Bool {
      guard let readyEvent else { return true }
      return SetEvent(readyEvent)
    }

    deinit {
      if let startupEvent {
        CloseHandle(startupEvent)
      }
      if let readyEvent {
        CloseHandle(readyEvent)
      }
    }
  }

  private func writeDaemonHandoffTestState(_ state: String) {
    guard let path = ProcessInfo.processInfo.environment["GRAPHCODE_DAEMON_HANDOFF_TEST_STATE"]
    else { return }
    try? Data(state.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
  }

  SupportDirectory.prepare()
  private let startupHandoff: DaemonStartupHandoff = {
    do {
      return try DaemonStartupHandoff()
    } catch {
      FileHandle.standardError.write(Data("graphcoded: \(error)\n".utf8))
      exit(1)
    }
  }()
  if startupHandoff.isParentHandoff {
    writeDaemonHandoffTestState("startup-gate")
  }
  let endpointName: String = {
    do {
      return try WindowsNamedPipeEndpoint.name()
    } catch {
      writeDaemonHandoffTestState("failed: \(error)")
      FileHandle.standardError.write(Data("graphcoded: \(error)\n".utf8))
      exit(1)
    }
  }()

  let instanceLock: WindowsDaemonInstanceLock = {
    do {
      let startupReservation: WindowsDaemonStartupReservation?
      if startupHandoff.isParentHandoff {
        startupReservation = nil
      } else {
        startupReservation = try WindowsDaemonStartupReservation()
      }
      defer { _ = startupReservation }
      try WindowsNamedPipeEndpoint.recordActiveGeneration()
      return try WindowsDaemonInstanceLock()
    } catch WindowsPipeError.instanceAlreadyRunning {
      writeDaemonHandoffTestState("failed: instance already running")
      FileHandle.standardError.write(Data("graphcoded: daemon is already running\n".utf8))
      exit(1)
    } catch {
      writeDaemonHandoffTestState("failed: \(error)")
      FileHandle.standardError.write(Data("graphcoded: \(error)\n".utf8))
      exit(1)
    }
  }()
  if startupHandoff.isParentHandoff {
    writeDaemonHandoffTestState("lifetime-lock")
  }
  let supportDirectory = SupportDirectory.url
  let replayStore = DaemonReplayStore(capacity: 128)
  let handshakeLimiter = WindowsPipeHandshakeLimiter(limit: 32)
  let registry = ProjectRegistry(
    persistenceDirectory: supportDirectory,
    replayStore: replayStore,
    sessionLiveness: CLISessionBackend.sessionLiveness,
    askOwner: ProjectOwnership.askHost)
  OutdatedNotices.shared.onNotice { path in Task { await registry.hostSaysOutdated(path) } }
  let replayCleanupTask = replayStore.startCleanup()
  let listener: WindowsNamedPipeListener = {
    do {
      return try WindowsNamedPipeListener(
        pipeName: endpointName,
        onPublished: {
          writeDaemonHandoffTestState(
            startupHandoff.publish() ? "published" : "failed: ready event")
        })
    } catch {
      writeDaemonHandoffTestState("failed: \(error)")
      FileHandle.standardError.write(Data("graphcoded: \(error)\n".utf8))
      exit(1)
    }
  }()

  final class ShutdownState: @unchecked Sendable {
    let lock = NSLock()
    var stopped = false

    func isStopped() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return stopped
    }
  }
  let shutdown = ShutdownState()

  #if os(Windows)
    if let shutdownEventName = ProcessInfo.processInfo.environment[
      "GRAPHCODE_DAEMON_SHUTDOWN_EVENT"
    ] {
      var wideName = Array(shutdownEventName.utf16)
      wideName.append(0)
      if let shutdownEvent = wideName.withUnsafeBufferPointer({
        OpenEventW(DWORD(SYNCHRONIZE), false, $0.baseAddress)
      }) {
        DispatchQueue.global(qos: .utility).async {
          _ = WaitForSingleObject(shutdownEvent, INFINITE)
          shutdown.lock.lock()
          shutdown.stopped = true
          shutdown.lock.unlock()
          Task {
            await ZmxSessionLauncher.shutdownWindowsRemoteBridge()
            try? await listener.close()
            CloseHandle(shutdownEvent)
            exit(0)
          }
        }
      }
    }
  #endif

  func handleWindowsConnection(_ connection: any DaemonConnection) {
    guard let handshakePermit = handshakeLimiter.tryAcquire() else {
      Task { try? await connection.close() }
      return
    }
    let pipe = connection as? WindowsNamedPipeConnection
    let session = DaemonConnectionSession(
      connection: connection,
      registry: registry,
      replayStore: replayStore,
      policy: .windows,
      reader: DaemonConnectionSession.Reader(
        firstFrame: {
          if let pipe { return try await pipe.receiveFrameWithFirstByteDeadline() }
          return try await connection.receiveFrame()
        },
        nextFrame: {
          if let pipe { return try await pipe.receiveFrameWithPostHandshakeDeadline() }
          return try await connection.receiveFrame()
        },
        isTimeout: { error in
          if case WindowsPipeError.timedOut = error { return true }
          return false
        }))
    Task {
      FileHandle.standardOutput.write(Data("graphcoded: client connected\n".utf8))
      let outcome = await session.run(onHandshake: { handshakePermit.release() })
      handshakePermit.release()
      FileHandle.standardOutput.write(Data("graphcoded: client disconnected\n".utf8))
      await registry.removeConnection(connection.id)
      if outcome == .refused { try? await connection.close() }
    }
  }

  Task {
    while !Task.isCancelled {
      do {
        handleWindowsConnection(try await listener.accept())
      } catch {
        if shutdown.isStopped() { return }
      }
    }
  }

  signal(SIGINT) { _ in
    shutdown.lock.lock()
    shutdown.stopped = true
    shutdown.lock.unlock()
    Task {
      await ZmxSessionLauncher.shutdownWindowsRemoteBridge()
      try? await listener.close()
      exit(0)
    }
  }
  signal(SIGTERM) { _ in
    shutdown.lock.lock()
    shutdown.stopped = true
    shutdown.lock.unlock()
    Task {
      await ZmxSessionLauncher.shutdownWindowsRemoteBridge()
      try? await listener.close()
      exit(0)
    }
  }

  FileHandle.standardOutput.write(
    Data("graphcoded: listening on \(String(describing: listener.endpoint))\n".utf8))
  withExtendedLifetime((replayCleanupTask, instanceLock)) {
    dispatchMain()
  }
#endif
#if !os(Windows)
  #if canImport(Darwin)
    import Darwin
  #else
    import Glibc
  #endif

  // graphcoded — the graphcode orchestrator daemon.
  //
  // From Phase 3 on this is no longer an empty skeleton (see docs/07-roadmap.md): it
  // speaks `DaemonProtocol` over the Unix socket, fires `.handoff` edges automatically,
  // and arms time-based triggers that keep firing whether or not `graphcode.app` is
  // running — see docs/03-architecture.md#why-a-daemon-at-all for why this has to be a
  // separate, long-lived process rather than in-app state. From Phase 4 on it hosts one
  // `LoopGraph` per opened project (`ProjectRegistry`, wrapping one `GraphStore` per
  // project) rather than a single hardcoded graph, each persisted under this directory.

  let fileManager = FileManager.default

  if let versionOutput = DaemonStartup.versionLine(
    arguments: CommandLine.arguments, isRampedOn: RemoteDaemons.isServing)
  {
    FileHandle.standardOutput.write(Data(versionOutput.utf8))
    exit(0)
  }

  // Launched by an agent rather than launchd — `make daemon-install` from a loop's own
  // shell — the daemon inherits that session's identity and would hand it to every backend
  // it starts. See `AgentEnvironment`.
  AgentEnvironment.scrubInheritedAgentIdentity()

  // Migrates a pre-existing `~/Library/Application Support/graphcode` and creates the
  // directory. Has to happen before anything reads or writes — including the socket bind
  // immediately below.
  SupportDirectory.prepare()
  NodRuntimeLocator.installAvailability()
  ZmxLocator.warm()
  NodLoginVariables.warmForSessions()
  let supportDirectory = SupportDirectory.url

  let socketURL = DaemonSocketPath.url

  func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("graphcoded: \(message)\n".utf8))
    exit(1)
  }

  let isHostWithOwnDaemon = RemoteDaemons.isHost(directory: supportDirectory)
  let servesAtStart = RemoteDaemons.isServing
  let instanceLock: DaemonInstanceLock?
  let instanceLockWaitedSeconds: TimeInterval
  let instanceLockFailure: String?
  let lockAcquisition = DaemonStartup.acquireInstanceLock(
    supportDirectory: supportDirectory,
    socketURL: socketURL,
    lockOutranksSocket: isHostWithOwnDaemon)
  switch lockAcquisition {
  case .acquired(let lock, let waited):
    instanceLock = lock
    instanceLockWaitedSeconds = waited
    instanceLockFailure = nil
  case .alreadyRunning(_, let waited):
    if waited > 0 {
      fail("daemon is already running (waited \(DaemonLog.milliseconds(waited))ms)")
    }
    fail("daemon is already running")
  case .unavailable(let reason):
    instanceLock = nil
    instanceLockWaitedSeconds = 0
    instanceLockFailure = reason
    FileHandle.standardError.write(
      Data("graphcoded: continuing without instance lock (\(reason))\n".utf8))
  case .failed(let reason):
    fail("failed to acquire instance lock (\(reason))")
  }

  let path = socketURL.path
  let listenBacklog: Int32 = servesAtStart ? Int32(SOMAXCONN) : 8

  func bindSocket() -> Int32 {
    // Clear a stale socket file left behind by a previous run that didn't shut down cleanly.
    try? fileManager.removeItem(at: socketURL)

    #if canImport(Darwin)
      let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      // Glibc imports SOCK_STREAM as the `__socket_type` enum, not an Int32.
      let socketDescriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard socketDescriptor >= 0 else {
      fail("failed to create socket (errno \(errno))")
    }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    #if canImport(Darwin)
      address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    #endif

    withUnsafeMutablePointer(to: &address.sun_path) { pathField in
      pathField.withMemoryRebound(
        to: CChar.self, capacity: MemoryLayout.size(ofValue: pathField.pointee)
      ) { pathPointer in
        _ = path.withCString { cPath in
          strncpy(pathPointer, cPath, MemoryLayout.size(ofValue: pathField.pointee) - 1)
        }
      }
    }

    let bindResult = withUnsafePointer(to: &address) { addressPointer -> Int32 in
      addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawPointer in
        bind(socketDescriptor, rawPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bindResult == 0 else {
      fail("failed to bind \(path) (errno \(errno))")
    }

    guard listen(socketDescriptor, listenBacklog) == 0 else {
      fail("failed to listen on \(path) (errno \(errno))")
    }
    return socketDescriptor
  }

  let reclaimingListener: ReclaimingUnixListener?
  let boundDescriptor: Int32
  if isHostWithOwnDaemon {
    do {
      reclaimingListener = try ReclaimingUnixListener(path: path, backlog: listenBacklog)
      boundDescriptor = -1
    } catch {
      fail("failed to listen on \(path) (\(error))")
    }
  } else {
    reclaimingListener = nil
    boundDescriptor = bindSocket()
  }

  func removeSocketPath() {
    if let reclaimingListener {
      reclaimingListener.removePath()
    } else {
      unlink(path)
    }
  }

  // The diagnostics file, opened before the first line worth keeping. Stdout and stderr
  // move onto it (launchd pointed them at the same file, unbounded), so from here every
  // line the daemon writes is timestamped, structured, and rotated.
  DaemonLog.shared.open(directory: supportDirectory, mirroringStandardStreams: true)
  DaemonLog.shared.record(
    "startup",
    [
      ("pid", String(getpid())),
      ("version", DaemonIdentity.version),
      ("build", DaemonIdentity.build),
      ("executable", CommandLine.arguments[0]),
      ("support", supportDirectory.path),
      ("socket", path),
    ])
  if instanceLockWaitedSeconds > 0 {
    DaemonLog.shared.record(
      "instance-lock-waited",
      [("wait_ms", DaemonLog.milliseconds(instanceLockWaitedSeconds))])
  }
  if let instanceLockFailure {
    DaemonLog.shared.record("instance-lock-unavailable", [("reason", instanceLockFailure)])
  }

  // A broadcast writes to every connected client, and a client can vanish without a
  // clean close — the app killed, a CLI exiting early, a pane crashing. The write then
  // raises SIGPIPE, whose default action *terminates the daemon*: observed as exit
  // status -13 in `launchctl list`, with every loop's in-flight send failing until
  // launchd restarted the process seconds later.
  //
  // Ignoring it turns that into what the code already handles correctly:
  // `FramedMessageIO.writeAll` sees write() return -1/EPIPE, throws, and
  // `GraphStore.send` drops the dead connection. The error path was always right; the
  // process just never lived long enough to run it.
  ChildSignals.ignoreHere(SIGPIPE)

  // Before the shutdown handlers below, which flush its writer on the way out.
  let replayStore = DaemonReplayStore()
  let hostFiles = HandoverDirector.ownFiles()
  let fetchFilesEarly: @Sendable (RemoteProjectLocation) -> Void = { location in
    (hostFiles as? HostFileCache)?.connected(location)
  }
  // Only the Mac app asks for consent and sends, so no other daemon has anything to count for.
  #if canImport(Darwin)
    let usageCounter: UsageCounter? = UsageCounter(directory: supportDirectory)
  #else
    let usageCounter: UsageCounter? = nil
  #endif
  let registry = ProjectRegistry(
    persistenceDirectory: supportDirectory,
    replayStore: replayStore,
    sessionLiveness: CLISessionBackend.sessionLiveness,
    reapCondemnedSessions: true,
    askOwner: ProjectOwnership.askHost,
    onRemoteOpened: isHostWithOwnDaemon ? nil : fetchFilesEarly,
    usageCounter: usageCounter)
  OutdatedNotices.shared.onNotice { path in Task { await registry.hostSaysOutdated(path) } }

  // Termination is handled on the main queue, not in signal context (#167). The handlers
  // this replaces called `exit(0)` from inside the signal handler itself, and `exit` is
  // not async-signal-safe: it runs atexit and runtime teardown after interrupting whatever
  // thread happened to be running — which can be a thread mid-`malloc` or mid-`write`,
  // holding exactly the locks teardown needs. An idle daemon died cleanly in milliseconds
  // every time; a busy one could deadlock until launchd's ExitTimeOut escalated to
  // SIGKILL, observed as `launchctl bootout` taking ~29 seconds while a workspace was
  // being deleted. A dispatch signal source delivers the signal as an ordinary work item,
  // where `exit` is just a function call.
  //
  // `SIG_IGN` first, so the default terminate-without-cleanup disposition can't win the
  // race before the sources are resumed.
  signal(SIGTERM, SIG_IGN)
  signal(SIGINT, SIG_IGN)

  /// launchd kills this agent 5 seconds after SIGTERM (`exit timeout` in `launchctl print`), a
  /// host after 15. The whole end has to fit, also when a message being typed hangs.
  let isLeaving = DispatchSemaphore(value: 1)
  @Sendable func endDaemon() {
    guard isLeaving.wait(timeout: .now()) == .success else { return }
    let leave: @Sendable () -> Void = {
      registry.flushPersistence()
      removeSocketPath()
      exit(0)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: leave)
    Task.detached {
      await registry.prepareToEnd(within: .seconds(2))
      DispatchQueue.main.async(execute: leave)
    }
  }

  func makeShutdownSource(for signalNumber: Int32) -> DispatchSourceSignal {
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { endDaemon() }
    source.resume()
    return source
  }

  // Top-level lets, so the sources outlive this file's execution — a released source
  // stops delivering, and the signal falls back to the ignored disposition above, which
  // would make the daemon *unkillable* by SIGTERM instead of slow.
  let terminateSource = makeShutdownSource(for: SIGTERM)
  let interruptSource = makeShutdownSource(for: SIGINT)

  // Notice the binary being swapped underneath this process and get out of its way
  // (#199). `DaemonBootstrap` boots a stale daemon out only from the app, at launch, for
  // the current workspace — every path that misses that call (an update whose relaunch
  // never happened, a workspace whose window stays closed) left an old daemon running old
  // code under `KeepAlive` indefinitely; the pre-0.1.44 PTY leak survived weeks of
  // upgrades exactly this way. The install lands a fresh inode, so one `stat` a minute
  // answers the question, and exiting cleanly is enough: `KeepAlive` respawns the path,
  // which is now the new binary. A launch identity that cannot be read (a relative
  // argv[0] from a hand launch) disables the check rather than arming a wrong one, and a
  // transient unreadable tick — the rename window mid-install — is skipped, not obeyed.
  func makeStalenessTimer() -> DispatchSourceTimer? {
    let executablePath = CommandLine.arguments[0]
    guard let launchIdentity = ExecutableIdentity.of(path: executablePath) else { return nil }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 60, repeating: 60)
    timer.setEventHandler {
      guard let current = ExecutableIdentity.of(path: executablePath), current != launchIdentity
      else { return }
      DaemonLog.shared.record("shutdown", [("reason", "binary-replaced")])
      endDaemon()
    }
    timer.resume()
    return timer
  }

  let stalenessTimer = makeStalenessTimer()

  #if os(macOS)
    let planService = isHostWithOwnDaemon ? nil : PlanService(isChat: registry.isAttendedNodChat)
    planService?.start()
  #endif

  /// A counter safe to bump from the accept loop's thread while connection tasks read it.
  final class ManagedAtomic: @unchecked Sendable {
    private var value: Int
    private let lock = NSLock()
    init(_ value: Int) { self.value = value }
    func next() -> Int {
      lock.lock()
      defer { lock.unlock() }
      value += 1
      return value
    }
    var count: Int { lock.withLock { value } }
  }

  final class HandshakePlace: @unchecked Sendable {
    private let places: DispatchSemaphore
    private let lock = NSLock()
    private var isHeld = true
    init(_ places: DispatchSemaphore) { self.places = places }
    func leave() {
      let wasHeld = lock.withLock {
        defer { isHeld = false }
        return isHeld
      }
      if wasHeld { places.signal() }
    }
  }

  /// Numbers connections in the order they arrived — the `conn` every line about one
  /// carries, short enough to read and stable for the daemon's lifetime.
  let connectionCounter = ManagedAtomic(0)

  let clientPlaces = ClientPlaces()

  func handleConnection(_ fileDescriptor: Int32, at clientPlace: ClientPlaces.Place) {
    Task {
      let connectionID = UUID()
      let connection = connectionCounter.next()
      let peer = SocketPeer.pid(of: fileDescriptor)
      let connected = Date()
      // Opens this connection's outbound channel. The registry drops a connection as soon as
      // a broadcast to it fails, and the client's last command may still be unread: the
      // descriptor belongs to this loop.
      await registry.addConnection(
        id: connectionID,
        connection: UnixSocketConnection(
          id: connectionID, fileDescriptor: fileDescriptor, bufferedWrites: true,
          closesDescriptorOnClose: false))
      // `peer` is the client's pid: what a `graphcode` invocation prints when it times
      // out, so its complaint and these lines can be matched up with no id on the wire.
      DaemonLog.shared.record(
        "connect",
        [
          ("conn", String(connection)), ("id", connectionID.tag), ("fd", String(fileDescriptor)),
          ("peer", peer.map(String.init) ?? "?"),
        ])
      var sequence = 0
      var requests = 0
      while true {
        let data: Data
        do {
          data = try await FramedMessageIO.nextFrame(from: fileDescriptor)
        } catch {
          break
        }
        sequence += 1
        let received = Date()
        let request = DaemonRequestContext.Request(connection: connection, sequence: sequence)
        do {
          let command = try JSONDecoder().decode(DaemonCommand.self, from: data)
          let decoded = Date()
          // Logged on receipt, before anything is handled: a request that hangs is
          // exactly the one worth a line, and a line written on completion would never
          // come. Never the payload — a `graphCommand.memoNode` is logged as exactly that.
          DaemonLog.shared.record(
            "request",
            [
              ("conn", String(connection)), ("seq", String(sequence)),
              ("kind", command.kindName), ("bytes", String(data.count)),
              ("decode_ms", DaemonLog.milliseconds(decoded.timeIntervalSince(received))),
            ])
          await DaemonRequestContext.$current.withValue(request) {
            await registry.handle(
              command, connectionID: connectionID, replyID: CommandFrame.replyID(in: data))
          }
          requests += 1
          DaemonLog.shared.record(
            "handled",
            [
              ("conn", String(connection)), ("seq", String(sequence)),
              ("kind", command.kindName),
              ("handle_ms", DaemonLog.milliseconds(Date().timeIntervalSince(decoded))),
            ])
        } catch {
          DaemonLog.shared.record(
            "request",
            [
              ("conn", String(connection)), ("seq", String(sequence)), ("kind", "undecodable"),
              ("bytes", String(data.count)),
            ])
          // A frame that read fine but didn't decode is version skew, not a dead socket:
          // a newer CLI sent a command this daemon predates. Dropping the connection here
          // failed *silently* — the client just saw a hang-up — so answer instead and
          // keep serving the commands this daemon does understand.
          let event = DaemonEvent.errorOccurred(DaemonWireProtocol.unrecognizedCommandMessage)
          if let encoded = try? JSONEncoder().encode(event) {
            OutboundChannels.send(encoded, to: fileDescriptor)
          }
          await registry.refuse(
            CommandFrame.replyID(in: data), DaemonWireProtocol.unrecognizedCommandMessage,
            to: connectionID)
        }
      }
      await registry.removeConnection(connectionID)
      // The channel owns the descriptor now: closing it here would free a number the
      // kernel can hand straight to the next `accept` while a write is still in flight on
      // it. `close` tears the socket down, which is also what unblocks a writer parked on a
      // peer that stopped reading.
      OutboundChannels.close(fileDescriptor)
      clientPlace.leave()
      DaemonLog.shared.record(
        "disconnect",
        [
          ("conn", String(connection)), ("fd", String(fileDescriptor)),
          ("requests", String(requests)),
          ("lifetime_ms", DaemonLog.milliseconds(Date().timeIntervalSince(connected))),
        ])
    }
  }

  /// The connections whose first frame has not started arriving. The accept loop waits for
  /// a place rather than turning a client away, which is safe because `firstFrameTimeout`
  /// bounds how long a silent one can keep it.
  let handshakePlaces = DispatchSemaphore(value: 128)
  let firstFrameTimeout: TimeInterval = 10
  let stalledFrameTimeout: TimeInterval = 60

  func handleNegotiatedConnection(_ fileDescriptor: Int32, at clientPlace: ClientPlaces.Place) {
    handshakePlaces.wait()
    let place = HandshakePlace(handshakePlaces)
    let connection = BufferedUnixSocketConnection(
      fileDescriptor: fileDescriptor,
      endpoint: .unixSocket(socketURL),
      closesDescriptorOnClose: false)
    let number = connectionCounter.next()
    let connected = Date()
    DaemonLog.shared.record(
      "connect",
      [
        ("conn", String(number)), ("id", connection.id.tag), ("fd", String(fileDescriptor)),
        ("peer", SocketPeer.pid(of: fileDescriptor).map(String.init) ?? "?"),
      ])
    let sequence = ManagedAtomic(0)
    let requests = ManagedAtomic(0)
    var policy = DaemonConnectionSession.Policy.unix
    if RemoteDaemons.isHost(directory: SupportDirectory.url) { policy = policy.forHost }
    policy.software = DaemonIdentity.announcedVersion
    let session = DaemonConnectionSession(
      connection: connection,
      registry: registry,
      replayStore: replayStore,
      policy: policy,
      reader: DaemonConnectionSession.Reader(
        firstFrame: {
          try await connection.receiveFrame(
            firstByteTimeout: firstFrameTimeout, stallTimeout: stalledFrameTimeout,
            onFirstByte: place.leave)
        },
        nextFrame: {
          try await connection.receiveFrame(
            firstByteTimeout: nil, stallTimeout: stalledFrameTimeout)
        },
        discard: { try await connection.discard($0, stallTimeout: stalledFrameTimeout) },
        isTimeout: { error in
          error as? FramedMessageIO.IOError == .readFailed(errno: ETIMEDOUT)
        }),
      handling: { receipt, operation in
        let request = DaemonRequestContext.Request(connection: number, sequence: sequence.next())
        let kind = receipt.command?.kindName ?? "undecodable"
        var fields = [
          ("conn", String(number)), ("seq", String(request.sequence)), ("kind", kind),
          ("bytes", String(receipt.byteCount)),
        ]
        if receipt.command != nil {
          let decoding = receipt.decoded.timeIntervalSince(receipt.received)
          fields.append(("decode_ms", DaemonLog.milliseconds(decoding)))
        }
        DaemonLog.shared.record("request", fields)
        try await DaemonRequestContext.$current.withValue(request) { try await operation() }
        guard receipt.command != nil else { return }
        _ = requests.next()
        DaemonLog.shared.record(
          "handled",
          [
            ("conn", String(number)), ("seq", String(request.sequence)), ("kind", kind),
            ("handle_ms", DaemonLog.milliseconds(Date().timeIntervalSince(receipt.decoded))),
          ])
      })
    Task {
      let outcome = await session.run()
      place.leave()
      await registry.removeConnection(connection.id)
      if outcome == .refused { await connection.flush(timeout: 2) }
      connection.closeDescriptor()
      clientPlace.leave()
      DaemonLog.shared.record(
        "disconnect",
        [
          ("conn", String(number)), ("fd", String(fileDescriptor)),
          ("requests", String(requests.count)),
          ("lifetime_ms", DaemonLog.milliseconds(Date().timeIntervalSince(connected))),
        ])
    }
  }

  DispatchQueue.global().async {
    // Asked again while this runs, because the first project can be handed over, or the last
    // one taken back. Not for every connection: it reads files, and a burst of clients
    // overflows the short backlog while it does. A backlog is raised by listening again. The
    // instance lock is only taken at the start: a second daemon probes the socket too, so it
    // cannot take over one that is answering.
    var isServing = servesAtStart
    var asked = ContinuousClock.now
    var replayCleanup = servesAtStart ? replayStore.startCleanup() : nil
    while true {
      let clientDescriptor =
        reclaimingListener?.accept() ?? accept(boundDescriptor, nil, nil)
      guard clientDescriptor >= 0 else {
        // Without a free file this fails at once, again and again.
        if errno != EINTR { usleep(100_000) }
        continue
      }
      // Belt and braces beside the process-wide ignore above: this socket raises no
      // SIGPIPE whatever any library does to the signal disposition later.
      #if canImport(Darwin)
        var noSignal: Int32 = 1
        setsockopt(
          clientDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)
        )
      #endif
      if ContinuousClock.now - asked >= .seconds(1) {
        isServing = RemoteDaemons.isServing
        asked = .now
      }
      guard let clientPlace = clientPlaces.take() else {
        DaemonLog.shared.record("client-refused", [("clients", String(ClientPlaces.most))])
        clientPlaces.refuse(clientDescriptor)
        continue
      }
      if isServing {
        if replayCleanup == nil {
          listen(boundDescriptor, Int32(SOMAXCONN))
          replayCleanup = replayStore.startCleanup()
        }
        handleNegotiatedConnection(clientDescriptor, at: clientPlace)
      } else {
        handleConnection(clientDescriptor, at: clientPlace)
      }
    }
  }

  // Without waiting for an app: after a reboot nobody may open this workspace's window.
  Task {
    await registry.startSessionRecovery()
    // Goes on with a handover that the last daemon left unfinished.
    if !isHostWithOwnDaemon {
      await registry.connectHandover {
        HandoverDirector(registry: registry, files: hostFiles, report: $0)
      }
    }
  }

  withExtendedLifetime(instanceLock) {
    dispatchMain()
  }
#endif
