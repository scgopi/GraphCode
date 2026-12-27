import Foundation

/// Brings the hosts that own a project of this Mac to its version without a person asking, one
/// after another. The update itself is `HandoverDirector`'s, the same as by hand.
///
/// A version that did not start on one host is not given to any other by itself, until a
/// person has updated one by hand or this Mac has another version.
actor HostAutoUpdate {
  struct Timing: Sendable {
    /// Lets a new connection open its projects first.
    var settling: Duration = .seconds(30)
    /// How soon it looks again whether what it waits for is over.
    var look: Duration = .seconds(20)
    var firstPause: Duration = .seconds(60)
    var longestPause: Duration = .seconds(3_600)
    var pauseWhenTooSlow: Duration = .seconds(86_400)
  }

  enum Attempt: Sendable {
    /// Nothing was begun.
    case waits(String)
    /// `nil` also when there was nothing to do.
    case ended((any Error)?)
  }

  enum Verdict: Equatable {
    /// Says nothing about the version.
    case passes
    case startUnanswered
    case fault(ofVersion: Bool)

    init(_ error: any Error) {
      switch error {
      case HostSetupError.timedOut(HostSetup.Step.start.rawValue): self = .startUnanswered
      case HostSetupError.timedOut, HostSetupError.unreachable, HostSetupError.filesUnavailable,
        HostSetupError.filesDamaged, HostSetupError.notListed, is CancellationError,
        is HandoverDirector.Refusal:
        self = .passes
      case HostSetupError.failed(let failure):
        switch failure.code {
        case "busy", "transfer-cut", "transfer-damaged", "version-changed": self = .passes
        case "does-not-run", "bad-archive", "did-not-start", "undo-failed", "went-back",
          "nothing-runs":
          self = .fault(ofVersion: true)
        default: self = .fault(ofVersion: false)
        }
      default: self = .fault(ofVersion: false)
      }
    }
  }

  static let mostUnansweredStarts = 3

  private let version: String
  private let mine: HostVersion?
  private let list: DelegatedProjects
  private let settings: URL
  private let notes: HostUpdateNotes
  private let timing: Timing
  private let attempt: @Sendable (RemoteProjectLocation) async -> Attempt
  private let show: @Sendable (HostStatus.Update?, _ host: String) async -> Void

  /// Hosts that are there and may be older, with when to look at each.
  private var waiting: [String: ContinuousClock.Instant] = [:]
  private var pauses: [String: (last: Duration, until: ContinuousClock.Instant)] = [:]
  /// Hosts that do not say their version and had nothing to update.
  private var lookedAt: Set<String> = []
  private var worker: Task<Void, Never>?
  private var reasons: [String: String] = [:]

  /// Without a `version` that hosts can be given it does nothing.
  init(
    version: String?, supportDirectory: URL, timing: Timing = Timing(),
    attempt: @escaping @Sendable (RemoteProjectLocation) async -> Attempt,
    show: @escaping @Sendable (HostStatus.Update?, _ host: String) async -> Void
  ) {
    self.version = version ?? ""
    mine = version.flatMap { HostVersion($0) }
    list = DelegatedProjects(directory: supportDirectory)
    settings = supportDirectory.appendingPathComponent("settings.json")
    notes = HostUpdateNotes(directory: supportDirectory)
    self.timing = timing
    self.attempt = attempt
    self.show = show
  }

  // MARK: - What is told to it

  /// Shows what failed before this daemon started.
  func begin() async {
    for (host, note) in notes.all(for: version) ?? [:] {
      if let failure = note.failure { await show(.init(version: version, failure: failure), host) }
    }
  }

  func answered(_ host: String, version there: String?) async {
    guard let mine else { return }
    if let there {
      guard let there = HostVersion(there), there < mine else {
        waiting[host] = nil
        // Not for a start without an answer: it may answer for a moment and fail all the same.
        if notes.all(for: version)?[host]?.failure != nil {
          await succeeded(host, releasing: false)
        }
        return
      }
    } else if lookedAt.contains(host) {
      return
    }
    waiting[host] = max(.now + timing.settling, pauses[host]?.until ?? .now)
    goOn()
  }

  func wentAway(_ host: String) { waiting[host] = nil }

  func endedByHand(_ host: String, _ error: (any Error)?) async {
    guard mine != nil else { return }
    if let error {
      await failed(host, error)
    } else {
      waiting[host] = nil
      await succeeded(host, releasing: true)
    }
  }

  // MARK: - One after another

  private func goOn() {
    guard worker == nil, !waiting.isEmpty else { return }
    worker = Task {
      while !waiting.isEmpty {
        if let host = next(), let location = DelegatedProjects.location(ofHost: host) {
          await update(host, at: location)
        } else {
          let due = waiting.values.filter { $0 > .now }.min().map { $0 - .now } ?? timing.look
          try? await Task.sleep(for: min(due, timing.look))
        }
      }
      worker = nil
    }
  }

  private func next() -> String? {
    guard let hosts = try? list.hosts(), let projects = try? list.read() else {
      wait(Array(waiting.keys), "the list of handed-over projects cannot be read")
      return nil
    }
    for host in waiting.keys where !hosts.contains(host) { waiting[host] = nil }
    guard Self.isWanted(settings) else {
      wait(Array(waiting.keys), "it is turned off")
      return nil
    }
    guard let known = notes.all(for: version) else {
      wait(Array(waiting.keys), "\(HostUpdateNotes.fileName) cannot be read")
      return nil
    }
    let owners = Set(projects.map(\.host))
    let holding = known.filter { $0.value.holdsOthers && hosts.contains($0.key) }.keys.min()
    for host in waiting.keys.sorted() {
      if known[host]?.failure != nil {
        waiting[host] = nil
      } else if let holding {
        wait([host], "\(version) failed on \(holding)")
      } else if !owners.contains(host) {
        wait([host], "it owns no project")
      } else if let due = waiting[host], due <= .now {
        return host
      }
    }
    return nil
  }

  private func update(_ host: String, at location: RemoteProjectLocation) async {
    switch await attempt(location) {
    case .waits(let reason):
      if waiting[host] != nil { waiting[host] = .now + timing.look }
      wait([host], reason)
    case .ended(nil):
      waiting[host] = nil
      lookedAt.insert(host)
      await succeeded(host, releasing: false)
    case .ended(let error?):
      reasons[host] = nil
      await failed(host, error)
    }
  }

  private func succeeded(_ host: String, releasing: Bool) async {
    pauses[host] = nil
    reasons[host] = nil
    notes.change(for: version, replacingDamaged: releasing) { notes in
      notes[host] = nil
      if releasing { for other in notes.keys { notes[other]?.holdsOthers = false } }
    }
    await show(nil, host)
  }

  private func failed(_ host: String, _ error: any Error) async {
    let words = HandoverDirector.Refusal.sentence(error.localizedDescription)
    DaemonLog.shared.record(
      "host_update", [("host", host), ("version", version), ("failed", words)])
    var verdict = Verdict(error)
    if verdict == .startUnanswered {
      let count = (notes.all(for: version)?[host]?.unansweredStarts ?? 0) + 1
      notes.change(for: version) {
        $0[host, default: .init(version: version)].unansweredStarts = count
      }
      verdict = count >= Self.mostUnansweredStarts ? .fault(ofVersion: true) : .passes
    }
    if case .fault(let isVersion) = verdict {
      waiting[host] = nil
      pauses[host] = nil
      notes.change(for: version) {
        $0[host] = .init(version: version, failure: words, holdsOthers: isVersion)
      }
      await show(.init(version: version, failure: words), host)
      return
    }
    let pause =
      error as? HostSetupError == ReleaseHostFiles.tooSlow
      ? timing.pauseWhenTooSlow
      : min(pauses[host].map { $0.last * 2 } ?? timing.firstPause, timing.longestPause)
    pauses[host] = (pause, .now + pause)
    if waiting[host] != nil { waiting[host] = .now + pause }
    let kept = notes.all(for: version)?[host]?.failure
    await show(kept.map { .init(version: version, failure: $0) }, host)
  }

  /// Settings nobody can read may have said no.
  private static func isWanted(_ settings: URL) -> Bool {
    guard RemoteDaemons.isRampedOn else { return false }
    guard FileManager.default.fileExists(atPath: settings.path) else { return true }
    let known = (try? Data(contentsOf: settings))
      .flatMap { try? JSONDecoder().decode(GraphcodeSettings.self, from: $0) }
    return known?.keepsLinuxHostsUpToDate ?? false
  }

  private func wait(_ hosts: [String], _ reason: String) {
    for host in hosts where reasons[host] != reason {
      reasons[host] = reason
      DaemonLog.shared.record(
        "host_update", [("host", host), ("version", version), ("waits", reason)])
    }
  }
}

/// What came of this Mac's version on its hosts, in `<support directory>/host-updates.json`.
/// Only `HostAutoUpdate` uses it, and what could not be written still counts until it ends.
final class HostUpdateNotes: @unchecked Sendable {
  struct Note: Codable, Equatable {
    var version: String
    var failure: String?
    var holdsOthers = false
    var unansweredStarts = 0
  }

  static let fileName = "host-updates.json"

  private let file: URL
  private let lock = NSLock()
  private var known: [String: Note]?

  init(directory: URL) { file = directory.appendingPathComponent(Self.fileName) }

  /// `nil` when the file cannot be read.
  func all(for version: String) -> [String: Note]? {
    lock.withLock { load()?.filter { $0.value.version == version } }
  }

  /// Drops what is about other versions. Leaves a damaged file as it is unless told otherwise.
  func change(
    for version: String, replacingDamaged: Bool = false, _ edit: (inout [String: Note]) -> Void
  ) {
    lock.withLock {
      let before = load()
      guard var notes = before ?? (replacingDamaged ? [:] : nil) else { return }
      notes = notes.filter { $0.value.version == version }
      edit(&notes)
      guard notes != before else { return }
      known = notes
      do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableFile.replace(file, with: encoder.encode(notes))
      } catch {
        DaemonLog.shared.record("host_update", [("not_saved", "\(error)")])
      }
    }
  }

  private func load() -> [String: Note]? {
    if let known { return known }
    do {
      known = try JSONDecoder().decode([String: Note].self, from: Data(contentsOf: file))
    } catch CocoaError.fileReadNoSuchFile {
      known = [:]
    } catch {
      return nil
    }
    return known
  }
}
