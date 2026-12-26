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
}
