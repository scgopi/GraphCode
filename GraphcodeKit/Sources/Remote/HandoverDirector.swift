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
  private let leftovers: HandoverLeftovers
  private let followHosts: @Sendable () async -> Void
  private let retry: Duration
  private let told: AsyncStream<Told>.Continuation
  private var running: Set<String> = []
  /// Projects whose next pass calls the handover off.
  private var calledOff: Set<String> = []
  private var sleeping: [String: Task<Void, Never>] = [:]
  /// Hosts whose daemon is being removed or updated.
  private var changing: Set<String> = []
  private let showUpdate: @Sendable (HostStatus.Update?, _ host: String) async -> Void
  private let isReleased: Bool
  private let updateTiming: HostAutoUpdate.Timing
  private let nodTiming: HostNodSupplier.Timing
  private lazy var autoUpdate = HostAutoUpdate(
    version: isReleased ? files.version : nil, supportDirectory: supportDirectory,
    timing: updateTiming,
    attempt: { [weak self] in await self?.updateByItself($0) ?? .waits("it is over") },
    show: showUpdate)

  private lazy var nod = HostNodSupplier(
    version: isReleased ? files.version : nil, directory: supportDirectory, timing: nodTiming,
    attempt: { [weak self] in await self?.supplyNod($0) ?? .waits })

  /// The setup of the host tells this from outside the actor.
  private final class Detached: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []
    func insert(_ name: String) { lock.withLock { _ = names.insert(name) } }
    func contains(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
  }

  public init(
    registry: ProjectRegistry, supportDirectory: URL = SupportDirectory.url,
    files: any HostFiles = HandoverDirector.ownFiles(),
    isReleased: Bool = HandoverDirector.isReleased(),
    report: @escaping @Sendable (HandoverProgress) async -> Void
  ) {
    self.init(
      registry: registry, supportDirectory: supportDirectory, files: files,
      runner: FoundationProcessRunner(), workspaces: nil, retry: .seconds(20),
      pause: { try await Task.sleep(for: $0) }, isReleased: isReleased, report: report)
  }

  init(
    registry: ProjectRegistry, supportDirectory: URL, files: any HostFiles,
    runner: any ProcessRunner, workspaces: HostWorkspaces?, retry: Duration,
    pause: @escaping @Sendable (Duration) async throws -> Void,
    isReleased: Bool = false, updateTiming: HostAutoUpdate.Timing = .init(),
    nodTiming: HostNodSupplier.Timing = .init(),
    report: @escaping @Sendable (HandoverProgress) async -> Void
  ) {
    self.isReleased = isReleased
    self.updateTiming = updateTiming
    self.nodTiming = nodTiming
    showUpdate = { await registry.show($0, of: $1) }
    self.supportDirectory = supportDirectory
    self.files = files
    self.runner = runner
    self.retry = retry
    let follow: @Sendable () async -> Void = { await registry.followHosts() }
    followHosts = follow
    let detached = Detached()
    let (stream, told) = AsyncStream.makeStream(of: Told.self)
    self.told = told
    records = HandoverRecords(directory: supportDirectory) { record, isWritten in
      if isWritten, let record { told.yield(.at(record)) }
    }
    let leftovers = HandoverLeftovers(
      supportDirectory: supportDirectory, runner: runner, retry: retry,
      apply: { await registry.applyLeftover($0) },
      onRefused: { await registry.tellSender(of: $0.command, $1) },
      onGivenUp: { await registry.leftoversGivenUp(on: $0) })
    self.leftovers = leftovers
    engine = HandoverEngine(
      records: records,
      mac: HandoverOnMac(
        registry: registry, supportDirectory: supportDirectory, workspaces: workspaces),
      host: HandoverOnHost(
        supportDirectory: supportDirectory, files: files, runner: runner,
        leftovers: leftovers,
        missingSettings: { await registry.missingSettings(on: $0) }, followHosts: follow,
        onDetached: { detached.insert($0) }),
      pause: pause)
    // One after another, so that the desk never hears of an earlier step last.
    Task {
      var last: [String: HandoverProgress] = [:]
      for await event in stream {
        let progress: HandoverProgress
        switch event {
        case .at(let record):
          progress = Self.progress(record, isDetached: detached.contains(record.macName))
        case .over(let record, let outcome):
          progress = Self.progress(
            record, isDetached: detached.contains(record.macName), outcome: outcome)
        }
        // The record is written more often than a person can see a difference.
        guard last[progress.projectPath] != progress else { continue }
        last[progress.projectPath] = progress.outcome == nil ? progress : nil
        await report(progress)
      }
    }
  }

  /// This Mac's own version for Linux. `GRAPHCODE_HOST_FILES` names a folder to take it from
  /// instead of the release, for a build that has none: `VERSION=FOLDER`.
  public static func ownFiles(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> any HostFiles {
    if let given = environment["GRAPHCODE_HOST_FILES"], let end = given.firstIndex(of: "=") {
      return FolderHostFiles(
        folder: URL(fileURLWithPath: String(given[given.index(after: end)...]), isDirectory: true),
        version: String(given[..<end]))
    }
    return HostFileCache(version: DaemonIdentity.version)
  }

  /// Whether hosts may be brought to this daemon's version without a person asking. A folder
  /// named by hand counts as a release.
  public static func isReleased(
    version: String = DaemonIdentity.version,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Bool {
    if environment["GRAPHCODE_HOST_FILES"] != nil { return true }
    #if DEBUG
      return false
    #else
      return ReleaseHostFiles.url(of: "SHA256SUMS", version: version) != nil
    #endif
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
      trouble: outcome == nil ? record.trouble.map(Refusal.sentence) : nil,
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
    Task { await leftovers.follow() }
    Task { await autoUpdate.begin() }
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
          ? "It is being undone already" : "The owner has changed already, so it goes on to its end"
      )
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
    let runner = self.runner
    try await leftovers.removing(location) {
      _ = try await HostSetup(location: location, runner: runner).remove()
    }
    try DelegatedProjects(directory: supportDirectory).setStaysConnected(false, location)
    await followHosts()
  }

  public func updateHost(_ projectPath: String) async throws {
    guard let location = RemoteProjectLocation.parse(projectPath: projectPath) else {
      throw Refusal("This project is not on another machine")
    }
    let host = DelegatedProjects.host(of: location)
    if let reason = refusalToChange(host) { throw Refusal(reason) }
    changing.insert(host)
    defer { changing.remove(host) }
    do {
      try await bringUpToDate(location, isAsked: true)
    } catch {
      await autoUpdate.endedByHand(host, error)
      throw error
    }
    await autoUpdate.endedByHand(host, nil)
  }

  public func hostAnswered(_ host: String, version: String?) async {
    await autoUpdate.answered(host, version: version)
    await nod.answered(host, version: version)
  }

  public func hostWentAway(_ host: String) async {
    await autoUpdate.wentAway(host)
    await nod.wentAway(host)
  }

  public func bringNod() async { await nod.look() }

  /// No wait between the look and the mark, as in `begin`.
  private func supplyNod(_ location: RemoteProjectLocation) async -> HostNodSupplier.Attempt {
    let host = DelegatedProjects.host(of: location)
    guard refusalToChange(host) == nil else { return .waits }
    changing.insert(host)
    defer { changing.remove(host) }
    let setup = HostSetup(location: location, runner: runner)
    do {
      let status = try await setup.status()
      guard let healthy = status["healthy"] else { throw HostSetupError.nothingToUpdate }
      // Put there with this very version, so by a Mac that had the same files.
      if status["nod"] != nil { return .ended(nil) }
      let isThere = try await setup.addNod(
        from: files, to: healthy, listed: DelegatedProjects(directory: supportDirectory))
      return isThere ? .ended(nil) : .waits
    } catch {
      return .ended(error)
    }
  }

  /// No wait between the look and the mark, as in `begin`.
  private func updateByItself(_ location: RemoteProjectLocation) async -> HostAutoUpdate.Attempt {
    let host = DelegatedProjects.host(of: location)
    if let reason = refusalToChange(host) { return .waits(reason) }
    changing.insert(host)
    defer { changing.remove(host) }
    await showUpdate(.init(version: files.version), host)
    do {
      try await bringUpToDate(location, isAsked: false)
      return .ended(nil)
    } catch {
      return .ended(error)
    }
  }

  private func bringUpToDate(_ location: RemoteProjectLocation, isAsked: Bool) async throws {
    let setup = HostSetup(location: location, runner: runner)
    let status = try await setup.status()
    let there = status["healthy"].flatMap(HostVersion.init(id:))
    let here = HostVersion(files.version)
    if isAsked {
      if let there, let here, here < there {
        throw Refusal("The host runs GraphCode \(there), and this Mac has \(here). Update this Mac")
      }
    } else {
      guard let there, let here, there < here else { return }
    }
    if status["healthy"].flatMap(HostVersion.version(ofID:)) == files.version,
      status["daemon_pid"] != nil
    {
      return
    }
    guard let healthy = status["healthy"] else { throw HostSetupError.nothingToUpdate }
    _ = try await setup.update(
      to: files, listed: DelegatedProjects(directory: supportDirectory), replacing: healthy)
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
      let isCallingOff = calledOff.contains(path)
      do {
        let outcome =
          isCallingOff ? try await engine.cancel(path) : try await engine.resume(path)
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
      // One that came during this pass has not been tried yet.
      if isCallingOff || !calledOff.contains(path) { await rest(path) }
    }
  }

  private func rest(_ path: String) async {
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
