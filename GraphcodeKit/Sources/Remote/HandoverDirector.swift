import Foundation

/// The Mac's daemon's own handovers: starts them, goes on with those that a restart
/// interrupted, and tells the app's desk how far each one is.
public actor HandoverDirector: HandoverService {
  /// Shown to a person as it is.
  struct Refusal: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }

    init(_ reason: String) {
      self.reason = Self.sentence(reason)
    }

    static func sentence(_ text: String) -> String {
      guard let first = text.first else { return text }
      let begun = first.uppercased() + text.dropFirst()
      return begun.last.map { ".!?".contains($0) } == true ? begun : begun + "."
    }
  }

  static let detached = "The host will not start GraphCode by itself after a reboot."

  private enum Told: Sendable {
    case at(HandoverRecord)
    case over(HandoverRecord, HandoverEngine.Outcome)
  }

  private let supportDirectory: URL
  private let records: HandoverRecords
  private let engine: HandoverEngine
  private let files: any HostFiles
  private let runner: any ProcessRunner
  private let followHosts: @Sendable () async -> Void
  private let retry: Duration
  private let told: AsyncStream<Told>.Continuation
  private let detachedHosts: Detached
  private var running: Set<String> = []
  /// Projects whose next pass calls the handover off.
  private var calledOff: Set<String> = []
  private var sleeping: [String: Task<Void, Never>] = [:]
  /// Hosts whose daemon is being removed.
  private var changing: Set<String> = []

  /// The setup of the host tells this from outside the actor.
  private final class Detached: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []
    func insert(_ name: String) { lock.withLock { _ = names.insert(name) } }
    func contains(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
  }

  public init(
    registry: ProjectRegistry, supportDirectory: URL = SupportDirectory.url,
    files: any HostFiles = ReleaseHostFiles(version: DaemonIdentity.version),
    report: @escaping @Sendable (HandoverProgress) async -> Void
  ) {
    let detached = Detached()
    self.init(
      supportDirectory: supportDirectory,
      mac: HandoverOnMac(registry: registry, supportDirectory: supportDirectory),
      host: HandoverOnHost(
        supportDirectory: supportDirectory, files: files,
        missingSettings: { await registry.missingSettings(on: $0) },
        followHosts: { await registry.followHosts() }, onDetached: { detached.insert($0) }),
      files: files, followHosts: { await registry.followHosts() }, detached: detached,
      report: report)
  }

  private init(
    supportDirectory: URL, mac: any HandoverMac, host: any HandoverHost, files: any HostFiles,
    runner: any ProcessRunner = FoundationProcessRunner(),
    followHosts: @escaping @Sendable () async -> Void, detached: Detached,
    retry: Duration = .seconds(20),
    report: @escaping @Sendable (HandoverProgress) async -> Void
  ) {
    self.supportDirectory = supportDirectory
    self.files = files
    self.runner = runner
    self.followHosts = followHosts
    self.retry = retry
    detachedHosts = detached
    let (stream, told) = AsyncStream.makeStream(of: Told.self)
    self.told = told
    records = HandoverRecords(directory: supportDirectory) { record, isWritten in
      if isWritten, let record { told.yield(.at(record)) }
    }
    engine = HandoverEngine(records: records, mac: mac, host: host)
    // One after another, so that the desk never hears of an earlier step last.
    Task {
      for await event in stream {
        switch event {
        case .at(let record):
          await report(Self.progress(record, isDetached: detached.contains(record.macName)))
        case .over(let record, let outcome):
          await report(
            Self.progress(
              record, isDetached: detached.contains(record.macName), outcome: outcome))
        }
      }
    }
  }

  /// With fakes for the two machines.
  init(
    supportDirectory: URL, mac: any HandoverMac, host: any HandoverHost, files: any HostFiles,
    runner: any ProcessRunner, retry: Duration,
    report: @escaping @Sendable (HandoverProgress) async -> Void
  ) {
    self.init(
      supportDirectory: supportDirectory, mac: mac, host: host, files: files, runner: runner,
      followHosts: {}, detached: Detached(), retry: retry, report: report)
  }

  // MARK: - What a person sees

  static func progress(
    _ record: HandoverRecord, isDetached: Bool = false, outcome: HandoverEngine.Outcome? = nil
  ) -> HandoverProgress {
    var quiet = record
    quiet.trouble = nil
    return HandoverProgress(
      projectPath: record.macName, direction: record.direction == .toHost ? .toHost : .toMac,
      phase: phase(record.step),
      explanation: isDetached ? "\(quiet.explanation) \(detached)" : quiet.explanation,
      isUndoing: record.undo != nil, mayCancel: record.mayCancel,
      trouble: record.trouble.map(Refusal.sentence),
      outcome: {
        switch outcome {
        case .finished: return .finished
        case .undone(let reason): return .undone(reason: Refusal.sentence(reason))
        case .waiting, nil: return nil
        }
      }())
  }

  private static func phase(_ step: HandoverRecord.Step) -> HandoverProgress.Phase {
    switch step {
    case .check: return .check
    case .hostFiles, .hold: return .prepare
    case .freeze, .fence: return .pause
    case .copy, .compare, .install: return .copy
    case .service, .settings, .own, .take: return .switchOwner
    case .start, .deliver, .letGo, .finish, .close: return .start
    }
  }

  // MARK: - Requests

  public func underWay() -> [HandoverProgress] {
    let (known, damaged) = records.all()
    for name in damaged { DaemonLog.shared.record("handover", [("damaged_record", name)]) }
    for record in known { run(record) }
    return known.map { Self.progress($0) }
  }

  public func offer(_ projectPath: String) async throws -> HandoverOffer {
    var offer = HandoverOffer(projectPath: projectPath)
    if let reason = refusalToBegin(projectPath) {
      offer.obstacle = Refusal.sentence(reason)
      return offer
    }
    let preview = try await inWords { try await engine.preview(projectPath) }
    offer.obstacle = preview.refusal.map(Refusal.sentence)
    offer.otherProjects = preview.otherProjects
    offer.warnings =
      (preview.startsAfterReboot ? [] : [HandoverOffer.noStartAfterReboot])
      + [HandoverOffer.olderMacs]
    return offer
  }

  public func handOver(_ projectPath: String, confirmedProjects: [String]) async throws {
    guard RemoteDaemons.isRampedOn else {
      throw Refusal("Remote daemons are turned off on this Mac")
    }
    if let reason = refusalToBegin(projectPath) { throw Refusal(reason) }
    let preview = try await inWords { try await engine.preview(projectPath) }
    if let reason = preview.refusal { throw Refusal(reason) }
    guard Set(preview.otherProjects) == Set(confirmedProjects) else {
      throw Refusal(
        "The projects that run on this host have changed since you were asked. "
          + "Look at the new list and confirm it")
    }
    try await begin(
      HandoverRecord(
        direction: .toHost, macName: projectPath, confirmedProjects: confirmedProjects))
  }

  public func takeBack(_ projectPath: String) async throws {
    try await begin(HandoverRecord(direction: .toMac, macName: projectPath))
  }

  /// No wait between the look and the record, or two could begin for one host.
  private func begin(_ record: HandoverRecord) throws {
    if let reason = refusalToBegin(record.macName) { throw Refusal(reason) }
    do {
      try records.save(record)
    } catch {
      throw Refusal("It could not be written down, so nothing was begun: \(error)")
    }
    run(record)
  }

  public func cancel(_ projectPath: String) async throws {
    guard let record = try? records.load(projectPath) else {
      throw Refusal("Nothing is under way for this project")
    }
    guard record.mayCancel else {
      throw Refusal(
        record.undo != nil
          ? "It is being undone already" : "The owner has changed already, so it goes on to its end")
    }
    calledOff.insert(projectPath)
    // Marks a pass that is at work. Without one the next pass does it.
    if await engine.markCancelled(projectPath) { return }
    sleeping[projectPath]?.cancel()
  }

  public func removeFromHost(_ projectPath: String) async throws {
    guard let location = RemoteProjectLocation.parse(projectPath: projectPath) else {
      throw Refusal("This project is not on another machine")
    }
    let host = DelegatedProjects.host(of: location)
    if let reason = refusalToChange(host) { throw Refusal(reason) }
    changing.insert(host)
    defer { changing.remove(host) }
    _ = try await HostSetup(location: location, runner: runner).remove()
    try DelegatedProjects(directory: supportDirectory).setStaysConnected(false, location)
    await followHosts()
  }

  // MARK: - One at a time

  private func host(of path: String) -> String? {
    RemoteProjectLocation.parse(projectPath: path).map(DelegatedProjects.host(of:))
  }

  private func refusalToBegin(_ path: String) -> String? {
    guard let host = host(of: path) else { return "Only a project on another machine can be moved" }
    return refusalToChange(host)
  }

  private func refusalToChange(_ host: String) -> String? {
    if changing.contains(host) { return "GraphCode is being changed on this host right now" }
    let (known, damaged) = records.all()
    if let other = known.first(where: { self.host(of: $0.macName) == host }) {
      return "A handover of \(other.macName) is under way on this host. Wait until it is done"
    }
    return damaged.isEmpty
      ? nil
      : "The record of an earlier handover cannot be read (\(damaged[0])), so nothing new begins"
  }

  // MARK: - Going on

  private func run(_ record: HandoverRecord) {
    let path = record.macName
    guard running.insert(path).inserted else { return }
    Task { await goOn(path, from: record) }
  }

  /// Until it is over. A daemon that ends in between finds the record when it starts.
  private func goOn(_ path: String, from first: HandoverRecord) async {
    defer {
      running.remove(path)
      calledOff.remove(path)
    }
    var last = first
    while true {
      last = (try? records.load(path)) ?? last
      do {
        let outcome =
          calledOff.contains(path) ? try await engine.cancel(path) : try await engine.resume(path)
        switch outcome {
        case .finished?, .undone?:
          last.undo = outcome == .finished ? nil : last.undo
          if case .finished? = outcome { last.step = .close }
          if let outcome { told.yield(.over(last, outcome)) }
          return
        case nil: return
        case .waiting?: break
        }
      } catch {
        // The record could not be read or written: nothing may go on without it.
        DaemonLog.shared.record("handover", [("stopped", "\(error)")])
      }
      await rest(path)
    }
  }

  private func rest(_ path: String) async {
    guard !calledOff.contains(path) || (try? records.load(path))?.mayCancel != true else { return }
    let nap = Task { [retry] in _ = try? await Task.sleep(for: retry) }
    sleeping[path] = nap
    await nap.value
    sleeping[path] = nil
  }

  private func inWords<Value>(_ body: () async throws -> Value) async throws -> Value {
    do {
      return try await body()
    } catch HandoverFailure.unreachable(let reason), HandoverFailure.refused(let reason) {
      throw Refusal(reason)
    } catch HandoverFailure.ownerChanged {
      throw Refusal("The project's owner changed in the meantime. Look at it again")
    }
  }
}
