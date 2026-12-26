import Foundation

/// What a `GraphStore` and the stores of its composites have under way that no caller waits
/// for. A project can only be handed over once there is none of it left.
///
/// Until `close` it only counts.
public final class StoreWork: @unchecked Sendable {
  private let lock = NSLock()
  private var closed = false
  private var running: [UUID: String] = [:]
  private var checks: [UUID: @Sendable () -> Void] = [:]

  var isClosed: Bool { lock.withLock { closed } }
  var names: [String] { lock.withLock { Set(running.values).sorted() } }

  /// For work that something already under way started.
  func begin(_ name: String) -> UUID {
    let id = UUID()
    lock.withLock { running[id] = name }
    return id
  }

  /// For what starts by itself. Nil once closed.
  func beginUnlessClosed(_ name: String) -> UUID? {
    let id = UUID()
    return lock.withLock {
      guard !closed else { return nil }
      running[id] = name
      return id
    }
  }

  func end(_ id: UUID) {
    lock.withLock { _ = running.removeValue(forKey: id) }
  }

  /// Nothing starts by itself any more, and every check under way is given up.
  func close() {
    let given = lock.withLock {
      closed = true
      defer { checks = [:] }
      return Array(checks.values)
    }
    for giveUp in given { giveUp() }
  }

  func reopen() { lock.withLock { closed = false } }

  /// Nil when `close` came first. Only for a question that changes nothing until it is
  /// answered, because it may still run on.
  func check<Answer: Sendable>(
    _ ask: @escaping @Sendable () async -> Answer
  ) async -> Answer? {
    let relay = DeadlineRelay<Answer>()
    let asking = Task { await relay.settle(await ask()) }
    let id = UUID()
    let giveUp: @Sendable () -> Void = {
      Task {
        await relay.settle(nil)
        // Not before: a check that ends when it is cancelled would answer first.
        asking.cancel()
      }
    }
    let isAdmitted = lock.withLock {
      guard !closed else { return false }
      checks[id] = giveUp
      return true
    }
    if !isAdmitted { giveUp() }
    let answer = await withTaskCancellationHandler {
      await relay.wait()
    } onCancel: {
      asking.cancel()
    }
    lock.withLock { _ = checks.removeValue(forKey: id) }
    return answer
  }
}

/// Launches and kills under way, by project.
final class DetachedSessionWork: @unchecked Sendable {
  private let lock = NSLock()
  private var counts: [String: Int] = [:]

  /// Counts before the task exists, so that nobody looks in between.
  func run(_ project: String?, _ body: @escaping @Sendable () async -> Void) {
    let project = project ?? ""
    lock.withLock { counts[project, default: 0] += 1 }
    Task.detached { [self] in
      await body()
      lock.withLock { counts[project] = counts[project].flatMap { $0 > 1 ? $0 - 1 : nil } }
    }
  }

  func isRunning(_ project: String) -> Bool { lock.withLock { counts[project] != nil } }
}
