import Foundation

/// On a host: what the Mac calls the projects this machine's daemon owns, as the Mac last
/// said, in `<support directory>/hub-names.json`.
struct HubNames: Sendable {
  static let maxPairs = 10_000

  let fileURL: URL
  private(set) var names: ProjectNames

  init(directory: URL) {
    fileURL = directory.appendingPathComponent("hub-names.json")
    let pairs = (try? Data(contentsOf: fileURL)).flatMap {
      try? JSONDecoder().decode([ProjectNames.Pair].self, from: $0)
    }
    names = ProjectNames((pairs ?? []).filter(Self.isValid))
  }

  /// The names come from another machine, and one that is not usable refuses them all: a
  /// project under a wrong name is worse than one that is not found.
  mutating func replace(with pairs: [ProjectNames.Pair]) throws {
    guard pairs.count <= Self.maxPairs, pairs.allSatisfy(Self.isValid) else {
      throw RefusedNames()
    }
    guard pairs != names.pairs else { return }
    try JSONEncoder().encode(pairs).write(to: fileURL, options: .atomic)
    names = ProjectNames(pairs)
  }

  /// `command` as this machine names its project, when it uses the Mac's name for one that
  /// is here. Any other command comes back as it is.
  func translate(_ command: DaemonCommand) throws -> DaemonCommand {
    guard let path = command.projectPath, names.hostName(forMacName: path) != nil else {
      return command
    }
    return try names.translate(command, to: .host)
  }

  struct RefusedNames: Error {}

  private static func isValid(_ pair: ProjectNames.Pair) -> Bool {
    (try? DelegatedProject(macName: pair.macName, hostName: pair.hostName)) != nil
  }
}

extension DaemonCommand {
  /// The project a command is about, as its sender named it. A relayed command is not
  /// looked into: the daemon that sent it has translated it.
  var projectPath: String? {
    switch self {
    case .openProject(let path), .readProjectGraph(let path), .projectSnapshot(let path, _),
      .validateProjectTransfer(let path, _, _), .importProjectChecked(let path, _, _, _),
      .closeProject(let path), .forgetProject(let path), .deleteProjectGraph(let path),
      .graphCommand(let path, _), .mailbox(let path, _), .nod(let path, _, _):
      return path
    case .nodModels(let path, _): return path
    case .listRecentProjects, .restoreOpenProjects, .openGlobalGraph, .listQuickChats,
      .createQuickChat, .openQuickChat, .renameQuickChat, .deleteQuickChat, .announce,
      .relayedCommand, .nameProjects, .hostHandover, .hostSettings, .followedTemplates, .handover:
      return nil
    }
  }
}
