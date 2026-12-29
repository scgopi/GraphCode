import Foundation

/// The checked archive with GraphCode Nod for one kind of Linux machine. Only a Mac on which Nod
/// is on fetches it, for a host whose daemon has the same version.
struct HostNodArchive: Equatable, Sendable {
  static let sums = "SHA256SUMS-nod"

  let sha256: String
  let data: Data

  static func fetch(
    from files: any HostFiles, machine: HostCheck.Machine
  ) async throws -> HostNodArchive {
    let name = "graphcode-nod-linux-\(machine.rawValue).tar.gz"
    let sums = String(decoding: try await files.contents(of: Self.sums), as: UTF8.self)
    guard let expected = HostArchive.checksum(of: name, in: sums) else {
      throw HostSetupError.filesUnavailable("\(Self.sums) does not list \(name)")
    }
    let data = try await files.contents(of: name)
    guard GraphcodeSHA256.hex(data) == expected else { throw HostSetupError.filesDamaged(name) }
    return HostNodArchive(sha256: expected, data: data)
  }
}

/// Whether Nod's files are on the hosts that own a project of this Mac, in
/// `<support directory>/host-nod.json`. The daemon writes it, the app reads it.
public struct HostNodNotes: Codable, Equatable, Sendable {
  public struct Host: Codable, Equatable, Sendable {
    /// Of the daemon the files were put beside.
    public var version: String
    /// Why they are not there, for a person; `nil` when they are.
    public var problem: String?
  }

  static let fileName = "host-nod.json"

  public var hosts: [String: Host] = [:]

  public static func read(in directory: URL = SupportDirectory.url) -> HostNodNotes {
    let file = directory.appendingPathComponent(fileName)
    return (try? Data(contentsOf: file))
      .flatMap { try? JSONDecoder().decode(HostNodNotes.self, from: $0) } ?? HostNodNotes()
  }

  func save(in directory: URL) {
    let file = directory.appendingPathComponent(Self.fileName)
    do {
      if hosts.isEmpty {
        try? FileManager.default.removeItem(at: file)
      } else {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
      }
    } catch {
      DaemonLog.shared.record("host_nod", [("not_saved", "\(error)")])
    }
  }
}

/// Puts Nod's files on each connected host that runs this Mac's version, one host at a time, and
/// tries again later when that fails. Makes no call while Nod is off.
actor HostNodSupplier {
  struct Timing: Sendable {
    /// How soon it looks again whether a handover or an update is over.
    var look: Duration = .seconds(20)
    var firstPause: Duration = .seconds(60)
    var longestPause: Duration = .seconds(3_600)
  }

  enum Attempt: Sendable {
    /// Something else is being done on the host, or Nod went off before the files were there.
    case waits
    /// Without an error the files are there.
    case ended((any Error)?)
  }

  private let version: String?
  private let directory: URL
  private let timing: Timing
  private let attempt: @Sendable (RemoteProjectLocation) async -> Attempt
  private var connected: Set<String> = []
  private var supplied: Set<String> = []
  private var due: [String: ContinuousClock.Instant] = [:]
  private var pauses: [String: Duration] = [:]
  private var worker: Task<Void, Never>?

  /// Without a `version` that hosts can be given it does nothing.
  init(
    version: String?, directory: URL, timing: Timing = Timing(),
    attempt: @escaping @Sendable (RemoteProjectLocation) async -> Attempt
  ) {
    self.version = version
    self.directory = directory
    self.timing = timing
    self.attempt = attempt
  }

  func answered(_ host: String, version there: String?) {
    guard let version, there == version else { return wentAway(host) }
    connected.insert(host)
    look()
  }

  func wentAway(_ host: String) {
    connected.remove(host)
    supplied.remove(host)
    due[host] = nil
  }

  /// Also for when Nod has just been turned on.
  func look() {
    guard worker == nil, next() != nil else { return }
    worker = Task {
      while NodRuntimeLocator.isRampedOn, let (host, at) = next() {
        if at > .now {
          try? await Task.sleep(for: min(at - .now, timing.look))
        } else {
          await supply(host)
        }
      }
      worker = nil
    }
  }

  private func next() -> (host: String, at: ContinuousClock.Instant)? {
    let now = ContinuousClock.now
    return connected.subtracting(supplied).map { ($0, due[$0] ?? now) }
      .min { ($0.1, $0.0) < ($1.1, $1.0) }
  }

  private func supply(_ host: String) async {
    guard let location = DelegatedProjects.location(ofHost: host) else {
      connected.remove(host)
      return
    }
    switch await attempt(location) {
    case .waits: due[host] = .now + timing.look
    case .ended(nil):
      if connected.contains(host) { supplied.insert(host) }
      pauses[host] = nil
      note(nil, host)
    case .ended(let error?):
      let pause = pauses[host].map { min($0 * 2, timing.longestPause) } ?? timing.firstPause
      pauses[host] = pause
      due[host] = .now + pause
      note(HandoverDirector.Refusal.sentence(error.localizedDescription), host)
    }
  }

  private func note(_ problem: String?, _ host: String) {
    guard let version else { return }
    var notes = HostNodNotes.read(in: directory)
    let note = HostNodNotes.Host(version: version, problem: problem)
    guard notes.hosts[host] != note else { return }
    notes.hosts[host] = note
    notes.save(in: directory)
    if let problem {
      DaemonLog.shared.record("host_nod", [("version", version), ("problem", problem)])
    }
  }
}
