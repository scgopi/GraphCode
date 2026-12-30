import Foundation

/// Persists graphs off the actor that changes them — the disk-side twin of
/// `OutboundChannel` (issue #307).
///
/// `GraphStore.broadcast()` used to call `persistence.saveGraph` synchronously, so every
/// mutation held the `GraphStore` actor across a full serialise-and-write — the shape
/// #291 removed from the socket path, one layer over: a memo measured at 0.03–2.13 s
/// against a 0.003 s socket round trip, with the variance coming from the filesystem.
///
/// A save is handed here and the actor returns. One serial queue writes; consecutive
/// saves of the same project collapse to the newest snapshot (the graph is a value and
/// the file is a whole, so nothing older has anything left to say), which turns a burst
/// of memos into one write. `flush` waits for everything queued — what the daemon calls
/// on its way out, and what a test calls before reading the file back.
///
/// A save that fails is kept and repeated until it, or a newer one of the same project, is
/// in the file. Whoever waited for it has heard `false` by then.
public final class GraphWriter: @unchecked Sendable {
  private let persistence: ProjectPersistence
  private let queue = DispatchQueue(label: "dev.graphcode.graphcoded.persist", qos: .utility)
  private let lock = NSLock()
  private struct Save {
    var graph: LoopGraph
    var isDurable = false
    var waiting: [@Sendable (Bool) -> Void] = []
  }
  private var pending: [String: Save] = [:]
  /// Out of `pending` and not yet in the file. One at a time, as the queue is serial.
  private var writing: LoopGraph?
  private var scheduled = false
  /// The newest state of each project whose last save failed.
  private var failed: [String: Save] = [:]
  private var repeatIsScheduled = false
  private var pause: Duration
  private let pauses: ClosedRange<Duration>
  private let right: @Sendable (String) -> Right
  private let report: @Sendable (String) -> Void
  private let write: @Sendable (LoopGraph, Bool) -> Bool

  /// Whether a save that failed may still be written.
  public enum Right: Sendable {
    case mine
    /// Another machine runs the project: its file is newer, and the save is dropped.
    case gone
    /// Nobody can tell just now. The save is kept, not written, and asked about again.
    case unknown
  }

  /// `right` is asked when a save fails and before it is repeated.
  public convenience init(
    persistence: ProjectPersistence, right: @escaping @Sendable (String) -> Right = { _ in .mine }
  ) {
    self.init(persistence: persistence, right: right) {
      persistence.saveGraph($0, durably: $1)
    }
  }

  /// `write` stands in for the save itself, so a test can hold it back.
  init(
    persistence: ProjectPersistence, pauses: ClosedRange<Duration> = .seconds(1)...(.seconds(60)),
    right: @escaping @Sendable (String) -> Right = { _ in .mine },
    report: @escaping @Sendable (String) -> Void = { DaemonLog.shared.record($0) },
    write: @escaping @Sendable (LoopGraph, Bool) -> Bool
  ) {
    self.persistence = persistence
    self.pauses = pauses
    pause = pauses.lowerBound
    self.right = right
    self.report = report
    self.write = write
  }

  /// Queues the newest snapshot of a project and returns at once.
  public func save(_ graph: LoopGraph) {
    enqueue(graph, durably: false, completion: nil)
  }

  /// Queues a snapshot and reports whether it, or a newer one of the same project, is in the
  /// file. That outlives this process, and costs no flush of the drive; a power cut can undo it.
  public func save(_ graph: LoopGraph, completion: @escaping @Sendable (Bool) -> Void) {
    enqueue(graph, durably: false, completion: completion)
  }

  /// Queues a snapshot and reports whether it, or a newer one of the same project, reached
  /// the disk itself rather than the system's cache. Saves are written in the order they are
  /// queued, so an older one never lands on top of this.
  public func saveDurably(
    _ graph: LoopGraph, completion: @escaping @Sendable (Bool) -> Void
  ) {
    enqueue(graph, durably: true, completion: completion)
  }

  private func enqueue(
    _ graph: LoopGraph, durably: Bool, completion: (@Sendable (Bool) -> Void)?
  ) {
    lock.lock()
    var save = pending[graph.project.path] ?? Save(graph: graph)
    save.graph = graph
    save.isDurable = save.isDurable || durably
    if let completion { save.waiting.append(completion) }
    pending[graph.project.path] = save
    let drainNeeded = !scheduled
    scheduled = true
    lock.unlock()
    if drainNeeded {
      queue.async { [self] in drain() }
    }
    if completion != nil {
      // Someone is waiting: raise the queue above utility until this has run.
      queue.async(qos: .userInitiated, flags: .enforceQoS) {}
    }
  }

  /// The newest snapshot of a project — the one still queued, else the one being written,
  /// else the one that could not be written, else the file. Every reader of the persisted
  /// graph goes through here rather than through the file: a save that has left the actor and
  /// not yet reached the disk is otherwise invisible, and a delete of a *closed* project (no
  /// live store) that read the file to find the loops whose sessions it must end would end
  /// fewer than exist and leave the rest running.
  public func load(path: String) -> LoopGraph? {
    lock.lock()
    let unsaved =
      pending[path]?.graph ?? (writing?.project.path == path ? writing : nil)
      ?? failed[path]?.graph
    lock.unlock()
    if let unsaved { return unsaved }
    return persistence.loadGraph(path: path)
  }

  /// Drops any save still queued for a project, for a caller that is about to delete it.
  ///
  /// The queue exists to let a write land after the actor has moved on, which is exactly
  /// wrong once the graph is being thrown away: a drain that ran after `deleteGraph`
  /// would put the file back, and `load` would keep answering from the queue for a
  /// project that no longer exists. The delete is the one operation that has to reach
  /// into the queue rather than trail it.
  ///
  /// Synced against the drain, not just the pending table: a drain that has already
  /// popped a save still has the write ahead of it — a write made outside the lock, and
  /// one that would land after `deleteGraph` removed the file. Only the drain's
  /// completion makes "nothing queued" true, and the serial queue is where that
  /// ordering lives.
  public func forget(path: String) {
    queue.sync {
      lock.lock()
      let dropped = pending.removeValue(forKey: path)
      failed[path] = nil
      lock.unlock()
      for completion in dropped?.waiting ?? [] { completion(false) }
    }
  }

  /// The project has gone to another machine: what could not be saved here is out of date.
  func dropFailed(path: String) {
    lock.withLock { failed[path] = nil }
  }

  /// Returns once everything queued so far is on disk. What failed before gets one more try.
  public func flush() {
    queue.sync {
      queueFailed()
      drain()
    }
  }

  private func queueFailed() {
    let paths = lock.withLock { Array(failed.keys) }
    let rights = paths.map(right)
    lock.withLock {
      for (path, right) in zip(paths, rights) {
        if right == .gone { failed[path] = nil }
        if right == .mine, pending[path] == nil { pending[path] = failed[path] }
      }
    }
  }

  /// With the lock held.
  private func scheduleRepeat() {
    guard !failed.isEmpty else {
      pause = pauses.lowerBound
      return
    }
    guard !repeatIsScheduled else { return }
    repeatIsScheduled = true
    queue.asyncAfter(deadline: .now() + pause.timeInterval) { [weak self] in
      self?.repeatFailed()
    }
  }

  private func repeatFailed() {
    lock.withLock {
      repeatIsScheduled = false
      pause = min(pause * 2, pauses.upperBound)
    }
    queueFailed()
    drain()
  }

  private func drain() {
    while true {
      lock.lock()
      guard let (path, save) = pending.first else {
        scheduled = false
        scheduleRepeat()
        lock.unlock()
        return
      }
      pending.removeValue(forKey: path)
      writing = save.graph
      lock.unlock()
      let saved = write(save.graph, save.isDurable)
      let isKept = !saved && right(path) != .gone
      lock.lock()
      writing = nil
      let hadFailed = failed[path] != nil
      failed[path] = isKept ? Save(graph: save.graph, isDurable: save.isDurable) : nil
      lock.unlock()
      if saved == hadFailed { report(saved ? "graph-save-recovered" : "graph-save-failed") }
      for completion in save.waiting { completion(saved) }
    }
  }
}
