import Foundation

/// Whether remote daemons are enabled for this install — `FeatureRamps.remoteDaemons`,
/// mirrored into `<support directory>/remote-daemons.on` because `graphcoded` and the CLI
/// have no ramps of their own.
public enum RemoteDaemons {
  /// Wins over `rampFlag`, for tests only. Task-local so one test's ramp never reaches
  /// another suite running in parallel.
  @TaskLocal public static var rampOverride: Bool?

  public static var rampFlag: URL {
    SupportDirectory.url.appendingPathComponent("remote-daemons.on")
  }

  public static var isRampedOn: Bool {
    if let rampOverride { return rampOverride }
    if usesInstalledSupportDirectoryInTestHost { return false }
    return FileManager.default.fileExists(atPath: rampFlag.path)
  }

  public static func isRampedOn(flag: URL) -> Bool {
    rampOverride ?? FileManager.default.fileExists(atPath: flag.path)
  }

  private static var usesInstalledSupportDirectoryInTestHost: Bool {
    guard NodRuntimeLocator.isTestHost else { return false }
    let override = ProcessInfo.processInfo.environment[SupportDirectory.environmentKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return override?.isEmpty ?? true
  }
}
