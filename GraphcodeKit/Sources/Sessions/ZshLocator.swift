import Foundation

public enum ZshLocator {
  public static let defaultPath = "/bin/zsh"

  private static let fallbackPaths = [
    "/usr/bin/zsh",
    "/usr/local/bin/zsh",
    "/opt/homebrew/bin/zsh",
  ]

  @TaskLocal static var pathOverrideForTesting: String??

  public enum ZshError: Error, Equatable, LocalizedError, Sendable {
    case missingZsh(searchedPaths: [String])

    public var errorDescription: String? {
      "zsh is required to run GraphCode loops, but no executable 'zsh' was found at /bin/zsh or on PATH. Install zsh (for example, apt install zsh) and ensure it is on PATH."
    }
  }

  public static func binaryPath(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) -> String? {
    if let override = pathOverrideForTesting {
      return override
    }
    return resolve(environment: environment, isExecutable: isExecutable)
  }

  public static func binaryURL(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) -> URL? {
    binaryPath(environment: environment, isExecutable: isExecutable).map(URL.init(fileURLWithPath:))
  }

  public static func requireExecutablePath(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) throws -> String {
    if let path = binaryPath(environment: environment, isExecutable: isExecutable) {
      return path
    }
    throw ZshError.missingZsh(searchedPaths: candidatePaths(environment: environment))
  }

  public static func requireExecutableURL(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
  ) throws -> URL {
    URL(
      fileURLWithPath: try requireExecutablePath(
        environment: environment, isExecutable: isExecutable))
  }

  public static var executablePath: String {
    guard RemoteDaemons.isRampedOn else { return defaultPath }
    return binaryPath() ?? defaultPath
  }

  static func resolve(
    environment: [String: String],
    isExecutable: (String) -> Bool
  ) -> String? {
    for candidate in candidatePaths(environment: environment) where isExecutable(candidate) {
      return candidate
    }
    return nil
  }

  static func candidatePaths(environment: [String: String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    func appendUnique(_ path: String) {
      if seen.insert(path).inserted {
        result.append(path)
      }
    }

    appendUnique(defaultPath)
    if let pathValue = environment["PATH"] {
      for entry in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
        let dir = String(entry)
        let candidate = dir.hasSuffix("/") ? "\(dir)zsh" : "\(dir)/zsh"
        appendUnique(candidate)
      }
    }
    for fallback in fallbackPaths {
      appendUnique(fallback)
    }
    return result
  }
}
