import Foundation

/// Installs, starts, upgrades and removes a `graphcoded` on a Linux host, over the ssh
/// connection its loops already use.
///
/// `install` leaves the host as it was apart from the files in `~/.graphcode/versions`. The
/// first `start` belongs to the first handover: until then the host's socket path carries
/// other projects' traffic to a Mac. `start` with a newer version is the upgrade.
///
/// Only `check`, `install` and `start` need the `remoteDaemons` ramp. A host that already
/// runs its own daemon must stay repairable, removable and updatable without it.
public struct HostSetup: Sendable {
  enum Step: String, CaseIterable {
    case check, receive, start, restart, status, remove, owner, own, raise, unrecord, outbox
    case outboxTaken = "outbox-taken"
    case receiveNod = "receive-nod"

    /// Above what the script can take when each of its own waits runs out.
    var timeout: Duration {
      switch self {
      case .check, .status, .owner, .own, .raise, .unrecord, .outboxTaken: return .seconds(90)
      case .receive, .receiveNod, .outbox: return .seconds(900)
      case .start: return .seconds(420)
      case .restart, .remove: return .seconds(240)
      }
    }

    var isRamped: Bool { [.check, .receive, .start].contains(self) }
  }

  private let location: RemoteProjectLocation
  private let runner: any ProcessRunner

  public init(
    location: RemoteProjectLocation, runner: any ProcessRunner = FoundationProcessRunner()
  ) {
    self.location = location
    self.runner = runner
  }

  /// Changes nothing on the host.
  public func check() async throws -> HostCheck { try await check(updating: nil) }

  private func check(updating list: DelegatedProjects?) async throws -> HostCheck {
    HostCheck(try await run(.check, updating: list))
  }

  /// Copies the files over and has them tested there. Returns the version to `start`.
  public func install(_ files: any HostFiles) async throws -> String {
    try await install(files, updating: nil)
  }

  private func install(
    _ files: any HostFiles, updating list: DelegatedProjects?
  ) async throws -> String {
    let check = try await check(updating: list)
    guard list == nil || check.hasOurDaemon else { throw HostSetupError.nothingToUpdate }
    if let refusal = check.refusal { throw HostSetupError.refused(refusal) }
    guard let machine = check.machine else {
      throw HostSetupError.refused(.unsupportedMachine("unknown"))
    }
    let archive = try await files.archive(for: machine)
    _ = try await run(
      .receive, [archive.id, String(archive.data.count), archive.sha256], input: archive.data,
      updating: list)
    return archive.id
  }

  /// Runs an installed version as the host's daemon. If it is not healthy, the host goes
  /// back to the version before it, or to having no daemon, and this throws.
  @discardableResult
  public func start(_ id: String) async throws -> HostSetupAnswer {
    try await start(id, updating: nil)
  }

  private func start(
    _ id: String, updating list: DelegatedProjects?, replacing seen: String? = nil
  ) async throws -> HostSetupAnswer {
    guard HostArchive.isSafe(id) else { throw HostSetupError.failed(.init(code: "bad-request")) }
    return try await run(.start, [id], updating: list, replacing: seen)
  }

  /// Brings the daemon of a host in `list` to the version of `files`, with every safeguard of
  /// `install` and `start`. Not behind the ramp, since a project may have to be taken back
  /// from a host that is too old for it. It cannot set up a host: the script there looks for
  /// our daemon itself before it writes anything.
  ///
  /// `seen` is the version there that the caller compared with its own.
  @discardableResult
  public func update(
    to files: any HostFiles, listed list: DelegatedProjects = DelegatedProjects(),
    replacing seen: String? = nil
  ) async throws -> HostSetupAnswer {
    let id = try await install(files, updating: list)
    // Before the start, so that no Nod loop finds the new version without it. Without it the
    // update goes on all the same, and `HostNodSupplier` tries again.
    try? await addNod(from: files, to: id, listed: list)
    return try await start(id, updating: list, replacing: seen)
  }

  /// Puts Nod's files beside an installed version, unless they are there. The daemon does not
  /// notice. False when Nod is off on this Mac, or went off meanwhile: then nothing was put there.
  @discardableResult
  public func addNod(
    from files: any HostFiles, to id: String, listed list: DelegatedProjects = DelegatedProjects()
  ) async throws -> Bool {
    guard NodRuntimeLocator.isRampedOn else { return false }
    guard HostArchive.isSafe(id) else { throw HostSetupError.failed(.init(code: "bad-request")) }
    guard let machine = try await check(updating: list).machine else {
      throw HostSetupError.refused(.unsupportedMachine("unknown"))
    }
    let archive = try await HostNodArchive.fetch(from: files, machine: machine)
    guard NodRuntimeLocator.isRampedOn else { return false }
    _ = try await run(
      .receiveNod, [id, String(archive.data.count), archive.sha256], input: archive.data,
      updating: list)
    return true
  }

  @discardableResult
  public func restart() async throws -> HostSetupAnswer { try await run(.restart) }

  public func status() async throws -> HostSetupAnswer { try await run(.status) }

  /// Refused while the host owns a project. Sessions are never stopped.
  @discardableResult
  public func remove() async throws -> HostSetupAnswer { try await run(.remove) }

  /// Who owns the project at `location`, or nil when it was never handed over. Not behind
  /// the ramp, like taking a project back: both must work after the ramp goes off.
  public func owner() async throws -> ProjectOwnership? {
    try Self.ownership(from: try await run(.owner, [location.remotePath]))
  }

  /// The same, with the folder's real path on the host.
  func record() async throws -> (path: String, owner: ProjectOwnership?) {
    let answer = try await run(.owner, [location.remotePath])
    let owner = try Self.ownership(from: answer)
    return (answer["path"] ?? location.remotePath, owner)
  }

  /// Makes `owner` the project's owner, if `number` is still the current one (0 for a
  /// project without a record). `attempt` names one try of one person: repeating it after a
  /// lost answer succeeds, and a second Mac's does not.
  public func setOwner(
    _ owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID
  ) async throws -> ProjectOwnership {
    guard owner == .mac || RemoteDaemons.isRampedOn else { throw HostSetupError.notEnabled }
    return try await change(.own, to: owner, expecting: number, attempt: attempt)
  }

  /// Raises the number of a project that `owner` already owns, so that every request made
  /// with the old one fails. Refused when the record names another owner or number. Cannot
  /// hand a project over, so it is not behind the ramp.
  public func raiseNumber(
    of owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID
  ) async throws -> ProjectOwnership {
    try await change(.raise, to: owner, expecting: number, attempt: attempt)
  }

  private func change(
    _ step: Step, to owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID
  ) async throws -> ProjectOwnership {
    let answer = try await run(
      step, [location.remotePath, owner.rawValue, String(number), attempt.uuidString])
    guard let record = try Self.ownership(from: answer), record.owner == owner else {
      throw HostSetupError.failed(.init(code: "no-answer", answer: answer))
    }
    return record
  }

  /// Takes back the first record of a project that was in the end not handed over, if it is
  /// still the one `attempt` made. Only while no request to make the host the owner can have
  /// been sent: one still on its way would find the project as if nothing had happened.
  public func removeRecord(madeBy attempt: UUID) async throws {
    let answer = try await run(.unrecord, [location.remotePath, "1", attempt.uuidString])
    guard try Self.ownership(from: answer) == nil else {
      throw HostSetupError.failed(.init(code: "no-answer", answer: answer))
    }
  }

  /// What the removed daemon had saved for the Mac, as it is on the disk, or nil when there is
  /// nothing. Fails with `daemon-runs` while it is still there to send it.
  func outbox() async throws -> (data: Data, sha256: String)? {
    let result = try await output(.outbox)
    let answer = try Self.answer(from: result)
    guard let sha = answer["outbox"] else {
      throw HostSetupError.failed(.init(code: "no-answer", answer: answer))
    }
    if sha == "none" { return nil }
    let marker = Data("gcdata:".utf8)
    let line = result.standardOutput.split(separator: UInt8(ascii: "\n"))
      .last { $0.starts(with: marker) }
    guard let line, line.count <= Self.longestOutbox / 3 * 4 + 100,
      let data = Data(base64Encoded: line.dropFirst(marker.count)),
      GraphcodeSHA256.hex(data) == sha
    else { throw HostSetupError.failed(.init(code: "transfer-damaged", answer: answer)) }
    return (data, sha)
  }

  static let longestOutbox = 32 * 1_024 * 1_024

  /// Puts it aside, if it is still the one with `sha256`.
  func outboxTaken(_ sha256: String) async throws { _ = try await run(.outboxTaken, [sha256]) }

  static func ownership(from answer: HostSetupAnswer) throws -> ProjectOwnership? {
    guard let number = answer.number("number"), let path = answer["path"] else {
      throw HostSetupError.failed(.init(code: "no-answer", answer: answer))
    }
    if number == 0, answer["owner"] == "none" { return nil }
    guard number > 0, let owner = answer["owner"].flatMap(ProjectOwnership.Owner.init) else {
      throw HostSetupError.failed(.init(code: "damaged-record", answer: answer))
    }
    let attempt = answer["by"].flatMap(UUID.init(uuidString:))
    // Scripts from before the attempt was named send no such line.
    guard attempt != nil || answer.values["by"] == nil else {
      throw HostSetupError.failed(.init(code: "damaged-record", answer: answer))
    }
    return ProjectOwnership(number: number, owner: owner, path: path, attempt: attempt)
  }

  private func run(
    _ step: Step, _ arguments: [String] = [], input: Data? = nil,
    updating list: DelegatedProjects? = nil, replacing seen: String? = nil
  ) async throws -> HostSetupAnswer {
    try Self.answer(
      from: try await output(step, arguments, input: input, updating: list, replacing: seen))
  }

  private func output(
    _ step: Step, _ arguments: [String] = [], input: Data? = nil,
    updating list: DelegatedProjects? = nil, replacing seen: String? = nil
  ) async throws -> ProcessResult {
    var arguments = arguments
    if let list {
      guard list.lists(location) == true else { throw HostSetupError.notListed }
      if step != .check { arguments.append("update") }
      if let seen { arguments.append(seen) }
    } else if step.isRamped, !RemoteDaemons.isRampedOn {
      throw HostSetupError.notEnabled
    }
    guard !location.isCodespace else { throw HostSetupError.codespace }
    let argv = location.sshInvocation(
      remoteCommand: HostSetupScript.command([step.rawValue] + arguments))
    RemoteProjectLocation.prepareControlSocketDirectory()
    do {
      return try await runner.run(
        ProcessRequest(
          executable: URL(fileURLWithPath: argv[0]), arguments: Array(argv.dropFirst()),
          standardInput: input ?? Data()),
        timeout: step.timeout)
    } catch ProcessRunnerError.timedOut {
      throw HostSetupError.timedOut(step.rawValue)
    } catch {
      throw HostSetupError.unreachable(String(describing: error))
    }
  }

  static func answer(from result: ProcessResult) throws -> HostSetupAnswer {
    let answer = HostSetupAnswer(result.standardOutput)
    if result.exitCode == 0, answer.isDone { return answer }
    if let code = answer["error"] {
      throw HostSetupError.failed(.init(code: code, detail: answer["detail"], answer: answer))
    }
    let last = String(decoding: result.standardError, as: UTF8.self)
      .split(whereSeparator: \.isNewline).last.map { String($0.prefix(300)) }
    if result.exitCode == 255 {
      throw HostSetupError.unreachable(last ?? "ssh exited 255")
    }
    throw HostSetupError.failed(.init(code: "no-answer", detail: last, answer: answer))
  }
}

public enum HostSetupError: Error, Equatable, LocalizedError {
  public struct Failure: Equatable, Sendable {
    public var code: String
    public var detail: String?
    /// What else the host said, such as the sessions it counted.
    public var answer: HostSetupAnswer?
  }

  case notEnabled
  case notListed
  case nothingToUpdate
  case codespace
  case refused(HostRefusal)
  case filesUnavailable(String)
  case filesDamaged(String)
  case unreachable(String)
  case timedOut(String)
  case failed(Failure)

  public var errorDescription: String? {
    switch self {
    case .notEnabled: return "Remote daemons are not turned on in this version of GraphCode."
    case .notListed:
      return "This Mac has no project on a GraphCode daemon there, so it does not update the host."
    case .nothingToUpdate:
      return "GraphCode's daemon is not installed on the host. Nothing was changed there."
    case .codespace: return "GraphCode cannot set up its own daemon in a codespace."
    case .refused(let refusal):
      return "Nothing was changed on the host. \(refusal.explanation)"
    case .filesUnavailable(let detail): return "Couldn't get the Linux files: \(detail)."
    case .filesDamaged(let name):
      return "\(name) does not match its checksum. Nothing was sent to the host. Try again."
    case .unreachable(let detail): return "Couldn't reach the host: \(detail)"
    case .timedOut(let step):
      return "The host did not finish the step \"\(step)\" in time. It is safe to try again."
    case .failed(let failure): return failure.explanation
    }
  }
}

extension HostSetupError.Failure {
  var explanation: String {
    let reason = detail.map { " The host said: \($0)" } ?? ""
    switch code {
    case "nothing-to-update":
      return "GraphCode's daemon is not installed on the host. Nothing was changed there."
    case "busy": return "Another setup is running on the host. Try again when it is done."
    case "not-writable": return "A file on the host could not be written.\(reason)"
    case "disk-full": return "The host ran out of disk space. Nothing was installed."
    case "transfer-cut", "transfer-damaged", "bad-archive":
      return "The files did not arrive whole. Nothing was installed. Try again.\(reason)"
    case "does-not-run":
      return "The new daemon does not run on this host. Nothing was installed.\(reason)"
    case "damaged-install":
      return "The files of the running version were changed on the host. Install another version."
    case "version-changed":
      return "The host got another version in the meantime. Nothing was started. Look again."
    case "not-installed": return "That version is not installed on the host, or is damaged."
    case "foreign-daemon", "foreign-unit":
      return "The host has a graphcoded that GraphCode did not install. Remove it first.\(reason)"
    case "zmx-broken": return "zmx on the host does not answer. Repair or remove it first.\(reason)"
    case "login-shell":
      return "The host's login shell gave no answer within 20 seconds. Check its startup files."
    case "did-not-start":
      return "The daemon did not start. The host is back to having none.\(reason)"
    case "undo-failed":
      return "The daemon did not start, and setup could not undo everything it had changed. "
        + "Remove GraphCode's daemon from the host, then try again.\(reason)"
    case "nod-disk-full":
      return "The host has too little disk space for GraphCode Nod. Everything else there "
        + "works.\(reason)"
    case "nod-does-not-run":
      return "GraphCode Nod does not run on this host. Everything else there works.\(reason)"
    case "went-back":
      return "The new version did not start. The host is back on the one before.\(reason)"
    case "nothing-runs":
      return "No daemon is running on the host. Its sessions still are. Try to restart it.\(reason)"
    case "not-running": return "The host has no daemon of its own to restart."
    case "still-owns":
      return "The host still owns a project. Take every project back first.\(reason)"
    case "no-project": return "The project's folder is not on the host."
    case "owner-changed":
      return "The project changed owner in the meantime. Look at it again before you go on."
    case "damaged-record":
      return "The host's record of who owns the project is damaged. Nobody may run it until it "
        + "is repaired.\(reason)"
    case "could-not-stop": return "The host's daemon could not be stopped. Nothing was removed."
    case "no-answer": return "The host did not run the setup script.\(reason)"
    default: return "Setup on the host failed (\(code)).\(reason)"
    }
  }
}
