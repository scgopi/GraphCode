import Foundation
import Testing

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#endif

/// The daemon has no request/response correlation, so a client says what it's waiting for
/// and reads until it arrives. The failure mode that creates — waiting on an event nothing
/// will ever cause — used to hang the CLI forever with no output. These pin the bound that
/// turns it into an error.
@Suite
struct DaemonSocketClientTests {
  /// Returns (client end, the other end the "daemon" writes into).
  private func makePair(timeout: TimeInterval) -> (DaemonSocketClient, Int32) {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (DaemonSocketClient(fileDescriptor: fds[0], timeout: timeout), fds[1])
  }

  /// The client arms it again, but macOS refuses that once the daemon has hung up.
  @Test
  func aDialledSocketRaisesNoSignalFromItsStart() async throws {
    let path = "/tmp/gc-\(UUID().uuidString.prefix(8)).sock"
    let listener = try UnixSocketListener(path: URL(fileURLWithPath: path))
    let descriptor = try DaemonSocketClient.dial(path)
    defer { close(descriptor) }
    try await listener.close()
    var isArmed: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    #expect(getsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &isArmed, &size) == 0)
    #expect(isArmed != 0)
  }

  @Test
  func waitingForAnEventTheDaemonNeverSendsTimesOut() throws {
    // Nothing is ever written to the far end — exactly the shape of the `status` hang,
    // where the CLI awaited an acknowledgement its own (empty) command list couldn't
    // have caused.
    let (client, farEnd) = makePair(timeout: 0.3)
    defer {
      client.closeConnection()
      close(farEnd)
    }

    let started = Date()
    #expect(throws: DaemonSocketClient.ClientError.timedOut) {
      _ = try client.waitForEvent { _ in true }
    }
    // Bounded, and bounded by roughly what was asked for rather than some other limit.
    #expect(Date().timeIntervalSince(started) < 3)
  }

  @Test
  func anEventThatArrivesInTimeIsStillReturned() throws {
    // The timeout must not cost correctness on the normal path.
    let (client, farEnd) = makePair(timeout: 5)
    defer {
      client.closeConnection()
      close(farEnd)
    }

    let graph = LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"))
    try FramedMessageIO.writeFrame(
      try JSONEncoder().encode(DaemonEvent.graphChanged(graph)), to: farEnd)

    let event = try client.waitForEvent {
      if case .graphChanged = $0 { return true } else { return false }
    }
    guard case .graphChanged(let received) = event else {
      Issue.record("expected graphChanged, got \(String(describing: event))")
      return
    }
    #expect(received.project.path == "/tmp/p")
  }

  @Test
  func eventsThatDontMatchAreSkippedRatherThanMistakenForTheAnswer() throws {
    // Why `status` appeared to work on a busy project: an unrelated broadcast arrived and
    // was taken for the acknowledgement. A predicate that rejects it must keep reading.
    let (client, farEnd) = makePair(timeout: 5)
    defer {
      client.closeConnection()
      close(farEnd)
    }

    try FramedMessageIO.writeFrame(
      try JSONEncoder().encode(DaemonEvent.errorOccurred("unrelated")), to: farEnd)
    let graph = LoopGraph(project: ProjectRef(path: "/tmp/wanted", name: "wanted"))
    try FramedMessageIO.writeFrame(
      try JSONEncoder().encode(DaemonEvent.graphChanged(graph)), to: farEnd)

    let event = try client.waitForEvent {
      if case .graphChanged = $0 { return true } else { return false }
    }
    guard case .graphChanged(let received) = event else {
      Issue.record("expected graphChanged, got \(String(describing: event))")
      return
    }
    #expect(received.project.path == "/tmp/wanted")
  }

  #if canImport(Darwin)
    @Test
    func syncReceiveRejectsUInt32MaximumBeforeAllocatingLegacyPayload() throws {
      var fds: [Int32] = [0, 0]
      #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
      defer {
        close(fds[0])
        close(fds[1])
      }

      let header = Data([0xff, 0xff, 0xff, 0xff])
      let written = header.withUnsafeBytes { rawBuffer in
        Darwin.write(fds[1], rawBuffer.baseAddress, rawBuffer.count)
      }
      #expect(written == header.count)

      let connection = UnixSocketConnection(fileDescriptor: fds[0])
      #expect(throws: FramedMessageIO.IOError.payloadTooLarge) {
        _ = try connection.receiveFrameSync()
      }
    }

    @Test
    func postHandshakeReadKeepsIdleConnectionsAliveUntilAFrameStarts() async throws {
      var fds: [Int32] = [0, 0]
      #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
      defer {
        close(fds[0])
        close(fds[1])
      }

      let connection = UnixSocketConnection(fileDescriptor: fds[0])
      let payload = Data("idle-then-frame".utf8)
      let reader = Task {
        try await connection.receiveFrameWithPostHandshakeDeadline(0.2)
      }
      try await Task.sleep(for: .milliseconds(350))
      try FramedMessageIO.writeFrame(payload, to: fds[1])

      let received = try await reader.value
      #expect(received == payload)
    }

    @Test
    func postHandshakeReadTimesOutAfterAStalledHeaderOrPayload() async throws {
      var headerFds: [Int32] = [0, 0]
      #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &headerFds) == 0)
      defer {
        close(headerFds[0])
        close(headerFds[1])
      }

      let headerConnection = UnixSocketConnection(fileDescriptor: headerFds[0])
      let headerReader = Task {
        try await headerConnection.receiveFrameWithPostHandshakeDeadline(0.2)
      }
      let firstHeaderByte: UInt8 = 0
      let headerByteCount = withUnsafeBytes(of: firstHeaderByte) { rawBuffer in
        write(headerFds[1], rawBuffer.baseAddress, rawBuffer.count)
      }
      #expect(headerByteCount == 1)
      do {
        _ = try await headerReader.value
        Issue.record("a partial header should time out")
      } catch FramedMessageIO.IOError.readFailed(let code) {
        #expect(code == EAGAIN || code == EWOULDBLOCK)
      }

      var payloadFds: [Int32] = [0, 0]
      #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &payloadFds) == 0)
      defer {
        close(payloadFds[0])
        close(payloadFds[1])
      }

      let payloadConnection = UnixSocketConnection(fileDescriptor: payloadFds[0])
      let payloadReader = Task {
        try await payloadConnection.receiveFrameWithPostHandshakeDeadline(0.2)
      }
      let header = try DaemonFrameHeader.encodeLength(4)
      try header.withUnsafeBytes { rawBuffer in
        #expect(write(payloadFds[1], rawBuffer.baseAddress, rawBuffer.count) == rawBuffer.count)
      }
      let firstPayloadByte: UInt8 = 0x41
      let payloadByteCount = withUnsafeBytes(of: firstPayloadByte) { rawBuffer in
        write(payloadFds[1], rawBuffer.baseAddress, rawBuffer.count)
      }
      #expect(payloadByteCount == 1)
      do {
        _ = try await payloadReader.value
        Issue.record("a partial payload should time out")
      } catch FramedMessageIO.IOError.readFailed(let code) {
        #expect(code == EAGAIN || code == EWOULDBLOCK)
      }
    }
  #endif

  /// Dialling is retried; anything after the first write is not. Nothing has been sent when
  /// a dial fails, so a redial cannot duplicate a mutation — whereas `node create`, `node
  /// send` and `node memo` are not idempotent, which is why a mid-exchange
  /// `connectionClosed` must stay off this list however transient it looks.
  @Test
  func onlyPreWriteFailuresAreWorthRedialing() {
    #expect(DaemonSocketClient.isTransient(DaemonSocketClient.ClientError.daemonNotRunning))
    #expect(
      DaemonSocketClient.isTransient(
        DaemonSocketClient.ClientError.connectionFailed(errno: ECONNREFUSED)))
    #expect(
      DaemonSocketClient.isTransient(DaemonSocketClient.ClientError.connectionFailed(errno: ENOENT))
    )

    #expect(
      !DaemonSocketClient.isTransient(
        DaemonSocketClient.ClientError.connectionFailed(errno: EACCES))
    )
    #expect(!DaemonSocketClient.isTransient(DaemonSocketClient.ClientError.timedOut))
    #expect(!DaemonSocketClient.isTransient(FramedMessageIO.IOError.connectionClosed))
  }
}

/// The contract the daemon's broadcast loop rests on: a write to a socket whose peer
/// has gone must come back as a *thrown error*, so `GraphStore.send` can drop the dead
/// connection. It is only an error if the process survives long enough to see it —
/// `graphcoded` ignores `SIGPIPE` and sets `SO_NOSIGPIPE` on every accepted socket for
/// exactly that reason, after the daemon was found dying with exit status -13 under a
/// client that stopped reading and then vanished. `scripts/daemon-sigpipe-probe.py`
/// reproduces that end to end against a built binary; this pins the layer below it.
@Suite
struct ClosedPeerWriteTests {
  @Test
  func writingToAClosedPeerThrowsRatherThanReportingSuccess() throws {
    var pair: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    var enabled: Int32 = 1
    setsockopt(
      pair[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    close(pair[1])

    // Large enough that the write cannot vanish into a socket buffer that no longer
    // has a reader behind it.
    let payload = Data(repeating: 0x41, count: 256 * 1024)
    #expect(throws: FramedMessageIO.IOError.self) {
      try FramedMessageIO.writeFrame(payload, to: pair[0])
    }
    close(pair[0])
  }
}
