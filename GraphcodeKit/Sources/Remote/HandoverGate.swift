import Foundation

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

  private struct State {
    var reason: String?
    var working = 0
    var saving = 0
    /// Saves so far, so that a release can tell that one came in between.
    var saves = 0
  }

  private let directory: URL
  private let whyHeld: @Sendable (String) -> String?
  private var states: [String: State] = [:]
  private var outboxes: [String: RelayOutbox] = [:]

  /// `whyHeld` reads what is on the disk, for a project this daemon has not seen yet.
  init(supportDirectory: URL, whyHeld: @escaping @Sendable (String) -> String?) {
    directory = supportDirectory.appendingPathComponent("handover/held", isDirectory: true)
    self.whyHeld = whyHeld
  }

  private func state(_ project: String) -> State {
    if let state = states[project] { return state }
    let state = State(reason: whyHeld(project))
    states[project] = state
    return state
  }

  func reason(_ project: String) -> String? { state(project).reason }

  // MARK: - Work

  /// Runs `body`, which a freeze then waits for, or throws `Held`.
  func work<Value: Sendable>(
    on project: String, _ body: @Sendable () async throws -> Value
  ) async throws -> Value {
    if let reason = state(project).reason { throw Held(reason: reason) }
    states[project]?.working += 1
    defer { states[project]?.working -= 1 }
    return try await body()
  }

  /// Nil when the command was saved instead.
  func perform<Value: Sendable>(
    _ command: RelayedCommand, _ body: @Sendable () async throws -> Value
  ) async throws -> Value? {
    let project = command.projectPath
    guard let reason = state(project).reason else { return try await work(on: project, body) }
    guard command.command.maySaveForLater else { throw Held(reason: reason) }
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
  func hold(_ project: String, because reason: String) {
    _ = state(project)
    states[project]?.reason = reason
  }

  /// Returns once nothing that began before `hold` is still running.
  func quiet(_ project: String) async throws {
    while state(project).working > 0 { try await Task.sleep(for: .milliseconds(20)) }
  }

  /// Hands on what was saved, oldest first, and stops holding in the same moment as the last
  /// one is gone: a message that came in between would otherwise stay behind for good.
  ///
  /// Throws while any are left, and the project stays held.
  func release(
    _ project: String, send: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @escaping @Sendable (RelayedCommand, String) async -> Void
  ) async throws {
    let outbox = try outbox(project)
    while true {
      try Task.checkCancellation()
      let before = state(project).saves
      await outbox.drain(send: send, onRefused: onRefused)
      let left = await outbox.waiting.count
      guard left == 0 else {
        throw HandoverFailure.unreachable("\(left) messages could not be handed on yet")
      }
      let now = state(project)
      if now.saving == 0, now.saves == before {
        states[project]?.reason = nil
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
