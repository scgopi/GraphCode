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

  /// Made by hand, to try the feature where the ramp is 0, as in a stable. At 0 every launch of the
  /// app deletes `rampFlag`; this one GraphCode only ever reads.
  public static var trialFlag: URL { trialFlag(beside: rampFlag) }

  static func trialFlag(beside flag: URL) -> URL {
    flag.deletingLastPathComponent().appendingPathComponent("remote-daemons.trial")
  }

  public static var isRampedOn: Bool {
    if let rampOverride { return rampOverride }
    if usesInstalledSupportDirectoryInTestHost { return false }
    return isRampedOn(flag: rampFlag)
  }

  public static func isRampedOn(flag: URL) -> Bool {
    rampOverride
      ?? [flag, trialFlag(beside: flag)].contains {
        FileManager.default.fileExists(atPath: $0.path)
      }
  }

  /// Wins over the files `isServing` looks at, for tests only.
  @TaskLocal static var servingOverride: Bool?

  /// Whether what serves a handed-over project has to run. The flag alone decides whether a
  /// project may be handed over; turning it off must not strand one that already was.
  public static var isServing: Bool {
    if let servingOverride { return servingOverride }
    if isRampedOn { return true }
    if rampOverride != nil || usesInstalledSupportDirectoryInTestHost { return false }
    return isServing(directory: SupportDirectory.url)
  }

  static func isServing(directory: URL) -> Bool {
    if isHost(directory: directory) || hasLeftovers(directory: directory) { return true }
    let list = DelegatedProjects(directory: directory)
    guard FileManager.default.fileExists(atPath: list.fileURL.path) else { return false }
    // A list nobody can read may still name a project. `load` would log it on every save.
    return (try? list.hosts().isEmpty) != true
  }

  /// Whether messages of a host's removed daemon are still to be fetched. They are applied by
  /// their ids like any others from a host, also with the flag off and nothing handed over.
  public static func hasLeftovers(directory: URL) -> Bool {
    !HandoverLeftovers.files(in: HandoverLeftovers.directory(in: directory)).isEmpty
  }

  /// False when at most a daemon was left on a host. A list nobody can read may name a project.
  public static func mayHaveProjectOnHost(directory: URL = SupportDirectory.url) -> Bool {
    (try? DelegatedProjects(directory: directory).read().isEmpty) != true
  }

  /// Whether this machine's daemon owns projects that a Mac shows. It does not depend on the
  /// ramp: a project that was handed over stays here without it.
  public static func isHost(directory: URL) -> Bool {
    FileManager.default.fileExists(atPath: hostMark(in: directory).path)
  }

  /// Written on a host by setup, and taken away by removal.
  static func hostMark(in directory: URL) -> URL {
    directory.appendingPathComponent("host-daemon.on")
  }

  private static var usesInstalledSupportDirectoryInTestHost: Bool {
    guard NodRuntimeLocator.isTestHost else { return false }
    let override = ProcessInfo.processInfo.environment[SupportDirectory.environmentKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return override?.isEmpty ?? true
  }
}
