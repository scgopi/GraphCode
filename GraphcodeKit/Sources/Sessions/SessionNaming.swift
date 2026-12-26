import Foundation

/// Whether a loop's session is named after the loop's title rather than its node id —
/// `FeatureRamps.sessionNaming`, mirrored here because `graphcoded` and the CLI have no
/// ramps of their own. Off, every backend launches exactly as it did before.
public enum SessionNaming {
  /// Wins over `rampFlag`, for tests only. Task-local so one test's ramp never reaches
  /// another suite's argv assertions running in parallel.
  @TaskLocal static var rampOverride: Bool?

  public static var rampFlag: URL {
    SupportDirectory.url.appendingPathComponent("session-naming.on")
  }

  public static var isRampedOn: Bool {
    rampOverride
      ?? (!NodRuntimeLocator.isTestHost
        && (HostSettingsFile().namesSessions
          ?? FileManager.default.fileExists(atPath: rampFlag.path)))
  }

  /// The name a session for `title` launches under, or `nil` while the ramp is off. The
  /// untitled fallback is no name: a suggested title replaces it moments after launch.
  public static func displayName(forTitle title: String) -> String? {
    isRampedOn && title != NodeDraft.untitledFallback ? title : nil
  }

  /// Single-line session label for `title`, or `nil` when ramp is off, placeholder, or blank.
  public static func label(forTitle title: String) -> String? {
    displayName(forTitle: title).flatMap(CLISessionBackendKind.sessionLabel)
  }

  static var sessionsDirectory: URL {
    SupportDirectory.url.appendingPathComponent("sessions", isDirectory: true)
  }

  public static func desiredTitleFile(forNodeID nodeID: UUID) -> URL {
    sessionsDirectory.appendingPathComponent("\(nodeID.uuidString).title")
  }

  public static func appliedTitleFile(forNodeID nodeID: UUID) -> URL {
    sessionsDirectory.appendingPathComponent("\(nodeID.uuidString).applied-title")
  }

  public static func writeDesiredTitle(_ title: String, forNodeID nodeID: UUID) {
    guard let label = CLISessionBackendKind.sessionLabel(title) else { return }
    writeTitleFile(label, to: desiredTitleFile(forNodeID: nodeID))
  }

  public static func readDesiredTitle(forNodeID nodeID: UUID) -> String? {
    readTitleFile(at: desiredTitleFile(forNodeID: nodeID))
  }

  public static func writeAppliedTitle(_ title: String, forNodeID nodeID: UUID) {
    guard let label = CLISessionBackendKind.sessionLabel(title) else { return }
    writeTitleFile(label, to: appliedTitleFile(forNodeID: nodeID))
  }

  public static func readAppliedTitle(forNodeID nodeID: UUID) -> String? {
    readTitleFile(at: appliedTitleFile(forNodeID: nodeID))
  }

  /// Records that a Claude session was launched or resumed with `--name <label>`.
  /// Always updates both `.applied-title` and `.title` so a stale `.title` can never
  /// revert the launched name on the next hook invocation.
  public static func recordLaunchTitle(for node: LoopNode) {
    guard node.backend == .claudeCode, let label = label(forTitle: node.title) else { return }
    writeAppliedTitle(label, forNodeID: node.id)
    writeDesiredTitle(label, forNodeID: node.id)
  }

  /// Title to pass to `--name` when resuming a local Claude session. If this loop predates
  /// title sync (no `applied-title` on disk) and its transcript already holds a different
  /// `custom-title` from a pre-upgrade `/rename`, returns `nil` so `--resume` preserves
  /// that name until the next poll reconciles it into the loop title.
  public static func resumeDisplayName(
    forTitle title: String, nodeID: UUID, backend: CLISessionBackendKind, projectPath: String?
  ) -> String? {
    guard let displayName = displayName(forTitle: title) else { return nil }
    guard backend == .claudeCode,
      projectPath.flatMap(RemoteProjectLocation.parse(projectPath:)) == nil,
      readAppliedTitle(forNodeID: nodeID) == nil,
      let sessionID = SessionIDStore.load(forNodeID: nodeID),
      let transcript = ClaudeSessionLog.transcript(forSessionID: sessionID),
      let existing = ClaudeSessionLog.customTitle(
        inLines: SummaryBeatBuilder.tailLines(of: transcript)),
      existing != CLISessionBackendKind.sessionLabel(displayName)
    else { return displayName }
    return nil
  }

  public static func removeTitleState(forNodeID nodeID: UUID) {
    try? FileManager.default.removeItem(at: desiredTitleFile(forNodeID: nodeID))
    try? FileManager.default.removeItem(at: appliedTitleFile(forNodeID: nodeID))
  }

  private static func writeTitleFile(_ value: String, to url: URL) {
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try value.write(to: url, atomically: true, encoding: .utf8)
    } catch {
      return
    }
  }

  private static func readTitleFile(at url: URL) -> String? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
