import Foundation

/// What a host is told of each project it gets, before it owns it:
/// `<support directory>/handover/<hash of the path>.arrival`.
///
/// It counts from the moment the ownership record names the host, so the host can work on the
/// project under both its names even when its Mac goes away right then.
struct HandoverArrivals: Sendable {
  struct Arrival: Codable, Equatable, Sendable {
    var version = 1
    var project: String
    var macName: String

    var names: ProjectNames { ProjectNames([.init(macName: macName, hostName: project)]) }
  }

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
    guard RemoteProjectLocation.parse(projectPath: macName) != nil else { return nil }
    let name = ProjectRegistry.canonicalize(macName)
    return allOwned().first { ProjectRegistry.canonicalize($0.macName) == name }
  }

  func allOwned() -> [Arrival] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.sorted().filter { $0.hasSuffix(Self.suffix) }
      .compactMap { read(directory.appendingPathComponent($0)) }
      .filter { record(of: $0.project)?.owner == .host }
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
