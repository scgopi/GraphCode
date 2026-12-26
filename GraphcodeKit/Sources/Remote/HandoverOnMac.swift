import Foundation

/// This Mac's side of a handover: its registry, its files and its two lists. Every call that
/// changes something takes its turn, and does nothing when the handover has gone on without it.
struct HandoverOnMac: HandoverMac {
  let registry: ProjectRegistry
  let supportDirectory: URL
  let workspaces: HostWorkspaces
  private let turns: HandoverTurns

  init(registry: ProjectRegistry, supportDirectory: URL, workspaces: HostWorkspaces? = nil) {
    self.registry = registry
    self.supportDirectory = supportDirectory
    self.workspaces = workspaces ?? HostWorkspaces(besides: supportDirectory)
    turns = HandoverTurns(records: HandoverRecords(directory: supportDirectory))
  }

  private func turn<Value: Sendable>(
    _ record: HandoverRecord, _ limit: Duration,
    _ effect: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    do {
      return try await turns.perform(record, limit: limit, effect)
    } catch let failure as HandoverFailure {
      throw failure
    } catch {
      throw HandoverFailure.refused(Self.words(error))
    }
  }

  private static func words(_ error: any Error) -> String {
    (error as? any LocalizedError)?.errorDescription ?? "\(error)"
  }

  private func files(_ record: HandoverRecord) -> HandoverFiles {
    HandoverFiles(supportDirectory: supportDirectory, project: record.macName, id: record.id)
  }

  private var delegated: DelegatedProjects { DelegatedProjects(directory: supportDirectory) }

  private func location(_ record: HandoverRecord) throws -> RemoteProjectLocation {
    guard let location = RemoteProjectLocation.parse(projectPath: record.macName) else {
      throw HandoverFailure.refused("\(record.macName) is not on another machine")
    }
    return location
  }

  /// This project's two names, and those of the host's other projects, which it may mention.
  private func names(_ record: HandoverRecord) throws -> ProjectNames {
    guard let path = record.hostPath else {
      throw HandoverFailure.refused("the project's folder on the host is not known")
    }
    let host = DelegatedProjects.host(of: try location(record))
    let others = try delegated.names(onHost: host).pairs.filter { $0.macName != record.macName }
    return ProjectNames(others + [.init(macName: record.macName, hostName: path)])
  }

  // MARK: - Looking

  func graphBytes(_ record: HandoverRecord) async throws -> Int {
    guard
      let graph = ProjectPersistence(baseDirectory: supportDirectory)
        .loadGraph(path: record.macName)
    else { throw HandoverFailure.refused("the project has no saved graph that can be read") }
    return try JSONEncoder().encode(DaemonEvent.graphChanged(graph.wireSnapshot())).count
  }

  func workspaceUsingHost(_ record: HandoverRecord) async throws -> String? {
    do {
      return try workspaces.using(location(record))
    } catch {
      throw HandoverFailure.refused(Self.words(error))
    }
  }

  // MARK: - Holding

  func hold(_ record: HandoverRecord) async throws {
    try await turn(record, .seconds(570)) { [registry] in
      try await registry.holdForHost(
        record.macName, because: record.explanation, within: .seconds(540))
    }
  }

  func freeze(_ record: HandoverRecord) async throws {
    try await turn(record, .seconds(270)) { [registry] in
      try await registry.freeze(
        record.macName, because: record.explanation, within: .seconds(240))
    }
  }

  func thaw(_ record: HandoverRecord) async throws {
    try await turn(record, .seconds(270)) { [registry] in
      if record.direction == .toHost {
        try await registry.thaw(record.macName)
      } else {
        try await registry.handOn(record.macName)
      }
    }
  }

  func deliver(_ record: HandoverRecord) async throws -> Bool {
    try await turn(record, .seconds(570)) { [registry] in
      if record.direction == .toHost {
        return try await registry.handOn(record.macName)
      } else {
        // Opens the project too: the daemon can have been started again since `start`.
        try await registry.thaw(record.macName)
        return true
      }
    }
  }

  // MARK: - Files

  func bundle(_ record: HandoverRecord) async throws -> HandoverBundle {
    let (files, names) = (files(record), try names(record))
    return try await turn(record, .seconds(870)) {
      try files.bundle().renamed(to: .host, names)
    }
  }

  func stage(_ bundle: HandoverBundle, _ record: HandoverRecord) async throws {
    let files = files(record)
    try await turn(record, .seconds(1_770)) { try files.stage(bundle) }
  }

  func stagedManifest(_ record: HandoverRecord) async throws -> String? {
    let files = files(record)
    return try await turn(record, .seconds(270)) { try files.stagedBundle()?.manifest }
  }

  func install(_ record: HandoverRecord) async throws {
    let (files, names) = (files(record), try names(record))
    try await turn(record, .seconds(270)) {
      try files.install { try HandoverBundle.renamed($0, to: .mac, names) }
    }
  }

  func putBack(_ record: HandoverRecord) async throws {
    let files = files(record)
    try await turn(record, .seconds(270)) { try files.putBack() }
  }

  func discard(_ record: HandoverRecord) async throws {
    let files = files(record)
    try await turn(record, .seconds(100)) { try files.discard() }
  }

  // MARK: - Who owns the project

  func note(_ number: Int, _ record: HandoverRecord) async throws {
    let seen = SeenOwnership(directory: supportDirectory)
    try await turn(record, .seconds(30)) { try seen.record(number, forMacName: record.macName) }
  }

  func follow(_ owner: ProjectOwnership.Owner, _ record: HandoverRecord) async throws {
    let (delegated, location) = (delegated, try location(record))
    try await turn(record, .seconds(80)) { [registry] in
      // Also after the last project: its daemon still holds the host's socket, and loops of
      // other projects there reach this Mac through it.
      try delegated.setStaysConnected(true, location)
      switch owner {
      case .host:
        try delegated.add(macName: record.macName)
        if let path = record.hostPath {
          try delegated.recordHostName(path, forMacName: record.macName)
        }
      case .mac: try delegated.remove(macName: record.macName)
      }
      await registry.followHosts()
    }
  }

  func start(_ record: HandoverRecord) async throws {
    try await turn(record, .seconds(270)) { [registry] in
      try await registry.start(record.macName)
    }
  }
}
