import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import os

/// What each worktree took on disk when it was last measured. Measuring reads every file of
/// it, which slows whatever else needs the disk, so sizes are kept between starts of the app
/// and only a worktree that changed is measured while the person works.
final class WorktreeSizes: Sendable {
  struct Kept: Codable, Equatable, Sendable {
    /// Nil when the size could not be read; it is not tried again before it is old.
    var bytes: Int64?
    var measuredAt: Date
  }

  enum Need: Sendable {
    case changed
    case old
  }

  /// Counted, as two times can be equal and the clock can be set back. The time is only for what
  /// another window measured.
  private struct Change: Sendable {
    var number: Int
    var at: Date
  }

  static let age: TimeInterval = 7 * 24 * 60 * 60

  private let folder: URL?
  private let isIdle: @Sendable () async -> Bool
  private let now: @Sendable () -> Date
  private let memory = OSAllocatedUnfairLock(initialState: [String: Kept]())
  private let changes = OSAllocatedUnfairLock(initialState: [String: Change]())

  /// `isIdle` waits until nobody needs the machine; false means not to measure at all.
  init(
    folder: URL? = nil, isIdle: @escaping @Sendable () async -> Bool = { false },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.folder = folder
    self.isIdle = isIdle
    self.now = now
  }

  /// The same folder on two hosts is two worktrees.
  static func key(_ worktreePath: String, on location: RemoteProjectLocation?) -> String {
    guard var location else { return worktreePath }
    location.remotePath = worktreePath
    return location.projectPath
  }

  func total(_ keys: [String]) -> Int64 {
    let kept = read()
    return keys.reduce(0) { $0 + (kept[$1]?.bytes ?? 0) }
  }

  /// Stays until it is measured, also when the pass that should have done it is ended.
  func markChanged(_ keys: Set<String>) {
    let at = now()
    changes.withLock { changes in
      for key in keys { changes[key] = Change(number: (changes[key]?.number ?? 0) + 1, at: at) }
    }
  }

  private func settle(_ number: Int?, of key: String, begun: Date) {
    changes.withLock { changes in
      guard let change = changes[key] else { return }
      changes[key] = change.number == number ? nil : Change(number: change.number, at: begun)
    }
  }

  /// `begun` and not the end counts, so a change during the measurement is not lost.
  func keep(_ bytes: Int64?, for key: String, begun: Date) {
    write { kept in
      kept[key] = Kept(bytes: bytes ?? kept[key]?.bytes, measuredAt: begun)
      kept = kept.filter { begun.timeIntervalSince($0.value.measuredAt) < 10 * Self.age }
    }
  }

  /// Measures one after another what `need` names. Another window of the app may be at it too:
  /// this waits for its turn and then looks again whether there is still something to do.
  func measure(
    _ keys: [String], _ need: Need, by size: @Sendable (_ key: String) async -> Int64?
  ) async {
    for key in keys where needs(key, need) {
      if need == .old, await !isIdle() { return }
      guard let turn = await turn() else { return }
      defer { turn.end() }
      guard needs(key, need) else { continue }
      let number = changes.withLock { $0[key]?.number }
      let begun = now()
      let bytes = await size(key)
      guard !Task.isCancelled else { return }
      keep(bytes, for: key, begun: begun)
      settle(number, of: key, begun: begun)
    }
  }

  private func needs(_ key: String, _ need: Need) -> Bool {
    let measuredAt = read()[key]?.measuredAt ?? .distantPast
    switch need {
    case .changed: return changes.withLock { $0[key] }.map { measuredAt <= $0.at } ?? false
    case .old: return now().timeIntervalSince(measuredAt) > Self.age
    }
  }

  private struct Turn {
    var descriptor: Int32?
    func end() { if let descriptor { close(descriptor) } }
  }

  private func turn() async -> Turn? {
    guard let folder else { return Task.isCancelled ? nil : Turn() }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let descriptor = open(
      folder.appendingPathComponent("worktree-sizes.turn").path, O_CREAT | O_RDWR | O_CLOEXEC,
      0o600)
    guard descriptor >= 0 else { return nil }
    while !Task.isCancelled {
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return Turn(descriptor: descriptor) }
      try? await Task.sleep(for: .seconds(1))
    }
    close(descriptor)
    return nil
  }

  private var file: URL? { folder?.appendingPathComponent("worktree-sizes.json") }

  private func read() -> [String: Kept] {
    guard let file else { return memory.withLock { $0 } }
    return (try? JSONDecoder().decode([String: Kept].self, from: Data(contentsOf: file))) ?? [:]
  }

  private func write(_ change: @Sendable (inout [String: Kept]) -> Void) {
    guard let folder, let file else { return memory.withLock { change(&$0) } }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let descriptor = open(
      folder.appendingPathComponent("worktree-sizes.lock").path, O_CREAT | O_RDWR | O_CLOEXEC,
      0o600)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { return }
    var kept = read()
    change(&kept)
    try? JSONEncoder().encode(kept).write(to: file, options: .atomic)
  }
}

/// What git last said about each folder's worktrees, while the app runs. Only for the counts:
/// whatever removes a worktree asks git again.
final class WorktreeFacts: Sendable {
  private let folders = OSAllocatedUnfairLock(initialState: [String: [String: WorktreeGitFacts]]())

  func kept(for projectPath: String) -> [String: WorktreeGitFacts] {
    folders.withLock { $0[projectPath] ?? [:] }
  }

  func keep(_ inspections: [WorktreeInspection], for projectPath: String) {
    let facts = Dictionary(
      inspections.map { ($0.ref.worktreePath, $0.facts) }, uniquingKeysWith: { first, _ in first })
    folders.withLock { $0[projectPath] = facts }
  }

  func forget(_ worktreePaths: Set<String>, of projectPath: String) {
    folders.withLock { folders in
      for path in worktreePaths { folders[projectPath]?[path] = nil }
    }
  }
}

extension WorktreeFacts: DependencyKey {
  static let liveValue = WorktreeFacts()
  static var testValue: WorktreeFacts { WorktreeFacts() }
}

extension WorktreeSizes: DependencyKey {
  /// In the caches, not in a workspace's own folder: workspaces share worktrees.
  static let liveValue = WorktreeSizes(
    folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appendingPathComponent("dev.graphcode.app", isDirectory: true),
    isIdle: {
      while !Task.isCancelled {
        if isMachineIdle { return true }
        try? await Task.sleep(for: .seconds(60))
      }
      return false
    })

  static var testValue: WorktreeSizes { WorktreeSizes() }

  private static var isMachineIdle: Bool {
    guard let anyInput = CGEventType(rawValue: ~0) else { return false }
    let sinceInput = CGEventSource.secondsSinceLastEventType(
      .combinedSessionState, eventType: anyInput)
    var load = [Double](repeating: 0, count: 1)
    guard getloadavg(&load, 1) == 1 else { return false }
    return sinceInput > 300 && load[0] < Double(ProcessInfo.processInfo.activeProcessorCount) / 2
  }
}

extension DependencyValues {
  var worktreeFacts: WorktreeFacts {
    get { self[WorktreeFacts.self] }
    set { self[WorktreeFacts.self] = newValue }
  }

  var worktreeSizes: WorktreeSizes {
    get { self[WorktreeSizes.self] }
    set { self[WorktreeSizes.self] = newValue }
  }
}
