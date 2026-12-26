import Foundation

/// This Mac's other workspaces, where one host is concerned: a host's daemon serves one hub,
/// so one workspace at a time. Reads their files and changes nothing.
public struct HostWorkspaces: Sendable {
  public enum ReadError: Error, Equatable, LocalizedError {
    case unreadable(workspace: String)

    public var errorDescription: String? {
      switch self {
      case .unreadable(let name): return "the projects of the workspace \(name) cannot be read"
      }
    }
  }

  private let others: [Workspace]

  /// `directory` is the asking workspace's own. A test never looks at the person's.
  public init(besides directory: URL = SupportDirectory.url, among all: [Workspace]? = nil) {
    let own = directory.resolvingSymlinksInPath().path
    others = (all ?? (NodRuntimeLocator.isTestHost ? [] : Workspace.all()))
      .filter { $0.url.resolvingSymlinksInPath().path != own }
  }

  /// The name of another workspace that has a project on `location`'s machine open, or that
  /// this machine's daemon already belongs to. Throws when one of them cannot be read.
  public func using(_ location: RemoteProjectLocation) throws -> String? {
    if let owner = try owning(location) { return owner }
    let host = DelegatedProjects.host(of: location)
    return try others.first { workspace in
      try openProjects(of: workspace).contains {
        RemoteProjectLocation.parse(projectPath: $0).map(DelegatedProjects.host(of:)) == host
      }
    }?.name
  }

  /// The name of another workspace that `location`'s machine's daemon belongs to.
  func owning(_ location: RemoteProjectLocation) throws -> String? {
    let host = DelegatedProjects.host(of: location)
    return try others.first { workspace in
      do {
        return try DelegatedProjects(directory: workspace.url).hosts().contains(host)
      } catch {
        throw ReadError.unreadable(workspace: workspace.name)
      }
    }?.name
  }

  /// The name of the workspace whose hub `id` is. Reads the file itself, because
  /// `HostTunnel.hubID` would make one.
  func withHubID(_ id: UUID) -> String? {
    others.first { Self.hubID(in: $0.url) == id }?.name
  }

  /// Who is connected to `host` when this workspace cannot be, in words for a person.
  func whoHolds(_ host: String, _ id: UUID?, asking directory: URL) -> String {
    let who: String
    if let id, let name = withHubID(id) {
      who = "the workspace \(name) on this Mac is"
    } else if let id, id != Self.hubID(in: directory) {
      who = "another Mac is"
    } else {
      who = "another Mac, or another graphcode workspace on this one, is"
    }
    return "\(who) already connected to \(host). Only one can be at a time"
  }

  private static func hubID(in directory: URL) -> UUID? {
    (try? String(contentsOf: directory.appendingPathComponent("hub-id"), encoding: .utf8))
      .flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }

  private func openProjects(of workspace: Workspace) throws -> [String] {
    do {
      return try JSONDecoder().decode(
        [String].self,
        from: Data(contentsOf: workspace.url.appendingPathComponent("open-projects.json")))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return []
    } catch {
      throw ReadError.unreadable(workspace: workspace.name)
    }
  }
}
