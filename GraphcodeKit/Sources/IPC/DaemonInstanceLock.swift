import Foundation

#if canImport(Darwin) || canImport(Glibc)
  #if canImport(Darwin)
    import Darwin
  #else
    import Glibc
  #endif

  public enum DaemonStartup {
    /// Returns the version string to print and exit on when `--version` is requested and
    /// `remoteDaemons` is ramped on; returns `nil` when the ramp is off or `--version` was
    /// not passed.
    public static func versionLine(
      arguments: [String],
      isRampedOn: Bool = RemoteDaemons.isRampedOn,
      version: String = DaemonIdentity.version,
      build: String = DaemonIdentity.build
    ) -> String? {
      guard isRampedOn else { return nil }
      guard arguments.dropFirst().contains("--version") else { return nil }
      return "graphcoded \(version) (\(build))\n"
    }
  }

  public enum DaemonInstanceLockError: Error, Equatable, Sendable {
    case alreadyRunning(String)
    case lockFileFailed(errno: Int32)
  }

  /// Exclusive process lock for a Unix `graphcoded` instance.
  ///
  /// Uses a non-blocking `flock(LOCK_EX | LOCK_NB)` on `<support>/graphcoded.lock` opened
  /// with `O_CLOEXEC` so child sessions never inherit the lock and a crashed daemon
  /// releases it automatically in the kernel. Also probes an existing socket path before
  /// allowing startup to unlink it, protecting a live pre-lock daemon while still
  /// recovering from a stale socket left by a crash (`ECONNREFUSED`).
  public final class DaemonInstanceLock: @unchecked Sendable {
    public static let filename = "graphcoded.lock"

    public let lockURL: URL
    private let lock = NSLock()
    private var fileDescriptor: Int32

    public var isHeld: Bool {
      lock.withLock { fileDescriptor >= 0 }
    }

    var heldDescriptor: Int32 {
      lock.withLock { fileDescriptor }
    }

    public init(supportDirectory: URL, socketURL: URL) throws {
      self.lockURL = supportDirectory.appendingPathComponent(Self.filename)
      try FileManager.default.createDirectory(
        at: supportDirectory, withIntermediateDirectories: true)
      #if canImport(Darwin)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      #else
        let fd = Glibc.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      #endif
      guard fd >= 0 else {
        throw DaemonInstanceLockError.lockFileFailed(errno: errno)
      }
      let descriptorFlags = fcntl(fd, F_GETFD)
      if descriptorFlags >= 0 {
        _ = fcntl(fd, F_SETFD, descriptorFlags | FD_CLOEXEC)
      }
      guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        let code = errno
        Self.posixClose(fd)
        if code == EWOULDBLOCK || code == EAGAIN {
          throw DaemonInstanceLockError.alreadyRunning(lockURL.path)
        }
        throw DaemonInstanceLockError.lockFileFailed(errno: code)
      }
      if Self.socketHasLiveListener(at: socketURL) {
        Self.posixClose(fd)
        throw DaemonInstanceLockError.alreadyRunning(socketURL.path)
      }
      _ = ftruncate(fd, 0)
      let pidLine = "\(getpid())\n"
      _ = pidLine.withCString { cString in
        write(fd, cString, strlen(cString))
      }
      self.fileDescriptor = fd
    }

    /// Releases the lock by closing its descriptor without unlinking `graphcoded.lock`
    /// (unlinking an `flock` file would let a racing contender lock a brand-new inode).
    public func release() {
      let fdToClose: Int32 = lock.withLock {
        let current = fileDescriptor
        fileDescriptor = -1
        return current
      }
      if fdToClose >= 0 {
        Self.posixClose(fdToClose)
      }
    }

    deinit {
      release()
    }

    static func socketHasLiveListener(at socketURL: URL) -> Bool {
      guard FileManager.default.fileExists(atPath: socketURL.path) else { return false }
      #if canImport(Darwin)
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
      #else
        let probe = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #endif
      guard probe >= 0 else { return false }
      defer { posixClose(probe) }

      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      #endif
      let path = socketURL.path
      guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
      withUnsafeMutablePointer(to: &address.sun_path) { pathField in
        pathField.withMemoryRebound(
          to: CChar.self, capacity: MemoryLayout.size(ofValue: pathField.pointee)
        ) { pointer in
          _ = path.withCString { cPath in
            strncpy(pointer, cPath, MemoryLayout.size(ofValue: pathField.pointee) - 1)
          }
        }
      }

      let flags = fcntl(probe, F_GETFL, 0)
      if flags >= 0 {
        _ = fcntl(probe, F_SETFL, flags | O_NONBLOCK)
      }
      let result = withUnsafePointer(to: &address) { addressPointer -> Int32 in
        addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rawPointer in
          connect(probe, rawPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      if result == 0 { return true }
      return errno == EINPROGRESS || errno == EAGAIN || errno == EWOULDBLOCK
    }

    private static func posixClose(_ fd: Int32) {
      #if canImport(Darwin)
        _ = Darwin.close(fd)
      #else
        _ = Glibc.close(fd)
      #endif
    }
  }
#endif
