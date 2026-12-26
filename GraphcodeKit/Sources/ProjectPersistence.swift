import Foundation
import MailroomKit

/// Reads/writes the on-disk state Phase 4 adds: one JSON file per project's `LoopGraph`
/// plus small recents and open-projects indexes, all under `~/.graphcode` (see
/// `SupportDirectory`) — never inside the project folder itself, so opening a folder in
/// graphcode never touches that folder's own contents (confirmed with the user before
/// building this; see docs/07-roadmap.md#phase-4--projects).
///
/// A plain `Sendable` struct, not an actor: these are small local JSON files and every
/// call site (`ProjectRegistry`) is already actor-isolated, so there's nothing here
/// that needs its own isolation.
public struct ProjectPersistence: Sendable {
  private let projectsDirectory: URL
  private let recentProjectsFile: URL
  private let openProjectsFile: URL
  private let platformPaths: any PlatformPaths

  public init(baseDirectory: URL) {
    self.init(baseDirectory: baseDirectory, platformPaths: CurrentPlatformPaths.value)
  }

  public init(baseDirectory: URL, platformPaths: any PlatformPaths) {
    projectsDirectory = baseDirectory.appendingPathComponent("projects", isDirectory: true)
    recentProjectsFile = baseDirectory.appendingPathComponent("recent-projects.json")
    openProjectsFile = baseDirectory.appendingPathComponent("open-projects.json")
    self.platformPaths = platformPaths
    try? FileManager.default.createDirectory(
      at: projectsDirectory, withIntermediateDirectories: true)
  }

  // MARK: - Abandoned atomic-write temp files

  /// The temp name Foundation's `.atomic` write mints beside its destination:
  /// `.dat.nosync<pid in uppercase hex>.<6 random characters>`. The write goes
  /// create(O_EXCL) -> write -> commit -> rename-over-destination, so a process killed
  /// before the rename leaves this file behind while the destination still holds the last
  /// completed version. Nothing here ever reads one back as a graph (readers only take
  /// `.json`), and `saveGraph` returns only after the rename, so an unrenamed temp was never
  /// acknowledged and is always discarded rather than recovered: even a complete one is a
  /// write nobody was told landed, and a torn one cannot be told from a complete one.
  /// Returns the owning pid, or nil for any name that is not exactly this pattern.
  static func atomicWriteTempFileOwner(_ name: String) -> Int32? {
    let prefix = ".dat.nosync"
    guard name.hasPrefix(prefix) else { return nil }
    let parts = name.dropFirst(prefix.count).split(
      separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, parts[0].count <= 8,
      parts[0].allSatisfy({ $0.isASCII && ($0.isNumber || ("A"..."F").contains($0)) }),
      parts[1].count == 6, parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
      let raw = UInt32(parts[0], radix: 16)
    else { return nil }
    return Int32(bitPattern: raw)
  }

  /// Removes temp files abandoned by a writer that died mid-write. A file goes only when its
  /// name matches the Windows temp pattern (uppercase-hex pid), it is a regular file, and
  /// its owning pid is *definitively* dead. No age floor: the pid in the name is the
  /// process that created the file, and a dead process has no writer, so a fresh leftover
  /// from a just-killed daemon is removed at the next start. A live or unknown owner
  /// (access denied, query failure, reused pid) keeps its file however old: deleting a
  /// live writer's temp would make its rename fail silently. A reused pid therefore pins
  /// a stale file; that conservative ambiguity is left alone. The scan is synchronous and
  /// unbounded; `projects/` holds one json per project plus a few temps.
  /// Returns the names removed.
  @discardableResult
  public func sweepAbandonedTempFiles(
    liveness: ((Int32) -> ProcessLiveness)? = nil
  ) -> [String] {
    let liveness = liveness ?? { WorkspaceLock.liveness(of: $0) }
    let fileManager = FileManager.default
    var removed: [String] = []
    for name in (try? fileManager.contentsOfDirectory(atPath: projectsDirectory.path)) ?? [] {
      guard let pid = Self.atomicWriteTempFileOwner(name) else { continue }
      let url = projectsDirectory.appendingPathComponent(name)
      guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
        attributes[.type] as? FileAttributeType == .typeRegular
      else { continue }
      guard liveness(pid) == .dead else { continue }
      if (try? fileManager.removeItem(at: url)) != nil { removed.append(name) }
    }
    return removed
  }

  // MARK: - Per-project graph

  public func loadGraph(path: String) -> LoopGraph? {
    let currentURL = fileURL(forProjectPath: path)
    if let graph = decodeGraph(at: currentURL, projectPath: path) {
      return graph
    }

    // Before v1 keys, macOS used the path itself as the filename. Keep this fallback
    // one-way: a successful read immediately moves the bytes to the safe filename so
    // future launches no longer depend on the legacy spelling.
    let legacyURL = legacyFileURL(forProjectPath: path)
    guard let legacyData = try? Data(contentsOf: legacyURL),
      let legacyGraph = try? JSONDecoder().decode(LoopGraph.self, from: legacyData),
      pathsMatch(legacyGraph.project.path, path)
    else { return nil }
    if (try? legacyData.write(to: currentURL, options: .atomic)) != nil {
      try? FileManager.default.removeItem(at: legacyURL)
      migrateLegacyMailroom(forProjectPath: path)
    }
    return decodeGraph(data: legacyData, projectPath: path)
  }

  private func decodeGraph(at url: URL, projectPath: String) -> LoopGraph? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let graph = decodeGraph(data: data, projectPath: projectPath)
    if let graph, graph.savedMail == nil { Self.keepUnreadableMail(data, at: url) }
    return graph
  }

  private struct MailProbe: Decodable { let savedMail: SavedMail? }

  /// `LoopGraph` loads without mail it cannot read, and the next save writes the file
  /// without it. The copy is named for its contents: a file read twice is kept once.
  private static func keepUnreadableMail(_ data: Data, at url: URL) {
    guard data.range(of: Data(#""savedMail""#.utf8)) != nil else { return }
    do {
      _ = try JSONDecoder().decode(MailProbe.self, from: data)
    } catch {
      let copy = url.deletingLastPathComponent().appendingPathComponent(
        "\(url.lastPathComponent)\(damagedInfix)\(GraphcodeSHA256.hex(data).prefix(12))")
      guard !FileManager.default.fileExists(atPath: copy.path) else { return }
      let kept = (try? DurableFile.replace(copy, with: data)) != nil
      DaemonLog.shared.record(
        "saved-mail-unreadable",
        [
          ("file", url.lastPathComponent),
          ("kept", kept ? copy.lastPathComponent : "could not be copied"),
          ("reason", "\(error)"),
        ])
    }
  }

  private static let damagedInfix = ".damaged-"

  private func decodeGraph(data: Data, projectPath: String) -> LoopGraph? {
    guard var graph = try? JSONDecoder().decode(LoopGraph.self, from: data) else { return nil }
    for index in graph.nodes.indices {
      graph.nodes[index].presence = nil
      graph.nodes[index].activity = nil
    }
    // The room's own file wins over one still inline in the graph file — a graph saved
    // before the split carries its posts inline, and decodes exactly as it always did.
    let currentRoom = mailroomURL(forProjectPath: projectPath)
    let legacyRoom = legacyMailroomURL(forProjectPath: projectPath)
    if let room = (try? Data(contentsOf: currentRoom)) ?? (try? Data(contentsOf: legacyRoom)),
      let posts = try? JSONDecoder().decode([MailroomPost].self, from: room)
    {
      graph.mailroom = posts
    }
    return graph
  }

  /// Two files: the graph without its room, rewritten on every change, and the room on
  /// its own, rewritten only when the room changed. The room was 84% of the graph file
  /// (271 KB of 323 KB on the graph that filed #307) and changes only when a post lands,
  /// while the graph changes on every memo, state tick and cursor move — the same
  /// argument #293 made for the wire, applied to the file.
  ///
  /// Returns whether both files hold what the graph says. `durably` also waits for them to
  /// reach the disk, which an ordinary save does not.
  @discardableResult
  public func saveGraph(_ graph: LoopGraph, durably: Bool = false) -> Bool {
    var slim = graph
    slim.mailroom = []
    slim.strictReasons = nil
    guard let data = try? JSONEncoder().encode(slim) else { return false }
    do {
      try Self.write(data, to: fileURL(forProjectPath: graph.project.path), durably: durably)
    } catch {
      return false
    }
    removeLegacyGraphIfMatching(path: graph.project.path)
    let roomURL = mailroomURL(forProjectPath: graph.project.path)
    let digest = MailroomDigest(of: graph.mailroom)
    guard
      !Self.roomDigests.matches(digest, for: roomURL.path)
        || !FileManager.default.fileExists(atPath: roomURL.path)
    else { return !durably || Self.syncWritten(roomURL) }
    if graph.mailroom.isEmpty {
      do {
        try FileManager.default.removeItem(at: roomURL)
      } catch  where !FileManager.default.fileExists(atPath: roomURL.path) {
        Self.roomDigests.set(digest, for: roomURL.path)
      } catch {
        return false
      }
    } else if let room = try? JSONEncoder().encode(graph.mailroom) {
      do {
        try Self.write(room, to: roomURL, durably: durably)
      } catch {
        return false
      }
    } else {
      return false
    }
    Self.roomDigests.set(digest, for: roomURL.path)
    try? FileManager.default.removeItem(at: legacyMailroomURL(forProjectPath: graph.project.path))
    return true
  }

  private static func write(_ data: Data, to url: URL, durably: Bool) throws {
    // Durable or not: this much outlives the process, and the flush takes milliseconds in
    // which a crash would have a message typed again.
    try data.write(to: url, options: .atomic)
    if durably { try DurableFile.replace(url, with: data) }
  }

  /// The room did not change, but the save that wrote it may not have been a durable one.
  private static func syncWritten(_ url: URL) -> Bool {
    do {
      try DurableFile.sync(url)
      try DurableFile.syncDirectory(url.deletingLastPathComponent())
      return true
    } catch {
      return false
    }
  }

  /// What the room last written for each project looked like, so an unchanged room is
  /// not rewritten. Process-wide because this type is a value: every copy writes the
  /// same files. A miss (first save after launch) writes once and is then remembered.
  ///
  /// Keyed by the room *file*, not the project path: one path is the same project in
  /// every workspace but a different file in each, and sharing an entry across them
  /// would judge a room unchanged against a digest taken from someone else's file and
  /// never write it.
  private static let roomDigests = RoomDigests()

  private final class RoomDigests: @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [String: MailroomDigest] = [:]

    func matches(_ digest: MailroomDigest, for path: String) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return digests[path] == digest
    }

    func set(_ digest: MailroomDigest, for path: String) {
      lock.lock()
      digests[path] = digest
      lock.unlock()
    }

    func forget(_ path: String) {
      lock.lock()
      defer { lock.unlock() }
      digests.removeValue(forKey: path)
    }
  }

  /// Throws away a project's loops for good — the "Delete Loops…" half of the sidebar's
  /// context menu, which is why it's separate from `forgetProject`. Only ever touches
  /// graphcode's own file under `~/.graphcode`; the project folder itself is never
  /// written to, deleted from, or otherwise modified.
  public func deleteGraph(path: String) {
    try? FileManager.default.removeItem(at: fileURL(forProjectPath: path))
    try? FileManager.default.removeItem(at: mailroomURL(forProjectPath: path))
    try? FileManager.default.removeItem(at: legacyFileURL(forProjectPath: path))
    try? FileManager.default.removeItem(at: legacyMailroomURL(forProjectPath: path))
    let graphFile = fileURL(forProjectPath: path).lastPathComponent
    for name in (try? FileManager.default.contentsOfDirectory(atPath: projectsDirectory.path)) ?? []
    where name.hasPrefix(graphFile + Self.damagedInfix) {
      try? FileManager.default.removeItem(at: projectsDirectory.appendingPathComponent(name))
    }
    // The digest cache is keyed by path and outlives the file. Left behind, a project
    // re-created at the same path whose room happens to match the deleted one would be
    // judged unchanged and never written.
    Self.roomDigests.forget(mailroomURL(forProjectPath: path).path)
  }

  func graphSavedAt(path: String) -> Date? {
    let file = fileURL(forProjectPath: path).path
    return (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
  }

  /// Filenames are versioned hashes of the canonical project path. A path-derived filename
  /// must be deterministic across launches, but Windows also rejects `:`, `\`, and several
  /// other characters that occur in perfectly valid project paths. Hashing keeps names
  /// short, safe, and collision-resistant without leaking a path into a directory listing.
  private func fileURL(forProjectPath path: String) -> URL {
    let key = platformPaths.persistenceKey(forProjectPath: path)
    return projectsDirectory.appendingPathComponent("\(key).json")
  }

  private func legacyFileURL(forProjectPath path: String) -> URL {
    let safeName = path.replacingOccurrences(of: "/", with: "_")
    return projectsDirectory.appendingPathComponent("\(safeName).json")
  }

  /// The room beside its graph: `<name>.mailroom.json`.
  private func mailroomURL(forProjectPath path: String) -> URL {
    let key = platformPaths.persistenceKey(forProjectPath: path)
    return projectsDirectory.appendingPathComponent("\(key)\(Self.roomFileSuffix)")
  }

  private func legacyMailroomURL(forProjectPath path: String) -> URL {
    let safeName = path.replacingOccurrences(of: "/", with: "_")
    return projectsDirectory.appendingPathComponent("\(safeName)\(Self.roomFileSuffix)")
  }

  /// Every suffix this type writes into `projects/` *beside* a graph rather than as one.
  ///
  /// `projects/` held nothing but graphs until #307 moved the room out of the graph file,
  /// so readers scanning it — `OrphanedSessionReaper`, `Workspace.contents` — took every
  /// `.json` in it for a graph. That assumption is now false, and it failed loudly in the
  /// worst place: `reap` treats an undecodable file as state it cannot account for and
  /// aborts, so a room file disabled the tool people reach for when they are out of PTYs.
  ///
  /// **Adding a sidecar means adding its suffix here**, in the same type that mints the
  /// name, so a reader never has to be taught about it separately. Anything not listed
  /// still fails closed, which is the safe direction but also a silently broken `reap`.
  static let roomFileSuffix = ".mailroom.json"
  static let sidecarFileSuffixes = [roomFileSuffix]

  /// Whether a file in `projects/` is a sidecar rather than a graph. Answered from the
  /// name alone and deliberately not from the contents: a *corrupt* sidecar is still a
  /// sidecar, and it never owned a session, so it must not be mistaken for a damaged
  /// graph and stop a reap.
  public static func isSidecarFileName(_ name: String) -> Bool {
    sidecarFileSuffixes.contains { name.hasSuffix($0) }
  }

  private func removeLegacyGraphIfMatching(path: String) {
    let legacyURL = legacyFileURL(forProjectPath: path)
    guard let data = try? Data(contentsOf: legacyURL),
      let graph = try? JSONDecoder().decode(LoopGraph.self, from: data),
      pathsMatch(graph.project.path, path)
    else { return }
    try? FileManager.default.removeItem(at: legacyURL)
    migrateLegacyMailroom(forProjectPath: path)
  }

  private func migrateLegacyMailroom(forProjectPath path: String) {
    let legacyURL = legacyMailroomURL(forProjectPath: path)
    let currentURL = mailroomURL(forProjectPath: path)
    guard !FileManager.default.fileExists(atPath: currentURL.path),
      let data = try? Data(contentsOf: legacyURL),
      (try? data.write(to: currentURL, options: .atomic)) != nil
    else { return }
    try? FileManager.default.removeItem(at: legacyURL)
  }

  private func pathsMatch(_ storedPath: String, _ requestedPath: String) -> Bool {
    if storedPath == requestedPath { return true }
    guard let storedCanonical = try? platformPaths.canonicalProjectPath(storedPath),
      let requestedCanonical = try? platformPaths.canonicalProjectPath(requestedPath)
    else { return false }
    return storedCanonical == requestedCanonical
  }

  // MARK: - Recent projects

  public func loadRecentProjects() -> [ProjectRef] {
    guard let data = try? Data(contentsOf: recentProjectsFile) else { return [] }
    let projects = (try? JSONDecoder().decode([ProjectRef].self, from: data)) ?? []
    return projects.sorted { $0.lastOpenedAt > $1.lastOpenedAt }
  }

  public func recordOpened(_ project: ProjectRef) {
    var projects = loadRecentProjects().filter { $0.path != project.path }
    projects.append(project)
    saveRecentProjects(projects)
  }

  /// Drops a project from the recents index — "Remove from Graphcode". Its saved graph
  /// stays on disk, so re-opening the same folder brings the loops back; wiping those is
  /// `deleteGraph(path:)`, a deliberately separate and separately-confirmed action.
  public func forgetProject(path: String) {
    saveRecentProjects(loadRecentProjects().filter { $0.path != path })
  }

  private func saveRecentProjects(_ projects: [ProjectRef]) {
    guard let data = try? JSONEncoder().encode(projects) else { return }
    try? data.write(to: recentProjectsFile, options: .atomic)
  }

  // MARK: - Open projects

  /// Which projects the sidebar was showing, as distinct from which have ever been
  /// opened. Keeping these separate is what lets "Close" and "Remove from Graphcode" mean
  /// different things: closing a project drops it from here but leaves it in recents, so
  /// it stays one click away under Add Folder.
  public func loadOpenProjects() -> [String] {
    guard let data = try? Data(contentsOf: openProjectsFile) else { return [] }
    return (try? JSONDecoder().decode([String].self, from: data)) ?? []
  }

  public func saveOpenProjects(_ paths: [String]) {
    guard let data = try? JSONEncoder().encode(paths) else { return }
    try? data.write(to: openProjectsFile, options: .atomic)
  }
}
