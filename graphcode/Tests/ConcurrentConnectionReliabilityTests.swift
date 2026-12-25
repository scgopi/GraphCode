import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#endif

@Suite
struct ConcurrentConnectionReliabilityTests {
  private final class SocketPairHolder: @unchecked Sendable {
    let daemonEnd: Int32
    let peerEnd: Int32
    private let drainer: Task<Void, Never>?

    init(drain: Bool = true) {
      var pair: [Int32] = [0, 0]
      _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
      daemonEnd = pair[0]
      peerEnd = pair[1]
      if drain {
        let fd = pair[1]
        drainer = Task.detached {
          var sink = [UInt8](repeating: 0, count: 65536)
          while recv(fd, &sink, sink.count, 0) > 0 {}
        }
      } else {
        drainer = nil
      }
    }

    deinit {
      close(peerEnd)
      drainer?.cancel()
    }
  }

  private func makeRegistry(in dir: URL) -> ProjectRegistry {
    ProjectRegistry(
      persistenceDirectory: dir,
      ensureSession: { _, _ in },
      restoreRebootedSessions: nil,
      terminateSession: { _, _ in },
      restartSession: nil,
      evaluatePredicate: { _ in false },
      checkPredicate: nil,
      deliverMessage: nil,
      awaitRenameWindow: nil,
      captureScript: nil,
      readUsage: nil,
      readGoalVerdict: nil,
      readActivity: nil,
      readSummary: nil,
      readSessionTitle: nil,
      readCurrentSessionTitle: nil,
      readPresence: nil,
      sessionAlive: nil,
      sessionLiveness: nil,
      composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) },
      quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] },
      releaseRemoteHost: nil,
      admitRemoteHost: nil)
  }

  @Test
  func removeConnectionReentrantWithJoinSidebarsLeavesNoZombieConnection() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-reentrant-remove-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      let registry = makeRegistry(in: dir)
      var initialPaths: [String] = []
      for index in 0..<12 {
        let folder = dir.appendingPathComponent("init-\(index)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        initialPaths.append(folder.path)
      }

      let seedPeer = SocketPairHolder()
      let seedID = UUID()
      await registry.addConnection(id: seedID, fileDescriptor: seedPeer.daemonEnd)
      for path in initialPaths {
        await registry.handle(.openProject(path: path), connectionID: seedID)
      }
      await registry.removeConnection(seedID)

      var leakedRecipients: [String] = []
      for round in 0..<6 {
        let sidebarPeer = SocketPairHolder()
        let sidebarID = UUID()
        await registry.addConnection(id: sidebarID, fileDescriptor: sidebarPeer.daemonEnd)
        await registry.handle(.restoreOpenProjects, connectionID: sidebarID)

        let openerPeer = SocketPairHolder()
        let openerID = UUID()
        await registry.addConnection(id: openerID, fileDescriptor: openerPeer.daemonEnd)

        var newPaths: [String] = []
        for index in 0..<8 {
          let folder = dir.appendingPathComponent("race-\(round)-\(index)", isDirectory: true)
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          newPaths.append(folder.path)
        }

        await withTaskGroup(of: Void.self) { group in
          group.addTask {
            await registry.removeConnection(sidebarID)
          }
          group.addTask {
            for path in newPaths {
              await registry.handle(.openProject(path: path), connectionID: openerID)
            }
          }
        }
        await registry.removeConnection(openerID)

        let checkerPeer = SocketPairHolder()
        let checkerID = UUID()
        await registry.addConnection(id: checkerID, fileDescriptor: checkerPeer.daemonEnd)
        for path in newPaths {
          await registry.handle(.openProject(path: path), connectionID: checkerID)
          let observed = LockIsolated<[String]>([])
          let tap = DaemonLog.shared.tap { line in
            if line.contains("event=broadcast"), line.contains("kind=graphChanged") {
              observed.withValue { $0.append(line) }
            }
          }
          defer { DaemonLog.shared.untap(tap) }
          await registry.handle(
            .graphCommand(
              projectPath: path,
              command: .createNode(
                NodeDraft(title: "Check", loopType: .turnBased, firstInstruction: "x"))),
            connectionID: checkerID)
          for line in observed.value where !line.contains("recipients=1 ") {
            leakedRecipients.append("\(path): \(line)")
          }
        }
        await registry.removeConnection(checkerID)
      }

      #expect(
        leakedRecipients.isEmpty,
        "departed sidebar remained subscribed after removeConnection: \(leakedRecipients.prefix(3))"
      )
    }
  }

  @Test
  func backlogValveDropWakesParkedReader() async {
    let pair = SocketPairHolder(drain: false)
    let budget = 4 * 1024
    OutboundChannels.open(pair.daemonEnd, backlogBudget: budget)
    defer { OutboundChannels.close(pair.daemonEnd) }

    let readerExited = LockIsolated(false)
    let readerTask = Task.detached {
      _ = try? FramedMessageIO.readFrame(from: pair.daemonEnd)
      readerExited.setValue(true)
    }
    try? await Task.sleep(for: .milliseconds(50))

    let payload = Data(repeating: 0x61, count: 16 * 1024)
    for _ in 0..<8 {
      if !OutboundChannels.send(payload, to: pair.daemonEnd) { break }
    }

    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline, !readerExited.value {
      try? await Task.sleep(for: .milliseconds(20))
    }
    readerTask.cancel()
    #expect(readerExited.value, "backlog valve drop did not wake the parked reader")
  }

  @Test
  func uuidKeyedOutboundChannelsIsolateRecycledDescriptors() throws {
    let first = SocketPairHolder(drain: false)
    let idA = UUID()
    OutboundChannels.open(connectionID: idA, fileDescriptor: first.daemonEnd)
    OutboundChannels.close(connectionID: idA)

    let second = SocketPairHolder(drain: false)
    let recycledFD = first.daemonEnd
    if second.daemonEnd != recycledFD {
      #expect(dup2(second.daemonEnd, recycledFD) == recycledFD)
      close(second.daemonEnd)
    }

    let idB = UUID()
    OutboundChannels.open(connectionID: idB, fileDescriptor: recycledFD)
    defer { OutboundChannels.close(connectionID: idB) }

    // A stale send or duplicate close targeting the departed connection ID must never touch
    // the new connection that inherited the same descriptor number.
    let staleAccepted = OutboundChannels.send(Data("stale".utf8), toConnectionID: idA)
    OutboundChannels.close(connectionID: idA)
    let intended = Data("intended-for-b".utf8)
    let freshAccepted = OutboundChannels.send(intended, toConnectionID: idB)

    #expect(!staleAccepted)
    #expect(freshAccepted)
    let received = try FramedMessageIO.readFrame(from: second.peerEnd)
    #expect(received == intended)
  }

  @Test
  func deferredDescriptorCloseKeepsDescriptorReservedUntilReaderReleasesIt() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-deferred-fd-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      let registry = makeRegistry(in: dir)
      let pair = SocketPairHolder(drain: false)
      let id = UUID()
      let connection = BufferedUnixSocketConnection(
        id: id,
        fileDescriptor: pair.daemonEnd,
        closesDescriptorOnClose: false)
      defer { connection.closeDescriptor() }

      await registry.addConnection(id: id, connection: connection)

      let readerDone = LockIsolated(false)
      let reader = Task {
        _ = try? await connection.receiveFrame()
        readerDone.setValue(true)
      }
      try? await Task.sleep(for: .milliseconds(40))

      // Simulates eviction/removeConnection running while the reader loop still owns the fd.
      await registry.removeConnection(id)

      #expect(connection.isClosed)
      #expect(fcntl(pair.daemonEnd, F_GETFD) != -1)

      let deadline = ContinuousClock.now + .seconds(2)
      while ContinuousClock.now < deadline, !readerDone.value {
        try? await Task.sleep(for: .milliseconds(20))
      }
      reader.cancel()
      #expect(readerDone.value)

      connection.closeDescriptor()
      #expect(fcntl(pair.daemonEnd, F_GETFD) == -1)
      #expect(errno == EBADF)
    }
  }

  @Test
  func flagOffPreservesLegacyConnectionLifecycle() async throws {
    try await RemoteDaemons.$rampOverride.withValue(false) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-flag-off-ipc-\(UUID().uuidString)", isDirectory: true)
      let project = dir.appendingPathComponent("project", isDirectory: true)
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      let registry = makeRegistry(in: dir)
      let pair = SocketPairHolder()
      let id = UUID()
      await registry.addConnection(id: id, fileDescriptor: pair.daemonEnd)
      let result = await registry.apply(.openProject(path: project.path), connectionID: id)
      #expect(result?.error == nil)
      await registry.removeConnection(id)
    }
  }
}
