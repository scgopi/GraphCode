import Foundation

/// A person's answer to the usage counts notice, in `~/.graphcode/usage-consent.json`.
///
/// One file for the whole Mac account, whatever workspace is open: turning the counts off in
/// one workspace turns them off in all of them. The daemon reads it before every count, so
/// nothing is counted before the notice was answered either.
public struct UsageConsent: Codable, Equatable, Sendable {
  /// Raise it when what is sent changes. Whoever left the counts on is asked again; whoever
  /// turned them off is not.
  public static let currentNotice = 1

  public var answeredNotice: Int
  public var isOn: Bool

  public init(answeredNotice: Int = UsageConsent.currentNotice, isOn: Bool) {
    self.answeredNotice = answeredNotice
    self.isOn = isOn
  }

  public var allowsCounts: Bool { isOn && answeredNotice >= Self.currentNotice }

  public static func needsNotice(_ consent: UsageConsent?) -> Bool {
    guard let consent else { return true }
    return consent.isOn && !consent.allowsCounts
  }

  public static func url(in home: URL) -> URL {
    home.appendingPathComponent("usage-consent.json")
  }

  /// Nil when nobody answered yet, or the file cannot be read: both mean ask, and send nothing.
  public static func load(from home: URL = SupportDirectory.defaultURL) -> UsageConsent? {
    (try? Data(contentsOf: url(in: home)))
      .flatMap { try? JSONDecoder().decode(UsageConsent.self, from: $0) }
  }

  public func save(to home: URL = SupportDirectory.defaultURL) throws {
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try JSONEncoder().encode(self).write(to: Self.url(in: home), options: .atomic)
  }
}

/// Why this process may not count or send, whatever the person answered.
public enum UsageBlock: Equatable, Sendable {
  case debugBuild
  case testRun
  case environment(String)

  public static let environmentKey = "GRAPHCODE_USAGE_COUNTS"

  public static var current: UsageBlock? {
    #if DEBUG
      return .debugBuild
    #else
      return block(in: ProcessInfo.processInfo.environment)
    #endif
  }

  static func block(in environment: [String: String]) -> UsageBlock? {
    if environment["XCTestConfigurationFilePath"] != nil || environment["CI"] != nil {
      return .testRun
    }
    // Anything but a clear yes is a no: a typo in an off switch must not leave it on.
    if let value = environment[environmentKey]?.lowercased(), !value.isEmpty,
      !["1", "on", "true", "yes"].contains(value)
    {
      return .environment(environmentKey)
    }
    if let value = environment["DO_NOT_TRACK"]?.lowercased(), !value.isEmpty,
      !["0", "false"].contains(value)
    {
      return .environment("DO_NOT_TRACK")
    }
    return nil
  }
}
