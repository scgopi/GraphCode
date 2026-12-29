import Foundation

/// The host's side of a handover, over ssh: the setup script for what has to work without
/// GraphCode there, and `graphcode handover-call` for everything else.
struct HandoverOnHost: HandoverHost {
  /// Seconds the host has for a call, and how long this Mac waits for it. The engine waits
  /// longer than both.
  private struct Limit {
    let there: TimeInterval
    let here: Duration

    static let short = Limit(there: 90, here: .seconds(110))
    static let medium = Limit(there: 240, here: .seconds(290))
    static let bundle = Limit(there: 800, here: .seconds(880))
    static let stage = Limit(there: 1_700, here: .seconds(1_780))
  }

  private struct Absent: Error {}

  let supportDirectory: URL
  /// This Mac's own version for Linux.
  let files: any HostFiles
  let runner: any ProcessRunner
  let leftovers: HandoverLeftovers
  /// See `ProjectHub.missingSettings(on:)`.
  let missingSettings: @Sendable (RemoteProjectLocation) async -> String?
  /// Has the hub go by the list as it is now.
  let followHosts: @Sendable () async -> Void
  /// The host's daemon runs, but nothing starts it again after a reboot.
  let onDetached: @Sendable (_ macName: String) -> Void
  /// Nil except in tests, whose override would not reach the tasks that `withDeadline` makes.
  private let ramp = RemoteDaemons.rampOverride

  init(
    supportDirectory: URL, files: any HostFiles, runner: any ProcessRunner,
    leftovers: HandoverLeftovers,
    missingSettings: @escaping @Sendable (RemoteProjectLocation) async -> String?,
    followHosts: @escaping @Sendable () async -> Void,
    onDetached: @escaping @Sendable (_ macName: String) -> Void
  ) {
    self.supportDirectory = supportDirectory
    self.files = files
    self.runner = runner
    self.leftovers = leftovers
    self.missingSettings = missingSettings
    self.followHosts = followHosts
    self.onDetached = onDetached
  }

  // MARK: - Asking

  private func location(_ record: HandoverRecord) throws -> RemoteProjectLocation {
    guard let location = RemoteProjectLocation.parse(projectPath: record.macName) else {
      throw HandoverFailure.refused("\(record.macName) is not on another machine")
    }
    return location
  }

  private func setup<Value>(
    _ record: HandoverRecord, _ body: (HostSetup) async throws -> Value
  ) async throws -> Value {
    do {
      return try await RemoteDaemons.$rampOverride.withValue(ramp ?? RemoteDaemons.rampOverride) {
        try await body(HostSetup(location: location(record), runner: runner))
      }
    } catch let error as HostSetupError {
      throw Self.failure(error)
    }
  }

  static func failure(_ error: HostSetupError) -> HandoverFailure {
    switch error {
    case .unreachable, .timedOut: return .unreachable(error.localizedDescription)
    case .failed(let failure):
      if failure.code == "owner-changed", let answer = failure.answer,
        let owner = try? HostSetup.ownership(from: answer)
      {
        return .ownerChanged(HandoverOwner(owner))
      }
      // Without an answer nobody knows how far the script came. All of it can be repeated.
      if ["busy", "no-answer"].contains(failure.code) {
        return .unreachable(error.localizedDescription)
      }
      return .refused(error.localizedDescription)
    case .notEnabled, .codespace, .refused, .filesUnavailable, .filesDamaged, .notListed,
      .nothingToUpdate:
      return .refused(error.localizedDescription)
    }
  }

  /// The version whose `graphcode` answers: before the switch the one this Mac brought, which
  /// may not run as a daemon yet, and for a take back the one that runs.
  static func command(_ version: String) -> String {
    let script =
      "G=$HOME/.graphcode; id=$(sed -n 's/^\(version)=//p' \"$G/host-setup/state\" 2>/dev/null "
      + "| tail -n 1); f=$G/versions/$id/graphcode; "
      + "if [ -n \"$id\" ] && [ -x \"$f\" ]; then exec \"$f\" handover-call; fi; exit \(absentCode)"
    return "exec /bin/sh -c \(RemoteProjectLocation.shellQuoted(script))"
  }

  static let absentCode: Int32 = 113

  @discardableResult
  private func call(
    _ name: HandoverCall.Name, _ record: HandoverRecord, _ limit: Limit, path: String? = nil,
    body: Data = Data()
  ) async throws -> (answer: HandoverAnswer, body: Data) {
    guard let path = path ?? record.hostPath else {
      throw HandoverFailure.refused("the project's folder on the host is not known")
    }
    let request = try HandoverCall(
      name: name, id: record.id, position: record.position, project: path,
      macName: record.macName, limit: limit.there
    ).encoded(body: body)
    let argv = try location(record).sshInvocation(
      remoteCommand: Self.command(record.direction == .toHost ? "installed" : "healthy"))
    RemoteProjectLocation.prepareControlSocketDirectory()
    let result: ProcessResult
    do {
      result = try await runner.run(
        ProcessRequest(
          executable: URL(fileURLWithPath: argv[0]), arguments: Array(argv.dropFirst()),
          standardInput: request),
        timeout: limit.here)
    } catch {
      throw HandoverFailure.unreachable("the host gave no answer")
    }
    guard let answered = HandoverAnswer.read(result.standardOutput) else {
      if result.exitCode == Self.absentCode { throw Absent() }
      throw HandoverFailure.unreachable("the host gave no answer")
    }
    let reason = answered.answer.reason ?? "the host refused without a reason"
    switch answered.answer.refusal {
    case nil: return answered
    case .busy: throw HandoverFailure.unreachable(reason)
    case .thawed: throw HandoverFailure.ownerChanged(try await owner(record))
    case .over, .version, .failed: throw HandoverFailure.refused(reason)
    }
  }

  /// `call`, for what needs GraphCode to be there.
  @discardableResult
  private func need(
    _ name: HandoverCall.Name, _ record: HandoverRecord, _ limit: Limit, body: Data = Data()
  ) async throws -> (answer: HandoverAnswer, body: Data) {
    do {
      return try await call(name, record, limit, body: body)
    } catch is Absent {
      throw HandoverFailure.refused("GraphCode is not installed on the host any more")
    }
  }

  // MARK: - Looking

  func inspect(_ record: HandoverRecord) async throws -> HandoverHostState {
    // The check is behind the ramp, and taking a project back must not be.
    let check =
      record.direction == .toHost ? try await setup(record) { try await $0.check() } : nil
    if let check {
      UnfitHosts.note(check.refusal, of: try location(record), in: supportDirectory)
    }
    let answer =
      if let check { check.answer } else { try await setup(record) { try await $0.status() } }
    let (path, owner) = try await setup(record) { try await $0.record() }
    var state = HandoverHostState(
      path: path, owner: HandoverOwner(owner), hasDaemon: answer["healthy"] != nil,
      takesSettings: true, otherProjects: [])
    guard let check else { return state }
    state.startsAfterReboot = check.hasUserServices && answer["linger"] != "no"
    state.refusal = check.refusal?.explanation ?? newerVersion(there: answer["healthy"])
    guard state.refusal == nil, state.hasDaemon, let found = try await inspection(record, path)
    else { return state }
    state.otherProjects = found.otherProjects
    state.foreignGraph = found.foreignGraph
    return state
  }

  private func inspection(_ record: HandoverRecord, _ path: String) async throws
    -> HostInspection?
  {
    do {
      let body = try await call(.inspect, record, .short, path: path).body
      guard let found = try? JSONDecoder().decode(HostInspection.self, from: body),
        found.otherProjects.count <= HostInspection.mostProjects
      else { throw HandoverFailure.refused("the host's answer cannot be read") }
      return HostInspection(
        otherProjects: found.otherProjects.map(HostLinkWire.printable),
        foreignGraph: found.foreignGraph.map(HostLinkWire.printable))
    } catch is Absent {
      return nil
    }
  }

  /// A host never gets an older version than it has.
  private func newerVersion(there id: String?) -> String? {
    guard let there = id.flatMap(HostVersion.init(id:)), let here = HostVersion(files.version),
      here < there
    else { return nil }
    return "the host runs GraphCode \(there), and this Mac has \(here). Update this Mac first"
  }

  func owner(_ record: HandoverRecord) async throws -> HandoverOwner {
    HandoverOwner(try await setup(record) { try await $0.owner() })
  }

  // MARK: - Who owns the project

  func setOwner(
    _ owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID,
    _ record: HandoverRecord
  ) async throws -> Int {
    try await setup(record) {
      try await $0.setOwner(owner, expecting: number, attempt: attempt).number
    }
  }

  func raiseNumber(
    expecting number: Int, attempt: UUID, _ record: HandoverRecord
  ) async throws -> Int {
    try await setup(record) {
      try await $0.raiseNumber(
        of: record.direction.oldOwner, expecting: number, attempt: attempt
      ).number
    }
  }

  func forgetOwner(attempt: UUID, _ record: HandoverRecord) async throws {
    try await setup(record) { try await $0.removeRecord(madeBy: attempt) }
  }

  // MARK: - GraphCode on the host

  func installFiles(_ record: HandoverRecord) async throws {
    let status = try await setup(record) { try await $0.status() }
    if let newer = newerVersion(there: status["healthy"]) { throw HandoverFailure.refused(newer) }
    if !isOurs(status["installed"]) {
      _ = try await setup(record) { try await $0.install(files) }
    }
    // Without GraphCode there nobody could look before.
    guard let path = record.hostPath, let found = try await inspection(record, path) else {
      throw HandoverFailure.refused("GraphCode's files are not on the host")
    }
    if let foreign = found.foreignGraph {
      throw HandoverFailure.refused(
        "GraphCode on the host already has something of its own for this folder: \(foreign)")
    }
  }

  private func isOurs(_ id: String?) -> Bool {
    id.flatMap(HostVersion.version(ofID:)) == files.version
  }

  func startService(_ record: HandoverRecord) async throws {
    var status = try await setup(record) { try await $0.status() }
    guard let id = status["installed"], isOurs(id) else {
      throw HandoverFailure.refused("the host has files of another version of GraphCode")
    }
    if status["healthy"] != id || status["daemon_pid"] == nil {
      status = try await setup(record) { try await $0.start(id) }
    }
    if status["service"] == "detached" { onDetached(record.macName) }
    try DelegatedProjects(directory: supportDirectory)
      .setStaysConnected(true, location(record))
    await followHosts()
  }

  /// They go out by themselves on every connection. This waits for the host to confirm them.
  func sendSettings(_ record: HandoverRecord) async throws {
    let location = try location(record)
    let deadline = ContinuousClock.now + .seconds(100)
    while let missing = await missingSettings(location) {
      guard ContinuousClock.now < deadline else { throw HandoverFailure.unreachable(missing) }
      await followHosts()
      try await Task.sleep(for: .seconds(1))
    }
  }

  /// Nothing to put back: a host that had a daemon had this Mac's settings already, since only
  /// one Mac's workspace is connected to it, and any other loses its daemon with the undo.
  func restoreSettings(_ record: HandoverRecord) async throws {}

  func removeService(_ record: HandoverRecord) async throws {
    // Now, because the program that closes the attempt goes with the service.
    do { try await close(record) } catch HandoverFailure.refused {}
    do {
      let location = try location(record)
      try await leftovers.removing(location) {
        _ = try await HostSetup(location: location, runner: runner).remove()
      }
    } catch HostSetupError.failed(let failure) where failure.code == "still-owns" {
      return
    } catch let error as HostSetupError {
      throw Self.failure(error)
    }
    try DelegatedProjects(directory: supportDirectory)
      .setStaysConnected(false, location(record))
    await followHosts()
  }

  // MARK: - The project

  func freeze(_ record: HandoverRecord) async throws { try await need(.freeze, record, .medium) }
  func thaw(_ record: HandoverRecord) async throws { try await need(.thaw, record, .medium) }

  func bundle(_ record: HandoverRecord) async throws -> HandoverBundle {
    let (answer, body) = try await need(.bundle, record, .bundle)
    do {
      let bundle = try HandoverBundle(encoded: body)
      guard bundle.manifest == answer.manifest else {
        throw HandoverFailure.unreachable("the copy did not arrive whole")
      }
      try bundle.validate()
      return bundle
    } catch let error as HandoverBundle.BundleError {
      throw HandoverFailure.refused("the host's copy cannot be used: \(error)")
    }
  }

  func stage(_ bundle: HandoverBundle, _ record: HandoverRecord) async throws {
    try await need(.stage, record, .stage, body: try bundle.encoded())
  }

  func stagedManifest(_ record: HandoverRecord) async throws -> String? {
    try await need(.manifest, record, .medium).answer.manifest
  }

  func install(_ record: HandoverRecord) async throws { try await need(.install, record, .medium) }
  func putBack(_ record: HandoverRecord) async throws { try await need(.putBack, record, .medium) }
  func start(_ record: HandoverRecord) async throws { try await need(.start, record, .medium) }
  func delivered(_ record: HandoverRecord) async throws {
    try await need(.delivered, record, .short)
  }
  func letGo(_ record: HandoverRecord) async throws { try await need(.letGo, record, .short) }

  func discard(_ record: HandoverRecord) async throws { try await unlessGone(.discard, record) }
  func close(_ record: HandoverRecord) async throws { try await unlessGone(.close, record) }

  /// Without GraphCode there no call of this handover can have an effect any more.
  private func unlessGone(_ name: HandoverCall.Name, _ record: HandoverRecord) async throws {
    do { try await call(name, record, .short) } catch is Absent {}
  }
}

extension HandoverOwner {
  init(_ record: ProjectOwnership?) {
    self.init(number: record?.number ?? 0, owner: record?.owner, by: record?.attempt)
  }
}

/// `0.1.92` or `0.1.92-beta3`, in the order they come out.
struct HostVersion: Comparable, CustomStringConvertible, Sendable {
  let description: String
  private let numbers: [Int]
  private let beta: Int

  init?(_ text: String) {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false)
      .map { Int($0) }
    guard parts.count <= 2, numbers.count == 3, !numbers.contains(where: { ($0 ?? -1) < 0 })
    else { return nil }
    if parts.count == 2 {
      guard parts[1].hasPrefix("beta"), let beta = Int(parts[1].dropFirst(4)) else { return nil }
      self.beta = beta
    } else {
      beta = .max
    }
    self.numbers = numbers.compactMap { $0 }
    description = text
  }

  /// From the name `HostArchive` gives a version on the host, which ends in a digest.
  init?(id: String) {
    guard let version = Self.version(ofID: id) else { return nil }
    self.init(version)
  }

  static func version(ofID id: String) -> String? {
    guard let dash = id.lastIndex(of: "-"), id[id.index(after: dash)...].count == 8 else {
      return nil
    }
    return String(id[..<dash])
  }

  static func == (one: Self, other: Self) -> Bool {
    one.numbers == other.numbers && one.beta == other.beta
  }

  static func < (one: Self, other: Self) -> Bool {
    one.numbers == other.numbers
      ? one.beta < other.beta : one.numbers.lexicographicallyPrecedes(other.numbers)
  }
}
