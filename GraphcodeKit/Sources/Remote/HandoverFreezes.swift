import Foundation

/// The projects this host keeps still while a Mac takes them back:
/// `<support directory>/handover/<hash of the path>.freeze`. The Mac's side is its
/// `HandoverRecord`.
///
/// Called under the lock of `HandoverMarks`, except by the host's daemon when it thaws a project
/// by itself, which raises the ownership number first.
struct HandoverFreezes: Sendable {
  enum FreezeError: Error, Equatable {
    /// Another Mac is taking the project back.
    case heldByAnother(UUID)
  }

  private struct Freeze: Codable {
    var version = 1
    var attempt: UUID
    var project: String
    /// Changes with every sign of life from the Mac.
    var sign = UUID()
  }

  private let directory: URL

  init(supportDirectory: URL) {
    directory = supportDirectory.appendingPathComponent("handover", isDirectory: true)
  }

  func url(for project: String) -> URL {
    directory.appendingPathComponent("\(GraphcodeSHA256.hex(Data(project.utf8))).freeze")
  }

  /// A file that cannot be read still keeps the project still.
  func isFrozen(_ project: String) -> Bool {
    FileManager.default.fileExists(atPath: url(for: project).path)
  }

  /// Again for the same attempt, it is a sign of life. A damaged file is taken over: whoever
  /// wrote it copies again once the number has moved on.
  func freeze(_ project: String, attempt: UUID) throws {
    if let holder = holder(of: project), holder != attempt {
      throw FreezeError.heldByAnother(holder)
    }
    try DurableFile.createDirectory(directory)
    try DurableFile.replace(
      url(for: project), with: JSONEncoder().encode(Freeze(attempt: attempt, project: project)))
  }

  /// False when the project is no longer frozen for this attempt.
  func renew(_ project: String, attempt: UUID) throws -> Bool {
    guard holder(of: project) == attempt else { return false }
    try freeze(project, attempt: attempt)
    return true
  }

  /// Leaves another attempt's freeze alone.
  func thaw(_ project: String, attempt: UUID) throws {
    guard holder(of: project) == attempt else { return }
    try remove(project)
  }

  /// What `HandoverThawClock` watches. Nil when the project is not frozen.
  func sign(of project: String) -> String? {
    guard isFrozen(project) else { return nil }
    guard let data = try? Data(contentsOf: url(for: project)) else { return "unreadable" }
    return GraphcodeSHA256.hex(data)
  }

  /// For the host itself, once the ownership number is raised: from then on nothing the Mac
  /// copied can be used. Does nothing when the Mac gave a sign of life in between.
  func thawItself(_ project: String, sign: String) throws {
    guard self.sign(of: project) == sign else { return }
    try remove(project)
  }

  private func holder(of project: String) -> UUID? {
    guard let data = try? Data(contentsOf: url(for: project)),
      let freeze = try? JSONDecoder().decode(Freeze.self, from: data), freeze.project == project
    else { return nil }
    return freeze.attempt
  }

  private func remove(_ project: String) throws {
    try FileManager.default.removeItem(at: url(for: project))
    try DurableFile.syncDirectory(directory)
  }
}

/// `GRAPHCODE_TEST_HANDOVER_LIMIT`, in seconds, lets a test over real ssh see a long wait end
/// without sitting through it. It can only make a limit shorter.
enum HandoverTestLimit {
  static let variable = "GRAPHCODE_TEST_HANDOVER_LIMIT"

  static func shortened(
    _ limit: Duration, environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Duration {
    guard let given = environment[variable].flatMap(Int.init), given > 0 else { return limit }
    return min(limit, .seconds(given))
  }
}

/// Says when a frozen project has waited long enough for its Mac. It counts from when this
/// daemon first saw the last sign of life, so a restart begins again and a changed wall clock
/// does not matter.
struct HandoverThawClock: Sendable {
  static let limit = HandoverTestLimit.shortened(.seconds(900))

  private var seen: [String: (sign: String, since: ContinuousClock.Instant)] = [:]

  mutating func isDue(
    _ project: String, sign: String?, now: ContinuousClock.Instant = .now
  ) -> Bool {
    guard let sign else {
      seen[project] = nil
      return false
    }
    guard let last = seen[project], last.sign == sign else {
      seen[project] = (sign, now)
      return false
    }
    return last.since.duration(to: now) >= Self.limit
  }
}
