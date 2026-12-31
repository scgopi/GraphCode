import Foundation

#if canImport(Darwin) || canImport(Glibc)
  #if canImport(Darwin)
    import Darwin
  #else
    import Glibc
  #endif

  public enum DaemonStartup {
    public enum InstanceLockAcquisition {
      case acquired(DaemonInstanceLock, waitedSeconds: TimeInterval)
      case alreadyRunning(String, waitedSeconds: TimeInterval)
      case unavailable(String)
      case failed(String)
    }

    public static let defaultLockWaitLimit: TimeInterval = 5
    public static let defaultLockPollInterval: TimeInterval = 0.1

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

    public static func acquireInstanceLock(
      supportDirectory: URL,
      socketURL: URL,
      lockOutranksSocket: Bool = false,
      waitLimit: TimeInterval = defaultLockWaitLimit,
      pollInterval: TimeInterval = defaultLockPollInterval,
      now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
      sleep: (TimeInterval) -> Void = { duration in
        guard duration > 0 else { return }
        Thread.sleep(forTimeInterval: duration)
      }
    ) -> InstanceLockAcquisition {
      func attempt() -> InstanceLockAcquisition {
        do {
          return .acquired(
            try DaemonInstanceLock(
              supportDirectory: supportDirectory,
              socketURL: socketURL,
              lockOutranksSocket: lockOutranksSocket),
            waitedSeconds: 0)
        } catch DaemonInstanceLockError.alreadyRunning(let path) {
          return .alreadyRunning(path, waitedSeconds: 0)
        } catch {
          if lockOutranksSocket {
            return .failed("\(error)")
          }
          if DaemonInstanceLock.socketHasLiveListener(at: socketURL) {
            return .alreadyRunning(socketURL.path, waitedSeconds: 0)
          }
          return .unavailable("\(error)")
        }
      }

      let initial = attempt()
      guard case .alreadyRunning(var blockingPath, _) = initial else {
        return initial
      }
      let effectiveLimit = lockOutranksSocket ? 0 : max(0, waitLimit)
      guard effectiveLimit > 0 else {
        return initial
      }

      let start = now()
      let deadline = start + effectiveLimit
      let step = max(0.001, pollInterval)
      while true {
        let current = now()
        let remaining = deadline - current
        guard remaining > 0 else {
          return .alreadyRunning(blockingPath, waitedSeconds: max(0, current - start))
        }
        sleep(min(step, remaining))
        switch attempt() {
        case .acquired(let lock, _):
          return .acquired(lock, waitedSeconds: max(0, now() - start))
        case .alreadyRunning(let path, _):
          blockingPath = path
        case .unavailable(let reason):
          return .unavailable(reason)
        case .failed(let reason):
          return .failed(reason)
        }
      }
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
  ///
  /// `lockOutranksSocket` skips that probe. On a host with its own daemon (`RemoteDaemons.isHost`)
  /// every daemon takes the lock, so a live listener can only be the forward of a Mac that
  /// took the path while this daemon was down.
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

    public init(
      supportDirectory: URL, socketURL: URL, lockOutranksSocket: Bool = false
    ) throws {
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
      if !lockOutranksSocket, Self.socketHasLiveListener(at: socketURL) {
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

  /// The listening socket of a daemon on a host with its own daemon (`RemoteDaemons.isHost`).
  ///
  /// Released Macs remove `graphcoded.sock` there: 0.1.78 and older on every connection,
  /// newer ones when nothing answers. A listener whose path is gone or somebody else's still
  /// runs, and no client finds it. So the accept loop, which is the only thread that uses the
  /// descriptor, looks at the path as it goes and binds again.
  public final class ReclaimingUnixListener: @unchecked Sendable {
    public enum ListenerError: Error, Equatable, Sendable {
      case pathTooLong(String)
      case failed(step: String, errno: Int32)
    }

    /// How long to leave a path that somebody else holds, after taking it from others
    /// `count` times in a row: two processes that both want it must not trade it in a tight
    /// loop. A path that is merely missing has no holder to fight and is not made to wait.
    struct Backoff {
      var first: TimeInterval = 5
      var longest: TimeInterval = 60

      func wait(afterTaking count: Int) -> TimeInterval {
        count == 0 ? 0 : min(longest, first * pow(2, Double(min(count, 16) - 1)))
      }
    }

    private struct Identity: Equatable {
      let device: UInt64
      let inode: UInt64
    }

    private let path: String
    private let backlog: Int32
    private let backoff: Backoff
    private let checkInterval: TimeInterval
    /// Guards `identity` and `isClosed`: exit runs on another thread than the accept loop.
    private let lock = NSLock()
    private var identity: Identity
    private var isClosed = false
    private var descriptor: Int32
    private var rebinds = 0
    private var timesTaken = 0
    private var lastTaken = Date.distantPast
    private var nextCheck = Date.distantPast
    private var reportedFailure = false

    public convenience init(path: String, backlog: Int32) throws {
      try self.init(path: path, backlog: backlog, backoff: Backoff(), checkInterval: 1)
    }

    init(path: String, backlog: Int32, backoff: Backoff, checkInterval: TimeInterval) throws {
      self.path = path
      self.backlog = backlog
      self.backoff = backoff
      self.checkInterval = checkInterval
      (descriptor, identity) = try Self.bindBesideAndRename(path: path, backlog: backlog)
    }

    /// The next connection. Waits for as long as it takes.
    public func accept() -> Int32 {
      while true {
        keepPath()
        if let connection = pendingConnection(waitMilliseconds: 1000) { return connection }
      }
    }

    /// Removes the path, unless it has become somebody else's.
    public func removePath() {
      lock.withLock {
        isClosed = true
        if Self.identity(of: path) == identity { unlink(path) }
      }
    }

    var ownsPath: Bool {
      lock.withLock { Self.identity(of: path) == identity }
    }

    private var overflow: [Int32] = []

    private func pendingConnection(waitMilliseconds: Int32) -> Int32? {
      if !overflow.isEmpty { return overflow.removeFirst() }
      return Self.acceptOne(descriptor, waitMilliseconds: waitMilliseconds)
    }

    private static func acceptOne(_ listener: Int32, waitMilliseconds: Int32) -> Int32? {
      var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, waitMilliseconds) > 0 else { return nil }
      #if canImport(Darwin)
        let connection = Darwin.accept(listener, nil, nil)
      #else
        let connection = Glibc.accept(listener, nil, nil)
      #endif
      return connection >= 0 ? connection : nil
    }

    func keepPath(now: Date = Date()) {
      guard now >= nextCheck else { return }
      nextCheck = now.addingTimeInterval(checkInterval)
      guard !ownsPath else {
        if now.timeIntervalSince(lastTaken) > 2 * backoff.longest { timesTaken = 0 }
        return
      }
      let holder = Self.identity(of: path) == nil ? "none" : "other"
      if holder == "other" {
        guard now >= lastTaken.addingTimeInterval(backoff.wait(afterTaking: timesTaken))
        else { return }
        timesTaken += 1
        lastTaken = now
      }
      do {
        let retired = descriptor
        let replaced: Bool = try lock.withLock {
          guard !isClosed else { return false }
          (descriptor, identity) = try Self.bindBesideAndRename(path: path, backlog: backlog)
          return true
        }
        guard replaced else { return }
        // Clients that connected before the path was taken wait on the old descriptor, and
        // none can join them now.
        while let connection = Self.acceptOne(retired, waitMilliseconds: 0) {
          overflow.append(connection)
        }
        Self.posixClose(retired)
        reportedFailure = false
        rebinds += 1
        // Each power of two: a Mac that keeps removing the path would fill the log.
        guard rebinds & (rebinds - 1) == 0 else { return }
        DaemonLog.shared.record(
          "socket-rebound",
          [("path", path), ("count", String(rebinds)), ("was_held_by", holder)])
      } catch {
        guard !reportedFailure else { return }
        reportedFailure = true
        DaemonLog.shared.record(
          "socket-rebind-failed", [("path", path), ("reason", "\(error)")])
      }
    }

    /// Listens under a private name first, so that the path never leads nowhere.
    private static func bindBesideAndRename(
      path: String, backlog: Int32
    ) throws -> (Int32, Identity) {
      let beside = URL(fileURLWithPath: path).deletingLastPathComponent()
        .appendingPathComponent(".gcd.\(getpid())").path
      #if canImport(Darwin)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      #else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #endif
      guard descriptor >= 0 else { throw ListenerError.failed(step: "socket", errno: errno) }
      var isDone = false
      defer {
        if !isDone {
          posixClose(descriptor)
          unlink(beside)
        }
      }
      _ = fcntl(descriptor, F_SETFD, fcntl(descriptor, F_GETFD) | FD_CLOEXEC)

      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      #endif
      let capacity = MemoryLayout.size(ofValue: address.sun_path)
      guard beside.utf8.count < capacity, path.utf8.count < capacity else {
        throw ListenerError.pathTooLong(path)
      }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: beside.utf8) }
      unlink(beside)
      let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0 else { throw ListenerError.failed(step: "bind", errno: errno) }
      guard listen(descriptor, backlog) == 0 else {
        throw ListenerError.failed(step: "listen", errno: errno)
      }
      guard let identity = identity(of: beside) else {
        throw ListenerError.failed(step: "stat", errno: errno)
      }
      guard rename(beside, path) == 0 else {
        throw ListenerError.failed(step: "rename", errno: errno)
      }
      isDone = true
      return (descriptor, identity)
    }

    private static func identity(of path: String) -> Identity? {
      var status = stat()
      guard lstat(path, &status) == 0 else { return nil }
      return Identity(
        device: UInt64(truncatingIfNeeded: status.st_dev), inode: UInt64(status.st_ino))
    }

    private static func posixClose(_ descriptor: Int32) {
      #if canImport(Darwin)
        _ = Darwin.close(descriptor)
      #else
        _ = Glibc.close(descriptor)
      #endif
    }
  }
#endif
