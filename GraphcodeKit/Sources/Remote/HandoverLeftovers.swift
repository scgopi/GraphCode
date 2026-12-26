import Foundation

/// What a host's daemon had saved for this Mac when it was removed. Its loops were told that
/// those messages are saved, and nobody on the host sends them any more, so the Mac fetches
/// them.
///
/// One file for each host under `handover/leftovers` says that this is still to be done. It is
/// written before the daemon goes, so a Mac that is killed in between knows of it. The host's
/// file is put aside only after every message in it was applied or refused; until then all of
/// it is read again, and the ids keep any from being applied twice.
actor HandoverLeftovers {
  private struct Note: Codable, Equatable {
    /// Any project on the host. Only the machine counts.
    let project: String
    let id: UUID
    let since: Date
  }

  private enum Result: Equatable {
    case done
    case later(String)
  }

  static let longestWait: TimeInterval = 30 * 24 * 3_600

  private let directory: URL
  private let runner: any ProcessRunner
  private let apply: @Sendable (RelayedCommand) async -> RelayReply
  private let onRefused: @Sendable (RelayedCommand, String) async -> Void
  private let onGivenUp: @Sendable (_ host: String) async -> Void
  private let retry: Duration
  private var following: Task<Void, Never>?
  private var again = false
  private var nap: Task<Void, Never>?
  /// Hosts whose daemon may still be there: it says so, and the note has to stay.
  private var removing: Set<URL> = []
  /// Refused already, in a file that is read again because of others.
  private var refused: Set<UUID> = []

  init(
    supportDirectory: URL, runner: any ProcessRunner, retry: Duration,
    apply: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @escaping @Sendable (RelayedCommand, String) async -> Void,
    onGivenUp: @escaping @Sendable (_ host: String) async -> Void
  ) {
    directory = Self.directory(in: supportDirectory)
    self.runner = runner
    self.retry = retry
    // Nil except in tests, whose override would not reach the tasks that `withDeadline` makes.
    let (serving, ramp) = (RemoteDaemons.servingOverride, RemoteDaemons.rampOverride)
    self.apply = { command in
      await RemoteDaemons.$servingOverride.withValue(serving ?? ramp) { await apply(command) }
    }
    self.onRefused = onRefused
    self.onGivenUp = onGivenUp
  }

  static func directory(in supportDirectory: URL) -> URL {
    supportDirectory.appendingPathComponent("handover/leftovers", isDirectory: true)
  }

  /// The files that say so. An empty folder is one that a killed daemon did not get to remove.
  static func files(in directory: URL) -> [URL] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
      .filter { $0.hasSuffix(".json") }.sorted().map(directory.appendingPathComponent)
  }

  // MARK: - Around a removal

  /// Runs `remove`, which stops the daemon of the host for good. When the daemon stays, it goes
  /// on sending by itself.
  func removing(
    _ location: RemoteProjectLocation, _ remove: @Sendable () async throws -> Void
  ) async throws {
    let note = Note(project: location.projectPath, id: UUID(), since: Date())
    let file = file(location)
    try DurableFile.createDirectory(directory)
    try DurableFile.replace(file, with: JSONEncoder().encode(note))
    removing.insert(file)
    defer {
      removing.remove(file)
      follow()
    }
    do {
      try await remove()
    } catch HostSetupError.failed(let failure) where failure.code == "still-owns" {
      forget(note, file)
      throw HostSetupError.failed(failure)
    }
  }

  private func file(_ location: RemoteProjectLocation) -> URL {
    let host = DelegatedProjects.host(of: location)
    return directory.appendingPathComponent(GraphcodeSHA256.hex(Data(host.utf8)) + ".json")
  }

  /// Not when another removal has written it again since.
  private func forget(_ note: Note, _ file: URL) {
    guard read(file) == note else { return }
    try? FileManager.default.removeItem(at: file)
  }

  private func read(_ file: URL) -> Note? {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
  }

  private var files: [URL] { Self.files(in: directory) }

  // MARK: - Fetching

  /// Goes on in the background until nothing is left to fetch.
  func follow(now: @escaping @Sendable () -> Date = { Date() }) {
    guard following == nil else {
      again = true
      nap?.cancel()
      return
    }
    guard !files.isEmpty else { return }
    following = Task {
      var pause = retry
      while true {
        again = false
        for file in files where !removing.contains(file) { await fetch(file, now()) }
        if files.isEmpty { break }
        if again {
          pause = retry
          continue
        }
        let rest = Task { [pause] in _ = try? await Task.sleep(for: pause) }
        nap = rest
        await rest.value
        pause = min(pause * 2, .seconds(600))
      }
      following = nil
    }
  }

  private func fetch(_ file: URL, _ now: Date) async {
    guard let note = read(file),
      let location = RemoteProjectLocation.parse(projectPath: note.project)
    else {
      log([("damaged_note", file.lastPathComponent)])
      try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("damaged"))
      return
    }
    let host = DelegatedProjects.host(of: location)
    switch await fetch(from: HostSetup(location: location, runner: runner), host) {
    case .done: forget(note, file)
    case .later(let reason):
      // They stay on the host, and nothing asks for them any more.
      let isOver = now.timeIntervalSince(note.since) >= Self.longestWait
      log([("host", host), (isOver ? "given_up" : "waits", reason)])
      if isOver {
        forget(note, file)
        await onGivenUp(host)
      }
    }
  }

  private func fetch(from setup: HostSetup, _ host: String) async -> Result {
    do {
      guard let outbox = try await setup.outbox() else { return .done }
      let (commands, unreadable) = RelayOutbox.waiting(in: outbox.data)
      var waiting: [String: String] = [:]
      for command in commands
      where waiting[command.projectPath] == nil && !refused.contains(command.id) {
        guard RelayOutbox.saves(command) else {
          refused.insert(command.id)
          log([
            ("host", host), ("id", command.id.uuidString),
            ("refused", "an outbox does not save \(command.command.kindName) like this"),
          ])
          continue
        }
        switch await apply(command) {
        case .applied: break
        case .refused(let reason):
          refused.insert(command.id)
          log([("host", host), ("id", command.id.uuidString), ("refused", reason)])
          await onRefused(command, reason)
        // Later ones for the same project must not pass it.
        case .retryLater(let reason): waiting[command.projectPath] = reason
        case .unreachable: waiting[command.projectPath] = "not applied"
        }
      }
      if let reason = waiting.values.sorted().first { return .later(reason) }
      try await setup.outboxTaken(outbox.sha256)
      let isRefused = commands.filter { refused.remove($0.id) != nil }.count
      log([
        ("host", host), ("applied", String(commands.count - isRefused)),
        ("refused", String(isRefused)), ("unreadable", String(unreadable)),
        ("kept", ".taken-" + outbox.sha256),
      ])
      return .done
    } catch HostSetupError.failed(let failure) where failure.code == "daemon-runs" {
      return .done
    } catch {
      return .later("\(error)")
    }
  }

  private func log(_ fields: [(String, String)]) {
    DaemonLog.shared.record("host-leftovers", fields)
  }
}
