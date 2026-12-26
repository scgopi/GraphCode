import Foundation

/// What a host is told of each project it gets, before it owns it:
/// `<support directory>/handover/<hash of the path>.arrival`.
///
/// It counts from the moment the ownership record names the host, so the host can work on the
/// project under both its names even when its Mac goes away right then.
struct HandoverArrivals: Sendable {
  enum Stage: String, Codable, Sendable {
    /// The Mac may still hold messages that are older than the ones the loops send here.
    case waiting
    case delivered
    /// Everything older has reached the project.
    case settled
  }

  struct Arrival: Codable, Equatable, Sendable {
    var version = 1
    var project: String
    var macName: String
    var stage = Stage.waiting

    var names: ProjectNames { ProjectNames([.init(macName: macName, hostName: project)]) }
  }

  /// How long a host waits for its Mac before new messages may pass older ones.
  static let longestWait: TimeInterval = 60
  /// After that new messages no longer wait for older ones that cannot be applied.
  static let longestSettling: TimeInterval = 300

  private static let suffix = ".arrival"
  private let supportDirectory: URL
  private let directory: URL

  init(supportDirectory: URL) {
    self.supportDirectory = supportDirectory
    directory = supportDirectory.appendingPathComponent("handover", isDirectory: true)
  }

  private func url(for project: String) -> URL {
    directory.appendingPathComponent(GraphcodeSHA256.hex(Data(project.utf8)) + Self.suffix)
  }

  func expect(_ project: String, macName: String) throws {
    let pair = try DelegatedProject(macName: macName, hostName: project)
    try save(Arrival(project: project, macName: pair.macName))
  }

  func reach(_ stage: Stage, for project: String) throws {
    guard var arrival = load(project), arrival.stage != stage, arrival.stage != .settled
    else { return }
    arrival.stage = stage
    try save(arrival)
  }

  func forget(_ project: String) throws {
    let url = url(for: project)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.removeItem(at: url)
    try DurableFile.syncDirectory(directory)
  }

  /// Nil unless this host owns the project.
  func owned(_ project: String) -> Arrival? {
    guard let arrival = load(project), record(of: project)?.owner == .host else { return nil }
    return arrival
  }

  func owned(macName: String) -> Arrival? {
    all(macName: macName).first { record(of: $0.project)?.owner == .host }
  }

  /// Whoever owns them.
  func all(macName: String) -> [Arrival] {
    guard RemoteProjectLocation.parse(projectPath: macName) != nil else { return [] }
    let name = ProjectRegistry.canonicalize(macName)
    return all().filter { ProjectRegistry.canonicalize($0.macName) == name }
  }

  func allOwned() -> [Arrival] { all().filter { record(of: $0.project)?.owner == .host } }

  private func all() -> [Arrival] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.sorted().filter { $0.hasSuffix(Self.suffix) }
      .compactMap { read(directory.appendingPathComponent($0)) }
  }

  /// Counts from when the ownership record was written, so a restart does not begin again. A
  /// clock that was set back ends the wait.
  func hasWaitedLongEnough(_ project: String, now: Date = Date()) -> Bool {
    guard let real = ProjectOwnership.realPath(project) else { return true }
    let file = ProjectOwnership.directory(in: supportDirectory)
      .appendingPathComponent(ProjectOwnership.fileName(forRealPath: real))
    guard
      let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[
        .modificationDate] as? Date
    else { return true }
    return !(0..<Self.longestWait).contains(now.timeIntervalSince(written))
  }

  private func record(of project: String) -> ProjectOwnership? {
    try? ProjectOwnership.read(path: project, in: supportDirectory)
  }

  func load(_ project: String) -> Arrival? {
    guard let arrival = read(url(for: project)), arrival.project == project else { return nil }
    return arrival
  }

  private func read(_ url: URL) -> Arrival? {
    (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Arrival.self, from: $0) }
  }

  private func save(_ arrival: Arrival) throws {
    try DurableFile.createDirectory(directory)
    try DurableFile.replace(url(for: arrival.project), with: JSONEncoder().encode(arrival))
  }
}
