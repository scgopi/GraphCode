import Foundation

/// One project a host's own daemon owns.
public struct DelegatedProject: Codable, Equatable, Sendable {
  /// The machine, as `DelegatedProjects.host(of:)` spells it.
  public let host: String
  /// `ssh://…` or `codespace://…`, canonically spelled.
  public let macName: String
  /// The path the host's daemon returned when it first opened the project, and `nil` until
  /// then.
  public internal(set) var hostName: String?

  public init(macName: String, hostName: String? = nil) throws {
    guard let location = RemoteProjectLocation.parse(projectPath: macName),
      RemoteProjectLocation.normalizedPath(location.remotePath) != "/"
    else { throw DelegatedProjects.ListError.invalidMacName(macName) }
    if let hostName, !DelegatedProjects.isValidHostName(hostName) {
      throw DelegatedProjects.ListError.invalidHostName(hostName)
    }
    host = DelegatedProjects.host(of: location)
    self.macName = ProjectRegistry.canonicalize(macName)
    self.hostName = hostName
  }
}

/// The projects handed over to daemons on other machines: `<support directory>/remote-delegated.json`.
///
/// The Mac's daemon is the only process that writes it; the app reads it. It is never
/// guessed at: a file that cannot be read exactly is reported, left as it is, and refuses
/// every change, because rewriting it would forget which machine owns a project.
public struct DelegatedProjects: Sendable {
  public enum ListError: Error, Equatable {
    case damaged(String)
    case invalidMacName(String)
    case invalidHostName(String)
    /// Two of the Mac's names lead to this one project on the host.
    case conflict(String)
    case unknownProject(String)
  }

  private struct File: Codable, Equatable {
    var version: Int
    var projects: [DelegatedProject]
    /// Left out while empty. Its name sorts between the other two, so `framePattern` fits.
    var stayConnected: [String]?
  }

  public static let fileName = "remote-delegated.json"
  private static let version = 1
  /// The one line `change` writes, for `grep`.
  static let framePattern = #"^{"projects":\[.*\],"version":\#(version)}$"#
  private static let writeLock = NSLock()

  public let fileURL: URL

  public init(directory: URL = SupportDirectory.url) {
    fileURL = directory.appendingPathComponent(Self.fileName)
  }

  /// `ssh://user@host:port` or `codespace://name`. The scheme is part of it: a codespace
  /// and an ssh host can share a name.
  public static func host(of location: RemoteProjectLocation) -> String {
    let scheme =
      location.isCodespace ? RemoteProjectLocation.codespaceScheme : RemoteProjectLocation.scheme
    return "\(scheme)://\(location.authority)"
  }

  static func isValidHostName(_ path: String) -> Bool {
    path.utf8.count <= 4096 && path != "/"
      && RemoteProjectLocation.normalizedPath(path) == path
      && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  public func load() throws -> [DelegatedProject] {
    do {
      return try read()
    } catch ListError.damaged(let reason) {
      DaemonLog.shared.record("delegated-list-damaged", [("reason", reason)])
      throw ListError.damaged(reason)
    }
  }

  func read() throws -> [DelegatedProject] { try readFile().projects }

  /// What `location`'s own daemon calls the project when it owns it, or may own it, and `nil`
  /// when this Mac runs it.
  public func nameOnHost(_ location: RemoteProjectLocation) -> String? {
    let macName = ProjectRegistry.canonicalize(location.projectPath)
    guard mayInclude(macName) else { return nil }
    return (try? read().first { $0.macName == macName })?.hostName ?? location.remotePath
  }

  /// Whether another machine owns the project, or may: a list nobody can read says nothing.
  public func mayInclude(_ macName: String) -> Bool {
    guard RemoteProjectLocation.parse(projectPath: macName) != nil else { return false }
    return (try? read().contains { $0.macName == macName }) ?? true
  }

  /// Whether another machine owns the project, or `nil` while the list cannot be read.
  public func isRunByHost(_ macName: String) -> Bool? {
    guard RemoteProjectLocation.parse(projectPath: macName) != nil else { return false }
    let macName = ProjectRegistry.canonicalize(macName)
    return try? read().contains { $0.macName == macName }
  }

  private func readFile() throws -> File {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch CocoaError.fileReadNoSuchFile {
      return File(version: Self.version, projects: [])
    } catch {
      throw ListError.damaged("unreadable")
    }
    guard let file = try? JSONDecoder().decode(File.self, from: data) else {
      throw ListError.damaged("not a delegated project list")
    }
    guard file.version == Self.version else {
      throw ListError.damaged("unknown version \(file.version)")
    }
    var macNames: Set<String> = []
    var hostNames: Set<[String]> = []
    for project in file.projects {
      guard let valid = try? DelegatedProject(macName: project.macName, hostName: project.hostName),
        valid == project, macNames.insert(project.macName).inserted,
        project.hostName.map({ hostNames.insert([project.host, $0]).inserted }) ?? true
      else { throw ListError.damaged("an entry is not valid") }
    }
    for host in file.stayConnected ?? [] {
      guard Self.location(ofHost: host).map(Self.host(of:)) == host else {
        throw ListError.damaged("a host is not valid")
      }
    }
    return file
  }

  /// The machines whose own daemon runs: those with a project in the list, and those that
  /// stay connected without one.
  func hosts() throws -> Set<String> {
    let file = try readFile()
    return Set(file.projects.map(\.host)).union(file.stayConnected ?? [])
  }

  /// Any path will do: a connection goes by the machine alone.
  static func location(ofHost host: String) -> RemoteProjectLocation? {
    RemoteProjectLocation.parse(projectPath: host + "/")
  }

  /// Keeps `location`'s machine connected while it owns no project, for as long as its
  /// daemon runs: during a handover, and after the last project went back.
  public func setStaysConnected(_ stays: Bool, _ location: RemoteProjectLocation) throws {
    let host = Self.host(of: location)
    try changeFile { file in
      var hosts = (file.stayConnected ?? []).filter { $0 != host }
      if stays { hosts.append(host) }
      file.stayConnected = hosts.isEmpty ? nil : hosts
    }
  }

  public func add(macName: String) throws {
    let project = try DelegatedProject(macName: macName)
    try change { projects in
      guard !projects.contains(where: { $0.macName == project.macName }) else { return }
      projects.append(project)
    }
  }

  public func recordHostName(_ hostName: String, forMacName macName: String) throws {
    guard Self.isValidHostName(hostName) else { throw ListError.invalidHostName(hostName) }
    let macName = ProjectRegistry.canonicalize(macName)
    try change { projects in
      guard let index = projects.firstIndex(where: { $0.macName == macName }) else {
        throw ListError.unknownProject(macName)
      }
      let host = projects[index].host
      guard
        !projects.contains(where: {
          $0.host == host && $0.hostName == hostName && $0.macName != macName
        })
      else { throw ListError.conflict(hostName) }
      projects[index].hostName = hostName
    }
  }

  public func remove(macName: String) throws {
    let macName = ProjectRegistry.canonicalize(macName)
    try change { projects in projects.removeAll { $0.macName == macName } }
  }

  /// The names both sides of `host` have learned so far.
  public func names(onHost host: String) throws -> ProjectNames {
    ProjectNames(
      try load().filter { $0.host == host }.compactMap { project in
        project.hostName.map { .init(macName: project.macName, hostName: $0) }
      })
  }

  /// Whether `graphcoded.sock` on this machine belongs to that machine's own daemon.
  ///
  /// Not behind the ramp: a project already handed over stays with its host when the ramp
  /// goes off. A list that cannot be read answers yes for every machine, since taking the
  /// socket from a daemon that owns it is the one mistake this exists to prevent.
  public func hostOwnsSocket(_ location: RemoteProjectLocation) -> Bool {
    guard (try? load()) != nil, let hosts = try? hosts() else { return true }
    return hosts.contains(Self.host(of: location))
  }

  /// Whether that machine is one of `hosts`, or `nil` when the list cannot be read.
  /// Cheap and silent, for asking again and again.
  func lists(_ location: RemoteProjectLocation) -> Bool? {
    (try? hosts())?.contains(Self.host(of: location))
  }

  private func change(_ edit: (inout [DelegatedProject]) throws -> Void) throws {
    try changeFile { try edit(&$0.projects) }
  }

  private func changeFile(_ edit: (inout File) throws -> Void) throws {
    try Self.writeLock.withLock {
      _ = try load()
      let before = try readFile()
      var file = before
      try edit(&file)
      guard file != before else { return }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      try encoder.encode(file).write(to: fileURL, options: .atomic)
    }
  }
}
