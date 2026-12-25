import Foundation

/// Where to find the `zmx` binary — see docs/07-roadmap.md's zmx integration.
/// `make install-zmx` copies the build output here, mirroring how `graphcoded` itself
/// lives under `~/.graphcode`: a fixed, known path is simpler than requiring `zmx` on the
/// app's (often minimal, launchd-provided) `PATH`.
public enum ZmxLocator {
  private static let probeMarker = "__GC_ZMX_PATH__"
  private static let probeTimeoutSeconds: TimeInterval = 5
  private static let cacheTTLSeconds: TimeInterval = 60
  private static let missCacheTTLSeconds: TimeInterval = 5

  private final class FallbackCache: @unchecked Sendable {
    static let shared = FallbackCache()
    private let lock = NSLock()
    private var key: String?
    private var resolvedPath: String?
    private var expiresAt: Date = .distantPast

    func lookup(
      cacheKey: String,
      isExecutable: (String) -> Bool,
      compute: () -> String?
    ) -> String? {
      let now = Date()
      lock.lock()
      if key == cacheKey, now < expiresAt {
        let cached = resolvedPath
        if cached == nil || (cached.map(isExecutable) == true) {
          lock.unlock()
          return cached
        }
      }
      lock.unlock()

      let computed = compute()
      let ttl = computed == nil ? missCacheTTLSeconds : cacheTTLSeconds
      lock.lock()
      key = cacheKey
      resolvedPath = computed
      expiresAt = Date().addingTimeInterval(ttl)
      lock.unlock()
      return computed
    }

    func reset() {
      lock.lock()
      key = nil
      resolvedPath = nil
      expiresAt = .distantPast
      lock.unlock()
    }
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
        rampedOn: RemoteDaemons.isRampedOn,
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
    if let loginPath = loginShellLookup(), !loginPath.isEmpty, isExecutable(loginPath) {
      return URL(fileURLWithPath: loginPath)
    }
    if let envPath = processPathLookup(), !envPath.isEmpty, isExecutable(envPath) {
      return URL(fileURLWithPath: envPath)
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
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) -> String? {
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

    final class OutputBox: @unchecked Sendable {
      var data = Data()
    }
    let collected = OutputBox()
    let group = DispatchGroup()
    group.enter()
    process.terminationHandler = { _ in group.leave() }

    do {
      try process.run()
    } catch {
      process.terminationHandler = nil
      group.leave()
      try? stdout.fileHandleForWriting.close()
      return nil
    }
    try? stdout.fileHandleForWriting.close()

    group.enter()
    DispatchQueue.global(qos: .utility).async {
      collected.data = stdout.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }

    if group.wait(timeout: .now() + probeTimeoutSeconds) == .timedOut {
      if process.isRunning { process.terminate() }
      return nil
    }

    guard let output = String(data: collected.data, encoding: .utf8) else { return nil }
    return parseLoginShellOutput(output, isExecutable: isExecutable)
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
