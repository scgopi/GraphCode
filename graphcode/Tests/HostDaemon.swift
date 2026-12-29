import Darwin
import Foundation

@testable import GraphcodeKit

/// Accepts connections on the rig's `graphcoded.sock` and can drop them all at once, as a
/// daemon that dies does.
private final class HostListener: @unchecked Sendable {
  private let descriptor: Int32
  private let path: String
  private let lock = NSLock()
  private var clients: [Int32] = []
  private var isStopped = false

  init(at path: String, serve: @escaping @Sendable (Int32) async -> Void) throws {
    self.path = path
    descriptor = try GreetingListener.bound(path)
    guard listen(descriptor, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
    let listening = descriptor
    Thread.detachNewThread { [weak self] in
      while true {
        let client = accept(listening, nil, nil)
        guard client >= 0, let self, self.admit(client) else { return }
        Task {
          await serve(client)
          self.leave(client)
        }
      }
    }
  }

  func stop() {
    lock.withLock {
      guard !isStopped else { return }
      isStopped = true
      unlink(path)
      shutdown(descriptor, SHUT_RDWR)
      close(descriptor)
      for client in clients { shutdown(client, SHUT_RDWR) }
    }
  }

  func dropNewest() {
    lock.withLock { if let client = clients.last { shutdown(client, SHUT_RDWR) } }
  }

  var openConnections: Int {
    lock.withLock {
      clients.count {
        var state = pollfd(fd: $0, events: Int16(POLLIN), revents: 0)
        poll(&state, 1, 0)
        guard state.revents & Int16(POLLHUP) == 0 else { return false }
        var byte: UInt8 = 0
        return recv($0, &byte, 1, MSG_PEEK | MSG_DONTWAIT) != 0
      }
    }
  }

  private func admit(_ client: Int32) -> Bool {
    var noSignal: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    return lock.withLock {
      guard !isStopped else {
        close(client)
        return false
      }
      clients.append(client)
      return true
    }
  }

  private func leave(_ client: Int32) {
    lock.withLock {
      clients.removeAll { $0 == client }
      close(client)
    }
  }
}

/// The daemon's own connection code and registry, with nothing behind them that would start
/// a session.
final class HostDaemon: @unchecked Sendable {
  let registry: ProjectRegistry
  private let listener: HostListener
  private let received: Counter
  let connections: Counter
  private let path: String

  /// Commands that arrived over any connection, the announcement and the opens included.
  var commands: Int { received.value }

  convenience init(
    _ rig: LoopbackSSH, capabilities: [String]? = ["relay.v1"], isServing: Bool? = nil,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value, hanging: HangingProjects? = nil,
    software: String? = DaemonIdentity.announcedVersion
  ) throws {
    let root = URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
    let registry = ProjectRegistry(
      persistenceDirectory: root, platformPaths: platformPaths, ensureSession: { _, _ in },
      restoreRebootedSessions: nil, terminateSession: { _, _ in }, restartSession: nil,
      evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
      awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
      readActivity: nil, readSummary: nil, readSessionTitle: nil,
      readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil,
      sessionLiveness: nil, composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
    try self.init(
      at: rig.hostSocket, registry: registry, capabilities: capabilities, isServing: isServing,
      hanging: hanging, software: software)
  }

  /// `registry` behind a socket at `path`: a Mac's, or a host's that another test made. The
  /// first `dropping` connections are accepted and closed without a word.
  init(
    at path: String, registry: ProjectRegistry, capabilities: [String]? = ["relay.v1"],
    isServing: Bool? = nil, dropping: Int = 0, hanging: HangingProjects? = nil,
    software: String? = DaemonIdentity.announcedVersion
  ) throws {
    let taken = Counter()
    let replayStore = DaemonReplayStore()
    let received = Counter()
    // The listener's thread is no part of the test's task.
    let (isNodOn, nod) = (NodRuntimeLocator.rampHere, NodRuntimeLocator.binaryHere)
    var policy = DaemonConnectionSession.Policy.unix
    policy.software = software
    policy.capabilities = capabilities
    self.registry = registry
    self.received = received
    self.path = path
    connections = taken
    listener = try HostListener(at: path) { [policy] client in
      taken.add()
      guard taken.value > dropping else { return }
      let connection = BufferedUnixSocketConnection(
        fileDescriptor: client, closesDescriptorOnClose: false)
      let session = DaemonConnectionSession(
        connection: connection, registry: registry, replayStore: replayStore, policy: policy,
        reader: DaemonConnectionSession.Reader(
          firstFrame: {
            try await connection.receiveFrame(firstByteTimeout: 5, stallTimeout: 5)
          },
          nextFrame: { try await connection.receiveFrame(firstByteTimeout: nil, stallTimeout: 5) },
          discard: { try await connection.discard($0, stallTimeout: 5) },
          isTimeout: { $0 as? FramedMessageIO.IOError == .readFailed(errno: ETIMEDOUT) }),
        handling: { receipt, operation in
          received.add()
          await hanging?.pass(receipt.command)
          try await operation()
        })
      let outcome = await RemoteDaemons.$servingOverride.withValue(isServing) {
        await NodRuntimeLocator.$rampHere.withValue(isNodOn) {
          await NodRuntimeLocator.$binaryHere.withValue(nod) { await session.run() }
        }
      }
      await registry.removeConnection(connection.id)
      if outcome == .refused { await connection.flush(timeout: 2) }
    }
  }

  func stop() { listener.stop() }

  /// Connections the other side has not closed, also those this daemon is busy with.
  var openConnections: Int { listener.openConnections }

  func dropNewest() { listener.dropNewest() }

  /// Does what a loop on the host does with its own `graphcode`: an ordinary v1 client.
  func applyLocally(_ command: GraphCommand, in project: String) async throws {
    let client = try HostLinkConnection(socket: URL(fileURLWithPath: path))
    defer { client.close() }
    for command in [
      DaemonCommand.openProject(path: project),
      .graphCommand(projectPath: project, command: command), .listRecentProjects,
    ] {
      client.send(try JSONEncoder().encode(command)) { _ in }
    }
    // A graph may be someone else's change. The list answers only the last command, and the
    // others were done before it.
    let refusal = await withDeadline(.seconds(10)) { () -> String? in
      while let data = try? await client.receive() {
        switch try? JSONDecoder().decode(DaemonEvent.self, from: data) {
        case .errorOccurred(let reason): return reason
        case .recentProjectsListed: return nil
        default: continue
        }
      }
      return "the daemon hung up"
    }
    if let reason = refusal ?? "no answer in time" { throw HostLink.LinkError.refused(reason) }
  }
}

/// Projects whose open does not answer. Its connection waits behind it, and no other does.
actor HangingProjects {
  private var hanging: Set<String>
  private(set) var opens: [String: Int] = [:]

  init(_ paths: String...) { hanging = Set(paths) }
  init(_ paths: [String]) { hanging = Set(paths) }

  func answer(for path: String) { hanging.remove(path) }

  func pass(_ command: DaemonCommand?) async {
    guard case .openProject(let path) = command else { return }
    opens[path, default: 0] += 1
    while hanging.contains(path), (try? await Task.sleep(for: .milliseconds(20))) != nil {}
  }
}

/// Answers the nth frame of each connection with the frames it is told to.
final class ScriptedDaemon: @unchecked Sendable {
  private let listener: HostListener

  convenience init(
    _ rig: LoopbackSSH, reply: @escaping @Sendable (Int, Data) -> [Data]
  ) throws {
    try self.init(at: rig.hostSocket, reply: reply)
  }

  init(at path: String, reply: @escaping @Sendable (Int, Data) -> [Data]) throws {
    listener = try HostListener(at: path) { client in
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        Thread.detachNewThread {
          var index = 0
          while let frame = try? FramedMessageIO.readFrame(from: client) {
            for data in reply(index, frame) { try? FramedMessageIO.writeFrame(data, to: client) }
            index += 1
          }
          done.resume()
        }
      }
    }
  }

  func stop() { listener.stop() }
}

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int { lock.withLock { count } }

  func add() { lock.withLock { count += 1 } }
}
