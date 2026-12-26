import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Where to find the `zmx` binary — see docs/07-roadmap.md's zmx integration.
/// `make install-zmx` copies the build output here, mirroring how `graphcoded` itself
/// lives under `~/.graphcode`: a fixed, known path is simpler than requiring `zmx` on the
/// app's (often minimal, launchd-provided) `PATH`.
public enum ZmxLocator {
  private static let probeMarker = "__GC_ZMX_PATH__"
  static let probeTimeoutSeconds: TimeInterval = 5
  static let exitWaitTimeoutSeconds: TimeInterval = 1
  static let missCacheTTLSeconds: TimeInterval = 5

  final class FallbackCache: @unchecked Sendable {
    static let shared = FallbackCache()
    private let stateLock = NSLock()
    private let probeLock = NSLock()
    private var key: String?
    private var resolvedPath: String?
    private var missExpiresAt: Date = .distantPast

    func lookup(
      cacheKey: String,
      now: Date = Date(),
      isExecutable: (String) -> Bool,
      compute: () -> String?
    ) -> String? {
      if let hit = fastPath(cacheKey: cacheKey, now: now, isExecutable: isExecutable) {
        return hit.value
      }

      // Single-flight: only one caller probes the login shell at a time.
      probeLock.lock()
      defer { probeLock.unlock() }

      if let hit = fastPath(cacheKey: cacheKey, now: now, isExecutable: isExecutable) {
        return hit.value
      }

      let computed = compute()
      stateLock.lock()
      defer { stateLock.unlock() }

      if let computed, !computed.isEmpty, isExecutable(computed) {
        key = cacheKey
        resolvedPath = computed
        missExpiresAt = .distantPast
        return computed
      }

      // Never replace a still-executable found path with a failed re-probe.
      if key == cacheKey, let existing = resolvedPath, isExecutable(existing) {
        return existing
      }

      key = cacheKey
      resolvedPath = nil
      missExpiresAt = now.addingTimeInterval(missCacheTTLSeconds)
      return nil
    }

    private struct CacheHit {
      let value: String?
    }

    private func fastPath(
      cacheKey: String, now: Date, isExecutable: (String) -> Bool
    ) -> CacheHit? {
      stateLock.lock()
      defer { stateLock.unlock() }
      guard key == cacheKey else { return nil }
      if let cached = resolvedPath {
        // Keep a found path for as long as it remains executable; never expire on a timer.
        return isExecutable(cached) ? CacheHit(value: cached) : nil
      }
      return now < missExpiresAt ? CacheHit(value: nil) : nil
    }

    func reset() {
      stateLock.lock()
      key = nil
      resolvedPath = nil
      missExpiresAt = .distantPast
      stateLock.unlock()
    }
  }

  /// Resolves and caches the fallback `zmx` path once at daemon startup before serving so
  /// synchronous `binaryURL` / `isInstalled` reads never block concurrency threads.
  public static func warm() {
    #if !os(Windows)
      guard RemoteDaemons.isServing else { return }
      _ = binaryURL
    #endif
  }

  public static var binaryURL: URL {
    #if os(Windows)
      resolve(
        candidates(
          executableDirectory: Bundle.main.executableURL?.deletingLastPathComponent(),
          supportBinDirectory: SupportDirectory.binDirectory,
          executableName: "zmx.exe"),
        isExecutable: FileManager.default.isExecutableFile(atPath:))
    #else
      let env = ProcessInfo.processInfo.environment
      let isExecutable = FileManager.default.isExecutableFile(atPath:)
      return resolveUnix(
        supportBinDirectory: SupportDirectory.binDirectory,
        rampedOn: RemoteDaemons.isServing,
        isExecutable: isExecutable,
        loginShellLookup: {
          let zshPath = ZshLocator.binaryPath(environment: env, isExecutable: isExecutable)
          let cacheKey =
            "\(env["PATH"] ?? "")|\(env["HOME"] ?? "")|\(env["ZDOTDIR"] ?? "")|\(zshPath ?? "")"
          return FallbackCache.shared.lookup(cacheKey: cacheKey, isExecutable: isExecutable) {
            guard let zshPath else { return nil }
            return loginShellZmxPath(zshPath: zshPath, environment: env, isExecutable: isExecutable)
          }
        },
        processPathLookup: {
          processPathZmx(environment: env, isExecutable: isExecutable)
        })
    #endif
  }

  public static var isInstalled: Bool {
    FileManager.default.isExecutableFile(atPath: binaryURL.path)
  }

  /// The places `zmx` may live, most preferred first; the last is the support directory's
  /// `bin`, which is also what is reported when none of them exists. The Windows package
  /// installs `zmx.exe` beside `graphcoded.exe` and never copies it into the support
  /// directory, so the running executable's own directory comes first.
  static func candidates(
    executableDirectory: URL?, supportBinDirectory: URL, executableName: String
  ) -> [URL] {
    let supportBinary = supportBinDirectory.appendingPathComponent(executableName)
    guard let executableDirectory else { return [supportBinary] }
    return [executableDirectory.appendingPathComponent(executableName), supportBinary]
  }

  static func resolve(_ candidates: [URL], isExecutable: (String) -> Bool) -> URL {
    candidates.first { isExecutable($0.path) } ?? candidates[candidates.count - 1]
  }

  static func resolveUnix(
    supportBinDirectory: URL,
    rampedOn: Bool,
    isExecutable: (String) -> Bool,
    loginShellLookup: () -> String?,
    processPathLookup: () -> String?
  ) -> URL {
    let supportBinary = supportBinDirectory.appendingPathComponent("zmx")
    guard rampedOn else { return supportBinary }
    if isExecutable(supportBinary.path) { return supportBinary }
    // Try process PATH first (free, no subprocess) before spawning an interactive login shell.
    if let envPath = processPathLookup(), !envPath.isEmpty, isExecutable(envPath) {
      return URL(fileURLWithPath: envPath)
    }
    if let loginPath = loginShellLookup(), !loginPath.isEmpty, isExecutable(loginPath) {
      return URL(fileURLWithPath: loginPath)
    }
    return supportBinary
  }

  static func processPathZmx(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) -> String? {
    guard let pathValue = environment["PATH"] else { return nil }
    for entry in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
      let dir = String(entry)
      let candidate = dir.hasSuffix("/") ? "\(dir)zmx" : "\(dir)/zmx"
      if isExecutable(candidate) { return candidate }
    }
    return nil
  }

  static func loginShellZmxPath(
    zshPath: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    timeout: TimeInterval = probeTimeoutSeconds,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) -> String? {
    #if canImport(Darwin) || canImport(Glibc)
      let process = Process()
      process.executableURL = URL(fileURLWithPath: zshPath)
      // `+m` disables job control (MONITOR) so `zsh -i` never stops on SIGTTIN/SIGTTOU when
      // invoked from a background daemon without a controlling tty, while still sourcing `.zshrc`.
      process.arguments = [
        "+m", "-i", "-l", "-c",
        "p=$(whence -p -- zmx 2>/dev/null) && printf '\\n\(probeMarker)%s\\n' \"$p\"",
      ]
      var probeEnv = environment
      for key in probeEnv.keys where AgentEnvironment.isInheritedAgentIdentity(key) {
        probeEnv.removeValue(forKey: key)
      }
      process.environment = probeEnv

      let stdout = Pipe()
      process.standardOutput = stdout
      process.standardError = DiscardedStream.handle()
      process.standardInput = FileHandle.nullDevice

      let exitWaiter = ExitWaiter()
      process.terminationHandler = { _ in
        exitWaiter.markExited()
      }

      do {
        try process.runWithOpenSignals()
      } catch {
        process.terminationHandler = nil
        try? stdout.fileHandleForWriting.close()
        try? stdout.fileHandleForReading.close()
        return nil
      }
      try? stdout.fileHandleForWriting.close()

      let readHandle = stdout.fileHandleForReading
      let readFD = readHandle.fileDescriptor
      let currentFlags = fcntl(readFD, F_GETFL)
      if currentFlags != -1 {
        _ = fcntl(readFD, F_SETFL, currentFlags | O_NONBLOCK)
      }

      var accumulated = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      var foundPath: String?

      func drainReadable() -> Bool {
        var sawEOF = false
        while true {
          let count = read(readFD, &buffer, buffer.count)
          if count > 0 {
            accumulated.append(contentsOf: buffer[0..<count])
          } else if count == 0 {
            sawEOF = true
            break
          } else if errno == EINTR {
            continue
          } else {
            break
          }
        }
        return sawEOF
      }

      // Poll until a complete marker line arrives, the shell exits (even if a `.zshrc`
      // background job holds stdout open), or the timeout expires.
      let deadline = Date().addingTimeInterval(timeout)
      while true {
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        let sliceMs = Int32(max(1, min(50, Int(remaining * 1000))))
        var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, sliceMs)
        if ready > 0 {
          let sawEOF = drainReadable()
          if let matched = parseCompleteMarkerLine(accumulated, isExecutable: isExecutable) {
            foundPath = matched
            break
          }
          if sawEOF || (descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
            break
          }
        }
        if exitWaiter.hasExited || !process.isRunning {
          _ = drainReadable()
          break
        }
      }

      try? readHandle.close()
      if !exitWaiter.hasExited {
        if foundPath != nil {
          _ = exitWaiter.wait(timeout: 0.05)
        }
        if !exitWaiter.hasExited, process.isRunning {
          // Interactive zsh ignores SIGTERM; SIGKILL so neither the shell nor a reader leaks.
          _ = kill(process.processIdentifier, SIGKILL)
        }
        // Wait through terminationHandler with a short bound rather than waitUntilExit(),
        // which has parked indefinitely on an already-exited child in this codebase.
        _ = exitWaiter.wait(timeout: exitWaitTimeoutSeconds)
      }

      if let foundPath { return foundPath }
      guard let output = String(data: accumulated, encoding: .utf8) else { return nil }
      return parseLoginShellOutput(output, isExecutable: isExecutable)
    #else
      return nil
    #endif
  }

  static func parseCompleteMarkerLine(
    _ data: Data,
    isExecutable: (String) -> Bool
  ) -> String? {
    guard let output = String(data: data, encoding: .utf8) else { return nil }
    var searchStart = output.startIndex
    while let markerRange = output.range(of: probeMarker, range: searchStart..<output.endIndex) {
      let lineStart = markerRange.lowerBound
      let atLineBoundary =
        lineStart == output.startIndex || output[output.index(before: lineStart)].isNewline
      if atLineBoundary,
        let newline = output[markerRange.upperBound...].firstIndex(where: \.isNewline)
      {
        let path = String(output[markerRange.upperBound..<newline])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty, isExecutable(path) {
          return path
        }
      }
      searchStart = markerRange.upperBound
    }
    return nil
  }

  static func parseLoginShellOutput(
    _ output: String,
    isExecutable: (String) -> Bool
  ) -> String? {
    for line in output.split(whereSeparator: \.isNewline).reversed() {
      guard line.hasPrefix(probeMarker) else { continue }
      let path = String(line.dropFirst(probeMarker.count))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !path.isEmpty, isExecutable(path) else { continue }
      return path
    }
    return nil
  }

  static func resetCacheForTesting() {
    FallbackCache.shared.reset()
  }
}

private final class ExitWaiter: @unchecked Sendable {
  private let condition = NSCondition()
  private var exited = false

  var hasExited: Bool {
    condition.lock()
    defer { condition.unlock() }
    return exited
  }

  func markExited() {
    condition.lock()
    exited = true
    condition.broadcast()
    condition.unlock()
  }

  @discardableResult
  func wait(timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    condition.lock()
    defer { condition.unlock() }
    while !exited {
      if !condition.wait(until: deadline) {
        break
      }
    }
    return exited
  }
}
