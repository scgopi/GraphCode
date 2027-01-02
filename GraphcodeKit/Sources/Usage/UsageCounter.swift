import Foundation

/// How many loops one workspace has created per backend, in its `usage-counts.json`.
///
/// The totals only grow and only the workspace's daemon writes them. The app remembers how
/// much of each total it has reported, so the two never write the same file.
public struct UsageCounts: Codable, Equatable, Sendable {
  /// When this file was started. A total is comparable only with one from the same file.
  public var since: Date
  /// Keyed by `CLISessionBackendKind.rawValue`, so an older app still reads a newer daemon's.
  public var created: [String: Int]

  public init(since: Date = Date(), created: [String: Int] = [:]) {
    self.since = since
    self.created = created
  }

  public static func url(in directory: URL) -> URL {
    directory.appendingPathComponent("usage-counts.json")
  }

  public static func load(from directory: URL) -> UsageCounts? {
    (try? Data(contentsOf: url(in: directory)))
      .flatMap { try? JSONDecoder().decode(UsageCounts.self, from: $0) }
  }

  public static func clear(in directory: URL) {
    try? FileManager.default.removeItem(at: url(in: directory))
  }

  func save(to directory: URL) throws {
    try JSONEncoder().encode(self).write(to: Self.url(in: directory), options: .atomic)
  }
}

/// Counts new loops for `graphcoded`. It is told the backend and nothing else about a loop.
public final class UsageCounter: Sendable {
  private let directory: URL
  private let isAllowed: @Sendable () -> Bool
  /// Off the graph's actor, which must not wait for a disk.
  private let queue = DispatchQueue(label: "dev.graphcode.usage-counts", qos: .utility)

  public init(
    directory: URL,
    isAllowed: @escaping @Sendable () -> Bool = {
      UsageBlock.current == nil && UsageConsent.load()?.allowsCounts == true
    }
  ) {
    self.directory = directory
    self.isAllowed = isAllowed
  }

  public func created(_ backends: [CLISessionBackendKind]) {
    queue.async { [self] in
      guard isAllowed() else { return }
      var counts = UsageCounts.load(from: directory) ?? UsageCounts()
      for backend in backends { counts.created[backend.rawValue, default: 0] += 1 }
      try? counts.save(to: directory)
    }
  }

  public func flush() { queue.sync {} }
}
