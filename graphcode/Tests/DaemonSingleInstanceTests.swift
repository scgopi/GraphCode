import Foundation
import Testing

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#endif

@Suite
struct DaemonSingleInstanceTests {
  private func makeTempSupportDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-lock-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func bindUnixSocket(at url: URL, listenSocket: Bool) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(fd >= 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutablePointer(to: &addr.sun_path) { pathField in
      pathField.withMemoryRebound(
        to: CChar.self, capacity: MemoryLayout.size(ofValue: pathField.pointee)
      ) { ptr in
        _ = url.path.withCString { cPath in
          strncpy(ptr, cPath, MemoryLayout.size(ofValue: pathField.pointee) - 1)
        }
      }
    }
    let bound = withUnsafePointer(to: &addr) { addrPtr -> Int32 in
      addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawPtr in
        bind(fd, rawPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    #expect(bound == 0)
    if listenSocket {
      #expect(listen(fd, 4) == 0)
    }
    return fd
  }

  @Test
  func versionLineRespectsRemoteDaemonsFlag() {
    #expect(
      DaemonStartup.versionLine(
        arguments: ["graphcoded", "--version"], isRampedOn: true, version: "1.2.3", build: "456")
        == "graphcoded 1.2.3 (456)\n")
    #expect(
      DaemonStartup.versionLine(
        arguments: ["graphcoded", "--version"], isRampedOn: false, version: "1.2.3", build: "456")
        == nil)
    #expect(
      DaemonStartup.versionLine(
        arguments: ["graphcoded"], isRampedOn: true, version: "1.2.3", build: "456")
        == nil)
  }

  @Test
  func secondLockContenderIsRejectedWhileFirstIsHeld() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let first = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    defer { first.release() }
    #expect(first.isHeld)

    #expect(throws: DaemonInstanceLockError.alreadyRunning(first.lockURL.path)) {
      _ = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    }
  }

  @Test
  func lockDescriptorHasCloseOnExecSet() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let lock = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    defer { lock.release() }

    let flags = fcntl(lock.heldDescriptor, F_GETFD)
    #expect(flags >= 0)
    #expect((flags & FD_CLOEXEC) != 0)
  }

  @Test
  func staleSocketFromCrashRecoversAfterLockIsReleased() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let first = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    let boundFD = try bindUnixSocket(at: sock, listenSocket: true)
    // Simulate crash: close socket and release flock while leaving the socket file behind.
    close(boundFD)
    first.release()
    #expect(FileManager.default.fileExists(atPath: sock.path))

    let recovered = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    defer { recovered.release() }
    #expect(recovered.isHeld)
  }

  @Test
  func liveSocketWithoutLockFileIsNotReplaced() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let liveFD = try bindUnixSocket(at: sock, listenSocket: true)
    defer { close(liveFD) }

    #expect(throws: DaemonInstanceLockError.alreadyRunning(sock.path)) {
      _ = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    }
  }

  @Test
  func onAMarkedHostTheLockOutranksALiveSocketButNotAnotherLock() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")
    let forward = try bindUnixSocket(at: sock, listenSocket: true)
    defer { close(forward) }

    let first = try DaemonInstanceLock(
      supportDirectory: dir, socketURL: sock, lockOutranksSocket: true)
    defer { first.release() }
    #expect(first.isHeld)
    #expect(throws: DaemonInstanceLockError.alreadyRunning(first.lockURL.path)) {
      _ = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock, lockOutranksSocket: true)
    }
  }

  @Test
  func theMarkIsTheFileHostSetupWrites() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(!RemoteDaemons.isHost(directory: dir))
    try Data("{}".utf8).write(to: dir.appendingPathComponent("host-daemon.on"))
    #expect(RemoteDaemons.isHost(directory: dir))
  }

  @Test
  func aPathSomebodyElseHoldsIsTakenBackAtGrowingIntervals() throws {
    let dir = URL(fileURLWithPath: "/tmp/gc-rl-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")
    let listener = try ReclaimingUnixListener(
      path: sock.path, backlog: 4, backoff: .init(first: 5, longest: 20), checkInterval: 0)
    var held: [Int32] = []
    defer { for descriptor in held { close(descriptor) } }
    func takeAway() throws {
      try FileManager.default.removeItem(at: sock)
      held.append(try bindUnixSocket(at: sock, listenSocket: true))
      #expect(!listener.ownsPath)
    }
    let start = Date()

    try takeAway()
    listener.keepPath(now: start)
    #expect(listener.ownsPath)

    try takeAway()
    listener.keepPath(now: start.addingTimeInterval(4))
    #expect(!listener.ownsPath)
    listener.keepPath(now: start.addingTimeInterval(5))
    #expect(listener.ownsPath)

    try takeAway()
    listener.keepPath(now: start.addingTimeInterval(14))
    #expect(!listener.ownsPath)
    listener.keepPath(now: start.addingTimeInterval(15))
    #expect(listener.ownsPath)

    // Nobody holds it, so there is nobody to wait for.
    try FileManager.default.removeItem(at: sock)
    listener.keepPath(now: start.addingTimeInterval(16))
    #expect(listener.ownsPath)

    try takeAway()
    listener.removePath()
    #expect(FileManager.default.fileExists(atPath: sock.path))
  }

  @Test
  func startupLockIsAcquiredWhenRemoteDaemonsIsOff() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    RemoteDaemons.$rampOverride.withValue(false) {
      RemoteDaemons.$servingOverride.withValue(false) {
        var sleeps: [TimeInterval] = []
        let firstOutcome = DaemonStartup.acquireInstanceLock(
          supportDirectory: dir,
          socketURL: sock,
          sleep: { sleeps.append($0) })
        guard case .acquired(let first, let firstWaited) = firstOutcome else {
          Issue.record("Expected acquired lock, got \(firstOutcome)")
          return
        }
        defer { first.release() }
        #expect(first.isHeld)
        #expect(firstWaited == 0)
        #expect(sleeps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: first.lockURL.path))

        let secondOutcome = DaemonStartup.acquireInstanceLock(
          supportDirectory: dir, socketURL: sock, waitLimit: 0)
        guard case .alreadyRunning(let blockingPath, let secondWaited) = secondOutcome else {
          Issue.record("Expected alreadyRunning, got \(secondOutcome)")
          return
        }
        #expect(blockingPath == first.lockURL.path)
        #expect(secondWaited == 0)
      }
    }
  }

  @Test
  func startupLockContinuesWithoutLockWhenLockFileCannotBeCreated() throws {
    let readOnlyDir = try makeTempSupportDir()
    let socketDir = try makeTempSupportDir()
    defer {
      _ = chmod(readOnlyDir.path, 0o700)
      try? FileManager.default.removeItem(at: readOnlyDir)
      try? FileManager.default.removeItem(at: socketDir)
    }
    #expect(chmod(readOnlyDir.path, 0o500) == 0)
    let sock = socketDir.appendingPathComponent("graphcoded.sock")

    let outcome = DaemonStartup.acquireInstanceLock(
      supportDirectory: readOnlyDir, socketURL: sock, waitLimit: 0)
    guard case .unavailable(let reason) = outcome else {
      Issue.record("Expected unavailable lock, got \(outcome)")
      return
    }
    #expect(!reason.isEmpty)
  }

  @Test
  func startupLockStillRejectsLiveSocketWhenLockFileCannotBeCreated() throws {
    let readOnlyDir = try makeTempSupportDir()
    let socketDir = try makeTempSupportDir()
    defer {
      _ = chmod(readOnlyDir.path, 0o700)
      try? FileManager.default.removeItem(at: readOnlyDir)
      try? FileManager.default.removeItem(at: socketDir)
    }
    #expect(chmod(readOnlyDir.path, 0o500) == 0)
    let sock = socketDir.appendingPathComponent("graphcoded.sock")
    let liveFD = try bindUnixSocket(at: sock, listenSocket: true)
    defer { close(liveFD) }

    let outcome = DaemonStartup.acquireInstanceLock(
      supportDirectory: readOnlyDir, socketURL: sock, waitLimit: 0)
    guard case .alreadyRunning(let blockingPath, _) = outcome else {
      Issue.record("Expected alreadyRunning, got \(outcome)")
      return
    }
    #expect(blockingPath == sock.path)
  }

  @Test
  func startupLockWaitsAndAcquiresWhenFreedWithinLimit() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let first = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    defer { first.release() }

    var clock: TimeInterval = 100
    var sleeps: [TimeInterval] = []
    let outcome = DaemonStartup.acquireInstanceLock(
      supportDirectory: dir,
      socketURL: sock,
      waitLimit: 5,
      pollInterval: 0.1,
      now: { clock },
      sleep: { duration in
        sleeps.append(duration)
        clock += duration
        if sleeps.count == 3 {
          first.release()
        }
      })

    guard case .acquired(let second, let waited) = outcome else {
      Issue.record("Expected acquired lock after wait, got \(outcome)")
      return
    }
    defer { second.release() }
    #expect(second.isHeld)
    #expect(sleeps.count == 3)
    #expect(abs(waited - 0.3) < 0.001)
  }

  @Test
  func startupLockWaitsAndFailsWhenTakenForWholeLimit() throws {
    let dir = try makeTempSupportDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sock = dir.appendingPathComponent("graphcoded.sock")

    let first = try DaemonInstanceLock(supportDirectory: dir, socketURL: sock)
    defer { first.release() }

    var clock: TimeInterval = 50
    var sleeps: [TimeInterval] = []
    let outcome = DaemonStartup.acquireInstanceLock(
      supportDirectory: dir,
      socketURL: sock,
      waitLimit: 5,
      pollInterval: 0.1,
      now: { clock },
      sleep: { duration in
        sleeps.append(duration)
        clock += duration
      })

    guard case .alreadyRunning(let blockingPath, let waited) = outcome else {
      Issue.record("Expected alreadyRunning after full wait, got \(outcome)")
      return
    }
    #expect(blockingPath == first.lockURL.path)
    #expect(sleeps.count == 50)
    #expect(abs(waited - 5.0) < 0.001)
  }

  @Test
  func startupLockOnHostDoesNotWaitAndRefusesUnwritableLockDir() throws {
    let dir = try makeTempSupportDir()
    let readOnlyDir = try makeTempSupportDir()
    let socketDir = try makeTempSupportDir()
    defer {
      _ = chmod(readOnlyDir.path, 0o700)
      try? FileManager.default.removeItem(at: dir)
      try? FileManager.default.removeItem(at: readOnlyDir)
      try? FileManager.default.removeItem(at: socketDir)
    }

    let sock = dir.appendingPathComponent("graphcoded.sock")
    let first = try DaemonInstanceLock(
      supportDirectory: dir, socketURL: sock, lockOutranksSocket: true)
    defer { first.release() }

    var sleeps: [TimeInterval] = []
    let contended = DaemonStartup.acquireInstanceLock(
      supportDirectory: dir,
      socketURL: sock,
      lockOutranksSocket: true,
      waitLimit: 5,
      pollInterval: 0.1,
      sleep: { sleeps.append($0) })
    guard case .alreadyRunning(let blockingPath, let waited) = contended else {
      Issue.record("Expected alreadyRunning on host, got \(contended)")
      return
    }
    #expect(blockingPath == first.lockURL.path)
    #expect(waited == 0)
    #expect(sleeps.isEmpty)

    #expect(chmod(readOnlyDir.path, 0o500) == 0)
    let unwritable = DaemonStartup.acquireInstanceLock(
      supportDirectory: readOnlyDir,
      socketURL: socketDir.appendingPathComponent("graphcoded.sock"),
      lockOutranksSocket: true,
      waitLimit: 5)
    guard case .failed(let reason) = unwritable else {
      Issue.record("Expected failed on host with unwritable lock dir, got \(unwritable)")
      return
    }
    #expect(!reason.isEmpty)
  }
}
