import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// A command its client sent before it hung up is carried out: only the answer falls away.
@Suite
struct AbandonedCommandTests {
  private final class Rig {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-abandoned-\(UUID().uuidString)", isDirectory: true)
    let registry: ProjectRegistry
    var project: String { root.appendingPathComponent("project").path }

    init() throws {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
      registry = ProjectRegistry(
        persistenceDirectory: root, ensureSession: { _, _ in }, readPresence: nil)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// A client that opened the project and whose connection the daemon then gave up.
    func goneClient() async -> UUID {
      let id = UUID()
      await registry.addConnection(id: id, fileDescriptor: -1)
      await registry.handle(.openProject(path: project), connectionID: id)
      await registry.removeConnection(id)
      return id
    }

    func posts() async throws -> [String] {
      let reader = UUID()
      await registry.addConnection(id: reader, fileDescriptor: -1)
      let answer = await registry.apply(
        .mailbox(projectPath: project, query: MailboxQuery(selection: .board)),
        connectionID: reader)
      guard case .mailbox(_, let mailbox)? = answer?.response else { return [] }
      return mailbox.posts.map(\.body)
    }

    func post(_ text: String) -> DaemonCommand {
      .graphCommand(
        projectPath: project, command: .mailroomPost(text: text, topic: nil, from: nil))
    }
  }

  private func makePair() -> (daemon: Int32, client: Int32) {
    var pair: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    return (pair[0], pair[1])
  }

  @Test
  func aCommandWhoseSenderIsGoneIsCarriedOut() async throws {
    let rig = try Rig()
    let gone = await rig.goneClient()
    await rig.registry.handle(rig.post("sent before hanging up"), connectionID: gone)
    #expect(try await rig.posts() == ["sent before hanging up"])
  }

  @Test
  func aDaemonThatEndsTellsTheSenderAloneThatItDoesNotAccept() async throws {
    let rig = try Rig()
    let gone = await rig.goneClient()
    let pairs = [makePair(), makePair()]
    defer { for pair in pairs { close(pair.client) } }
    let ids = [UUID(), UUID()]
    for (id, pair) in zip(ids, pairs) {
      await rig.registry.addConnection(id: id, fileDescriptor: pair.daemon)
      await rig.registry.handle(.openProject(path: rig.project), connectionID: id)
    }
    await rig.registry.prepareToEnd(within: .seconds(5))
    await rig.registry.handle(rig.post("too late"), connectionID: ids[0])
    await rig.registry.handle(rig.post("nobody would hear a no"), connectionID: gone)
    for (id, pair) in zip(ids, pairs) {
      await rig.registry.handle(.listRecentProjects, connectionID: id)
      var errors: [String] = []
      while true {
        let event = try JSONDecoder().decode(
          DaemonEvent.self, from: FramedMessageIO.readFrame(from: pair.client))
        if case .errorOccurred(let message) = event { errors.append(message) }
        if case .recentProjectsListed = event { break }
      }
      #expect(errors.count { $0.hasPrefix("not accepted") } == (id == ids[0] ? 1 : 0))
      #expect(errors.count == (id == ids[0] ? 1 : 0))
    }
    #expect(try await rig.posts() == ["nobody would hear a no"])
    for id in ids { await rig.registry.removeConnection(id) }
  }

  @Test
  func aRefusalNobodyHearsIsLoggedAndToldToNobodyElse() async throws {
    let rig = try Rig()
    let gone = await rig.goneClient()
    let (daemon, client) = makePair()
    defer { close(client) }
    let bystander = UUID()
    await rig.registry.addConnection(id: bystander, fileDescriptor: daemon)
    await rig.registry.handle(.openProject(path: rig.project), connectionID: bystander)

    let lines = Lines()
    let tap = DaemonLog.shared.tap { lines.add($0) }
    defer { DaemonLog.shared.untap(tap) }
    await rig.registry.handle(
      .graphCommand(
        projectPath: rig.project,
        command: .messageNode(UUID(), text: "hello", from: nil, followUp: false)),
      connectionID: gone)
    let refusals = lines.all.filter {
      $0.contains("event=refused") && $0.contains("connection=" + gone.tag)
    }
    #expect(refusals.count == 1)
    #expect(refusals.first?.contains("sender=gone") == true)

    await rig.registry.handle(.listRecentProjects, connectionID: bystander)
    while true {
      let event = try JSONDecoder().decode(
        DaemonEvent.self, from: FramedMessageIO.readFrame(from: client))
      if case .errorOccurred(let message) = event { Issue.record("a bystander heard: \(message)") }
      if case .recentProjectsListed = event { break }
    }
    await rig.registry.removeConnection(bystander)
  }

  @Test
  func whatIsNotAGraphCommandStillEndsWithItsSender() async throws {
    let rig = try Rig()
    let gone = UUID()
    await rig.registry.handle(.openProject(path: rig.project), connectionID: gone)
    let lines = Lines()
    let tap = DaemonLog.shared.tap { lines.add($0) }
    defer { DaemonLog.shared.untap(tap) }
    await rig.registry.handle(rig.post("not opened"), connectionID: gone)
    #expect(lines.all.contains { $0.contains(gone.tag) && $0.contains("isn't open") })
    #expect(await rig.registry.apply(rig.post("v2"), connectionID: gone) == nil)
  }

  /// The registry drops a connection when a broadcast to it fails, while its last command may
  /// still lie unread in the socket.
  @Test
  func whatAClientSentBeforeItHungUpIsStillRead() async throws {
    for isNegotiated in [false, true] {
      let (daemon, client) = makePair()
      let command = Data("the last command".utf8)
      try FramedMessageIO.writeFrame(command, to: client)
      let connection: any DaemonConnection =
        isNegotiated
        ? BufferedUnixSocketConnection(fileDescriptor: daemon, closesDescriptorOnClose: false)
        : UnixSocketConnection(
          fileDescriptor: daemon, bufferedWrites: true, closesDescriptorOnClose: false)
      close(client)
      let failed = await withDeadline(.seconds(10)) {
        while !writeFails(daemon) { try? await Task.sleep(for: .milliseconds(5)) }
        return true
      }
      try #require(failed == true)
      try await connection.close()
      #expect(try await connection.receiveFrame() == command)
      await #expect(throws: (any Error).self) { try await connection.receiveFrame() }
      release(connection, daemon)
    }
  }

  /// The reader ends while the registry is still removing its connection, and the next client
  /// is given the number of its descriptor.
  @Test
  func aRemovalThatEndsLateDoesNotTouchTheNextClient() async throws {
    let rig = try Rig()
    let (first, firstClient) = makePair()
    // High up, where nothing that runs beside this is given a number.
    let number = fcntl(first, F_DUPFD, 900)
    close(first)
    let gate = Gate()
    let old = LateToClose(
      UnixSocketConnection(
        fileDescriptor: number, bufferedWrites: true, closesDescriptorOnClose: false), gate)
    await rig.registry.addConnection(id: old.id, connection: old)
    let removal = Task { await rig.registry.removeConnection(old.id) }
    await gate.reached()
    close(firstClient)
    OutboundChannels.close(number)

    let (second, client) = makePair()
    defer { close(client) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    try #require(fcntl(second, F_DUPFD, number) == number)
    close(second)
    let new = UnixSocketConnection(
      fileDescriptor: number, bufferedWrites: true, closesDescriptorOnClose: false)
    await rig.registry.addConnection(id: new.id, connection: new)

    await gate.open()
    await removal.value
    await #expect(throws: (any Error).self) { try await old.sendFrame(Data("not yours".utf8)) }
    await rig.registry.handle(.listRecentProjects, connectionID: new.id)
    let answer = try JSONDecoder().decode(
      DaemonEvent.self, from: FramedMessageIO.readFrame(from: client))
    guard case .recentProjectsListed = answer else {
      Issue.record("the next client got \(answer)")
      return
    }
    await rig.registry.removeConnection(new.id)
    OutboundChannels.close(number)
  }

  @Test
  func aClientThatHangsIsStillLetGo() async throws {
    for isNegotiated in [false, true] {
      let (daemon, client) = makePair()
      defer { close(client) }
      let connection: any DaemonConnection =
        isNegotiated
        ? BufferedUnixSocketConnection(fileDescriptor: daemon, closesDescriptorOnClose: false)
        : UnixSocketConnection(
          fileDescriptor: daemon, bufferedWrites: true, closesDescriptorOnClose: false)
      try await connection.sendFrame(Data(repeating: 1, count: 1 << 20))
      let reader = Task { try await connection.receiveFrame() }
      try await Task.sleep(for: .milliseconds(100))
      try await connection.close()
      let ended = await withDeadline(.seconds(10)) { await reader.result }
      #expect(ended != nil, "the reader still waits for a client that hangs")
      await #expect(throws: (any Error).self) { try await connection.sendFrame(Data([1])) }
      release(connection, daemon)
    }
  }

  /// What makes the registry drop a client. Not at once after its `close`: a child that the
  /// test host has just forked holds the client's end until it calls `exec`.
  private func writeFails(_ descriptor: Int32) -> Bool {
    var byte: UInt8 = 0
    return send(descriptor, &byte, 1, 0) < 0
  }

  private func release(_ connection: any DaemonConnection, _ descriptor: Int32) {
    if let connection = connection as? BufferedUnixSocketConnection {
      connection.closeDescriptor()
    } else {
      OutboundChannels.close(descriptor)
    }
  }
}

private actor Gate {
  private var isReached = false
  private var isOpen = false
  func pass() async {
    isReached = true
    while !isOpen { try? await Task.sleep(for: .milliseconds(5)) }
  }
  func reached() async { while !isReached { try? await Task.sleep(for: .milliseconds(5)) } }
  func open() { isOpen = true }
}

private final class LateToClose: DaemonConnection {
  private let connection: UnixSocketConnection
  private let gate: Gate
  var id: UUID { connection.id }
  var endpoint: DaemonEndpoint { connection.endpoint }

  init(_ connection: UnixSocketConnection, _ gate: Gate) {
    self.connection = connection
    self.gate = gate
  }

  func receiveFrame() async throws -> Data { try await connection.receiveFrame() }
  func sendFrame(_ data: Data) async throws { try await connection.sendFrame(data) }
  func close() async throws {
    await gate.pass()
    try await connection.close()
  }
}

private final class Lines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  var all: [String] { lock.withLock { lines } }
  func add(_ line: String) { lock.withLock { lines.append(line) } }
}
