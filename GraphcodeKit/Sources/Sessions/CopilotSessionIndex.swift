import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Which Copilot session folder belongs to which session name, without reading every
/// folder on every lookup (issue #1138).
///
/// Everything here runs on one serial queue, in short batches, so a lookup made during the
/// first build waits for a batch and never for the build, and no caller's cancellation can
/// reach the work the others are waiting on.
final class CopilotSessionIndex: @unchecked Sendable {
  enum Lookup: Equatable, Sendable {
    case found(URL)
    case absent
    /// Folders are still being read, so nothing is known yet. Never "no such session".
    case notReady
  }

  struct Stamp: Equatable, Sendable {
    var modified: Int64
    var size: Int64
    var inode: UInt64
  }

  struct Files: Sendable {
    var list: @Sendable (URL) -> [String]?
    var stamp: @Sendable (String) -> Stamp?
    var read: @Sendable (String) -> String?
  }

  struct Pace: Sendable {
    var batch: Duration = .milliseconds(50)
    /// A rename inside a folder already read changes nothing on the root, so names are
    /// checked again this often.
    var recheck: Duration = .seconds(60)
    /// Test seam: how the next batch gets run.
    var next: @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }
  }

  private struct Folder {
    var stamp: Stamp?
    var name: String?
  }

  private struct Unread {
    var id: String
    var modified: Int64
  }

  private struct Waiter {
    var name: String
    /// Folders were read before it asked, so they are checked again before it hears "absent".
    var needsCheck: Bool
    var answer: CheckedContinuation<URL?, Never>
  }

  private let root: URL
  private let files: Files
  private let pace: Pace
  private let queue = DispatchQueue(label: "graphcode.copilot-session-index")

  private var listedRoot: Stamp?
  private var folders: [String: Folder] = [:]
  private var idsByKey: [String: Set<String>] = [:]
  /// Folders with no name yet, and when each was last modified. A folder leaves once it is
  /// an hour old: about one in ten never gets a name, and `recheck` still covers those.
  private var awaitingName: [String: Int64] = [:]
  /// Oldest first, so the newest is the cheap one to take.
  private var unread: [Unread] = []
  private var lastCheck = ContinuousClock.now
  private var batchIsQueued = false
  private var waiters: [Waiter] = []

  init(root: URL, files: Files = .disk, pace: Pace = Pace()) {
    self.root = root
    self.files = files
    self.pace = pace
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var indexes: [URL: CopilotSessionIndex] = [:]

  static func shared(for root: URL) -> CopilotSessionIndex {
    lock.withLock {
      if let index = indexes[root] { return index }
      let index = CopilotSessionIndex(root: root)
      indexes[root] = index
      return index
    }
  }

  /// What is known now.
  func lookup(_ name: String) async -> Lookup {
    await withCheckedContinuation { answer in
      queue.async {
        self.refresh(for: name)
        answer.resume(returning: self.current(name))
        self.queueBatch()
      }
    }
  }

  /// Waits until the answer is definite, so `nil` always means there is no such session.
  func settled(_ name: String) async -> URL? {
    await withCheckedContinuation { answer in
      queue.async {
        let needsCheck = !self.folders.isEmpty
        self.refresh(for: name)
        self.waiters.append(Waiter(name: name, needsCheck: needsCheck, answer: answer))
        self.serveWaiters()
        self.queueBatch()
      }
    }
  }

  private func current(_ name: String) -> Lookup {
    if let newest = newestMatch(for: name), !anyUnread(newerThan: newest) {
      return .found(url(newest.id))
    }
    return unread.isEmpty ? .absent : .notReady
  }

  /// An unread folder can be resumed after it was listed, so its date is taken again before
  /// an older one is called the newest.
  private func anyUnread(newerThan match: Unread) -> Bool {
    guard let last = unread.last else { return false }
    if last.modified > match.modified { return true }
    for place in unread.indices {
      unread[place].modified = files.stamp(path(unread[place].id))?.modified ?? .max
    }
    unread.sort { $0.modified < $1.modified }
    return unread[unread.count - 1].modified > match.modified
  }

  private func serveWaiters() {
    var checkedAll = false
    waiters.removeAll { waiter in
      var result = current(waiter.name)
      if result != .notReady, listedRoot == nil {
        listIfChanged()
        result = current(waiter.name)
      }
      if result == .absent, waiter.needsCheck, !checkedAll {
        checkedAll = true
        checkAll()
        result = current(waiter.name)
      }
      switch result {
      case .found(let url): waiter.answer.resume(returning: url)
      case .absent: waiter.answer.resume(returning: nil)
      case .notReady: return false
      }
      return true
    }
  }

  private func newestMatch(for name: String) -> Unread? {
    var newest: Unread?
    for id in Self.keys(for: name).reduce(into: Set(), { $0.formUnion(idsByKey[$1] ?? []) }) {
      // Gone, or one failed `stat`. The next listing tells which, and only it may drop the
      // folder: a launch that missed one would start its conversation over.
      guard let modified = files.stamp(path(id))?.modified else {
        listedRoot = nil
        continue
      }
      check(id)
      guard let recorded = folders[id]?.name,
        CLISessionBackendKind.isCopilotSessionName(recorded, for: name)
      else { continue }
      if newest.map({ modified > $0.modified }) ?? true {
        newest = Unread(id: id, modified: modified)
      }
    }
    return newest
  }

  // MARK: - Keeping up with the disk

  private func refresh(for name: String) {
    listIfChanged()
    let hourAgo = Self.now - 3_600_000_000_000
    for (id, modified) in awaitingName {
      if modified < hourAgo { awaitingName[id] = nil } else { check(id) }
    }
    if ContinuousClock.now - lastCheck >= pace.recheck { checkAll() }
    if !batchIsQueued { readBatch(until: name) }
  }

  private func listIfChanged() {
    guard let stamp = files.stamp(root.path) else {
      listedRoot = nil
      return
    }
    let started = Self.now
    guard stamp != listedRoot, let names = files.list(root) else { return }
    // A folder added within the same clock tick as this listing leaves the root's date
    // alone. Whole seconds mean a filesystem that keeps nothing finer.
    let tick: Int64 = stamp.modified % 1_000_000_000 == 0 ? 2_000_000_000 : 50_000_000
    listedRoot = abs(started - stamp.modified) < tick ? nil : stamp

    let present = Set(names)
    for id in folders.keys.filter({ !present.contains($0) }) { forget(id) }
    unread.removeAll { !present.contains($0.id) }
    let known = Set(unread.map(\.id))
    let added = names.filter { folders[$0] == nil && !known.contains($0) }
    guard !added.isEmpty else { return }
    unread += added.map { Unread(id: $0, modified: files.stamp(path($0))?.modified ?? .max) }
    unread.sort { $0.modified < $1.modified }
  }

  private func queueBatch() {
    guard !batchIsQueued, !unread.isEmpty else { return }
    batchIsQueued = true
    pace.next {
      self.queue.async {
        self.batchIsQueued = false
        self.readBatch()
        self.serveWaiters()
        self.queueBatch()
      }
    }
  }

  private func readBatch(until wanted: String? = nil) {
    let start = ContinuousClock.now
    while let next = unread.popLast() {
      check(next.id)
      if let wanted, let name = folders[next.id]?.name,
        CLISessionBackendKind.isCopilotSessionName(name, for: wanted)
      {
        return
      }
      if ContinuousClock.now - start >= pace.batch { return }
    }
  }

  private func checkAll() {
    for id in Array(folders.keys) { check(id) }
    lastCheck = .now
  }

  // MARK: - One folder

  /// The stamp is taken before the read, so a write in between is seen next time.
  private func check(_ id: String) {
    let workspace = path(id) + "/workspace.yaml"
    let stamp = files.stamp(workspace)
    if let known = folders[id], known.stamp == stamp { return }
    let text = stamp == nil ? nil : files.read(workspace)
    forget(id)
    let name = text.flatMap(CopilotSessionLog.name(inWorkspace:))
    folders[id] = Folder(stamp: text == nil ? nil : stamp, name: name)
    guard let name else {
      awaitingName[id] = files.stamp(path(id))?.modified
      return
    }
    for key in Self.keys(recordedAs: name) { idsByKey[key, default: []].insert(id) }
  }

  private func forget(_ id: String) {
    awaitingName[id] = nil
    guard let name = folders.removeValue(forKey: id)?.name else { return }
    for key in Self.keys(recordedAs: name) {
      idsByKey[key]?.remove(id)
      if idsByKey[key]?.isEmpty == true { idsByKey[key] = nil }
    }
  }

  /// `isCopilotSessionName`'s two forms as dictionary keys. They only narrow the search;
  /// that function still decides.
  private static func keys(recordedAs name: String) -> [String] {
    guard let separator = name.range(of: " · ", options: .backwards) else { return [name] }
    let suffix = name[separator.upperBound...]
    return [name, " · " + suffix, " · " + suffix.dropLast()]
  }

  private static func keys(for sessionName: String) -> [String] {
    [sessionName, " · " + CLISessionBackendKind.copilotNameSuffix(of: sessionName)]
  }

  private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1e9) }

  private func path(_ id: String) -> String { root.path + "/" + id }

  private func url(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
}

extension CopilotSessionIndex.Files {
  static let disk = Self(
    list: { try? FileManager.default.contentsOfDirectory(atPath: $0.path) },
    stamp: { path in
      #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
          let modified = info.st_mtimespec
        #else
          let modified = info.st_mtim
        #endif
        return .init(
          modified: Int64(modified.tv_sec) * 1_000_000_000 + Int64(modified.tv_nsec),
          size: Int64(info.st_size), inode: UInt64(info.st_ino))
      #else
        guard let info = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let modified = (info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return .init(
          modified: Int64(modified * 1e9), size: (info[.size] as? NSNumber)?.int64Value ?? 0,
          inode: (info[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
      #endif
    },
    read: { try? String(contentsOfFile: $0, encoding: .utf8) })
}
