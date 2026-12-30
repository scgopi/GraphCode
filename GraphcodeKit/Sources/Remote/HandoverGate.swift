import Foundation

/// Which projects this daemon must not open, by their paths. What is on the disk counts the
/// first time it is asked, and after that what the daemon was told.
final class HandoverHolds: @unchecked Sendable {
  private let records: HandoverRecords
  private let freezes: HandoverFreezes
  private let directory: URL
  private let lock = NSLock()
  private var reasons: [String: String?] = [:]

  init(supportDirectory: URL) {
    records = HandoverRecords(directory: supportDirectory)
    freezes = HandoverFreezes(supportDirectory: supportDirectory)
    directory = supportDirectory.appendingPathComponent("handover", isDirectory: true)
  }

  func reason(_ project: String) -> String? {
    lock.withLock {
      if let known = reasons[project] { return known }
      let reason = reasonOnDisk(project)
      reasons[project] = .some(reason)
      return reason
    }
  }

  func hold(_ project: String, because reason: String) {
    lock.withLock { reasons[project] = .some(reason) }
  }

  func open(_ project: String) {
    lock.withLock { reasons[project] = .some(nil) }
  }

  private func reasonOnDisk(_ project: String) -> String? {
    guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
    guard RemoteProjectLocation.parse(projectPath: project) != nil else {
      return freezes.isFrozen(project) ? "The project is being taken back by a Mac." : nil
    }
    do {
      guard let record = try records.load(project), record.macHoldsProject else { return nil }
      return record.explanation
    } catch {
      return "The record of the project's handover cannot be read: \(error)."
    }
  }
}

/// What a daemon asks before it changes a project or starts one of its loops. The same on the
/// Mac and on the host.
///
/// While a project is held, messages and posts are saved on this machine's disk under their
/// ids, and everything else is refused.
actor HandoverGate {
  struct Held: Error, Equatable, CustomStringConvertible {
    let reason: String
    var description: String { "\(reason) Nothing was changed. Try again afterwards." }
  }

  enum Step: Sendable { case saving, opened }

  /// Lets a test act at the two moments that a command and the end of an arrival can meet in.
  @TaskLocal static var stepForTests: (@Sendable (Step) async -> Void)?

  private struct State {
    var reason: String?
    /// Older messages are still on their way, so new ones are saved. Nothing else waits.
    var savesMessages = false
    var working = 0
    var saving = 0
    /// Saves so far, so that a release can tell that one came in between.
    var saves = 0
    var isUnfinished = false
  }

  private nonisolated let directory: URL
  private let whyHeld: @Sendable (String) -> String?
  private var states: [String: State] = [:]
  private var outboxes: [String: RelayOutbox] = [:]

  /// `whyHeld` reads what is on the disk, for a project this daemon has not seen yet.
  init(supportDirectory: URL, whyHeld: @escaping @Sendable (String) -> String?) {
    directory = supportDirectory.appendingPathComponent("handover/held", isDirectory: true)
    self.whyHeld = whyHeld
  }

  nonisolated var hasSavedAnything: Bool {
    FileManager.default.fileExists(atPath: directory.path)
  }

  /// Every decision reads `states` after this, with no wait in between.
  private func load(_ project: String) async {
    guard states[project] == nil else { return }
    var state = State(reason: whyHeld(project))
    if state.reason == nil, let left = await reasonFromLeftovers(project) {
      state.reason = left
      state.isUnfinished = true
    }
    // Another call may have been here during the wait.
    if states[project] == nil { states[project] = state }
  }

  /// A daemon can die after what held a project is gone and before its messages were handed on.
  /// They still come before anything newer.
  private func reasonFromLeftovers(_ project: String) async -> String? {
    guard hasSavedAnything else { return nil }
    do {
      guard try await !outbox(project).waiting.isEmpty else { return nil }
      return "Messages saved during a handover are still being handed on."
    } catch {
      return "The messages saved during a handover cannot be read: \(error)."
    }
  }

  func reason(_ project: String) async -> String? {
    await load(project)
    return states[project]?.reason
  }

  /// Whether only messages from before a restart hold the project. Nobody else comes back for
  /// them, so a daemon asks this for each of its projects when it starts, and releases those.
  func isUnfinished(_ project: String) async -> Bool {
    await load(project)
    return states[project]?.isUnfinished ?? false
  }

  // MARK: - Work

  /// Runs `body`, which a freeze then waits for, or throws `Held`.
  func work<Value: Sendable>(
    on project: String, _ body: @Sendable () async throws -> Value
  ) async throws -> Value {
    await load(project)
    if let reason = states[project]?.reason { throw Held(reason: reason) }
    return try await count(project, body)
  }

  private func count<Value: Sendable>(
    _ project: String, _ body: @Sendable () async throws -> Value
  ) async throws -> Value {
    states[project]?.working += 1
    defer { states[project]?.working -= 1 }
    return try await body()
  }

  /// Nil when the command was saved instead.
  func perform<Value: Sendable>(
    _ command: RelayedCommand, _ body: @Sendable () async throws -> Value
  ) async throws -> Value? {
    let project = command.projectPath
    await load(project)
    let maySave = command.command.maySaveForLater
    if let reason = states[project]?.reason {
      guard maySave else { throw Held(reason: reason) }
    } else if states[project]?.savesMessages != true || !maySave {
      return try await count(project, body)
    }
    states[project]?.saving += 1
    defer {
      states[project]?.saving -= 1
      states[project]?.saves += 1
    }
    try await outbox(project).save(command)
    return nil
  }

  // MARK: - Holding

  /// From here on nothing new starts. What this rests on has to be on the disk already.
  func hold(_ project: String, because reason: String) async {
    await load(project)
    states[project]?.reason = reason
    states[project]?.isUnfinished = false
  }

  /// Saves messages until `release` and lets everything else through. Leftovers of a killed
  /// release are part of what waits.
  ///
  /// `isDue` is asked here, where no release can end between the answer and the saving: nobody
  /// would come back for what is saved after the last one.
  @discardableResult
  func saveMessages(_ project: String, if isDue: @Sendable () -> Bool) async -> Bool {
    await Self.stepForTests?(.saving)
    await load(project)
    guard isDue() else { return false }
    states[project]?.savesMessages = true
    guard states[project]?.isUnfinished == true else { return true }
    states[project]?.reason = nil
    states[project]?.isUnfinished = false
    return true
  }

  /// Returns once nothing that began before `hold` is still running.
  func quiet(
    _ project: String, until deadline: ContinuousClock.Instant? = nil
  ) async throws {
    while (states[project]?.working ?? 0) > 0 {
      if let deadline, ContinuousClock.now >= deadline {
        throw HandoverFailure.refused("the project did not come to rest: a command still running")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Hands on what was saved, oldest first, and stops holding in the same moment as the last
  /// one is gone: a message that came in between would otherwise stay behind for good.
  ///
  /// Throws while any are left, and the project stays held. `onEmpty` runs in that same moment,
  /// and the project stays held too when it throws.
  func release(
    _ project: String, send: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @escaping @Sendable (RelayedCommand, String) async -> Void,
    onEmpty: @Sendable () throws -> Void = {}
  ) async throws {
    await load(project)
    let outbox = try outbox(project)
    while true {
      try Task.checkCancellation()
      let before = states[project]?.saves
      await outbox.drain(send: send, onRefused: onRefused)
      let left = await outbox.waiting.count
      guard left == 0 else {
        throw HandoverFailure.unreachable(
          "\(left) \(left == 1 ? "message" : "messages") could not be handed on yet")
      }
      // No wait between this look and the opening.
      if let now = states[project], now.saving == 0, now.saves == before {
        try onEmpty()
        states[project]?.reason = nil
        states[project]?.savesMessages = false
        states[project]?.isUnfinished = false
        await Self.stepForTests?(.opened)
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func saved(_ project: String) async throws -> [RelayedCommand] {
    try await outbox(project).waiting
  }

  private func outbox(_ project: String) throws -> RelayOutbox {
    if let outbox = outboxes[project] { return outbox }
    try DurableFile.createDirectory(directory)
    let outbox = try RelayOutbox(host: project, directory: directory)
    outboxes[project] = outbox
    return outbox
  }
}

/// The Mac's calls of a handover, one at a time for each project, each checked against the
/// record when its turn comes. `HandoverMarks` is the same for the host.
actor HandoverTurns {
  enum TurnError: Error, Equatable {
    /// The handover has gone on since this call was made.
    case over
  }

  private let records: HandoverRecords
  private var last: [String: Task<Void, Never>] = [:]

  init(records: HandoverRecords) {
    self.records = records
  }

  /// `limit` has to be shorter than the engine's own, or a call that hangs holds up the thaw
  /// too. `effect` has to stop when its task is cancelled.
  func perform<Value: Sendable>(
    _ record: HandoverRecord, limit: Duration,
    _ effect: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let previous = last[record.macName]
    let turn = Task { [records] () -> Result<Value, any Error> in
      await previous?.value
      guard let current = try? records.load(record.macName), current.id == record.id,
        current.position == record.position
      else { return .failure(TurnError.over) }
      let result = await withDeadline(limit) { () async -> Result<Value, any Error> in
        do { return .success(try await effect()) } catch { return .failure(error) }
      }
      return result
        ?? .failure(
          HandoverFailure.unreachable("not done within \(limit.components.seconds) seconds"))
    }
    last[record.macName] = Task { _ = await turn.value }
    return try await turn.value.get()
  }
}
