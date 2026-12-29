import Foundation

/// Keeps this version's checked Linux files in the support folder, and fetches them before a
/// handover needs them, once an ssh host is connected.
///
/// What it does early is silent and never waited for: a handover that finds nothing here
/// downloads as if this did not exist. Without the ramp it only passes requests on.
public actor HostFileCache: HostFiles {
  static let retryAfter: TimeInterval = 3_600
  static let retryWhenTooSlowAfter: TimeInterval = 86_400
  static let neededBytes: Int64 = 1_000_000_000

  private enum Host {
    case runs(HostCheck.Machine)
    case unsuitable
  }

  private struct Download {
    let id = UUID()
    let task: Task<HostArchive, any Error>
    let isEarly: Bool
    /// Nobody waits for it, so a handover to another processor may end it.
    var mayBeStopped: Bool
  }

  public nonisolated let version: String
  private nonisolated let isRelease: Bool
  private let files: any HostFiles
  private let folder: HostFileFolder
  private let supportDirectory: URL
  private let runner: any ProcessRunner
  private let settling: Duration
  private let now: @Sendable () -> Date
  private let freeBytes: @Sendable () -> Int64?
  private let log: @Sendable ([(String, String)]) -> Void

  private var hosts: [String: Host] = [:]
  private var asked: [String: Date] = [:]
  private var tried: [HostCheck.Machine: Date] = [:]
  private var downloads: [HostCheck.Machine: Download] = [:]
  private var waiting: Set<HostCheck.Machine> = []

  public init(version: String, supportDirectory: URL = SupportDirectory.url) {
    self.init(
      version: version, supportDirectory: supportDirectory, runner: FoundationProcessRunner())
  }

  /// `settling` lets the project's own dials come first, so that ours uses their connection.
  init(
    version: String, supportDirectory: URL, runner: any ProcessRunner,
    settling: Duration = .seconds(30), now: @escaping @Sendable () -> Date = { Date() },
    freeBytes: (@Sendable () -> Int64?)? = nil,
    log: @escaping @Sendable ([(String, String)]) -> Void = {
      DaemonLog.shared.record("host_files", $0)
    }
  ) {
    self.version = version
    isRelease = ReleaseHostFiles.url(of: "SHA256SUMS", version: version) != nil
    files = ReleaseHostFiles(version: version, runner: runner)
    self.supportDirectory = supportDirectory
    folder = HostFileFolder(
      url: supportDirectory.appendingPathComponent("linux-files", isDirectory: true),
      version: version)
    self.runner = runner
    self.settling = settling
    self.now = now
    self.freeBytes =
      freeBytes ?? {
        let volume = try? FileManager.default.attributesOfFileSystem(
          forPath: supportDirectory.path)
        return (volume?[.systemFreeSize] as? NSNumber)?.int64Value
      }
    self.log = log
  }

  public func contents(of name: String) async throws -> Data {
    try await files.contents(of: name)
  }

  // MARK: - Before anybody asks

  /// Returns at once. Changes nothing on the host.
  public nonisolated func connected(_ location: RemoteProjectLocation) {
    guard RemoteDaemons.isRampedOn, !location.isCodespace, isRelease else { return }
    Task(priority: .utility) { await self.prepare(for: location) }
  }

  func prepare(for location: RemoteProjectLocation) async {
    let name = location.authority
    if hosts[name] == nil {
      guard !isRecent(asked[name]) else { return }
      asked[name] = now()
      try? await Task.sleep(for: settling)
      guard RemoteDaemons.isRampedOn else { return }
      do {
        hosts[name] = try await ask(location)
      } catch {
        // What ssh says names the host.
        report(nil, "the host did not say what it is")
        return
      }
    }
    if case .runs(let machine)? = hosts[name] { fetchEarly(machine) }
  }

  /// The same words as in `HostSetupScript`.
  private static let glibc =
    "echo gc:glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc //p'); "

  private func ask(_ location: RemoteProjectLocation) async throws -> Host {
    let asksForNod = NodRuntimeLocator.isRampedOn
    let script =
      "echo gc:system=$(uname -s); echo gc:machine=$(uname -m); "
      + (asksForNod ? Self.glibc : "") + "echo gc:done=yes"
    let argv = location.sshInvocation(
      remoteCommand: "exec /bin/sh -c " + RemoteProjectLocation.shellQuoted(script))
    RemoteProjectLocation.prepareControlSocketDirectory()
    let result = try await runner.run(
      ProcessRequest(
        executable: URL(fileURLWithPath: argv[0]), arguments: Array(argv.dropFirst()),
        standardInput: Data()),
      timeout: .seconds(60))
    let answer = try HostSetup.answer(from: result)
    if asksForNod {
      UnfitHosts.note(HostCheck(answer).refusal, of: location, in: supportDirectory)
    }
    guard answer["system"] == "Linux", let machine = HostCheck(answer).machine else {
      return .unsuitable
    }
    return .runs(machine)
  }

  /// No suspension from the look at `downloads` to the start, so that two never run at once.
  private func fetchEarly(_ machine: HostCheck.Machine) {
    guard RemoteDaemons.isRampedOn else { return }
    guard downloads.isEmpty else {
      waiting.insert(machine)
      return
    }
    folder.removeLeftovers(at: now())
    guard folder.archives(for: machine).isEmpty, !isRecent(tried[machine]),
      !isRecent(folder.lastTry(for: machine)),
      !isRecent(folder.lastTry(for: machine, tooSlow: true), Self.retryWhenTooSlowAfter)
    else { return }
    tried[machine] = now()
    do {
      try folder.noteTry(for: machine, at: now())
    } catch {
      report(machine, Self.reason(error))
      return
    }
    guard hasRoom else {
      report(machine, "less than 1 GB is free")
      return
    }
    start(machine, isEarly: true)
  }

  private var hasRoom: Bool { (freeBytes() ?? 0) >= Self.neededBytes }

  /// A time that lies ahead came from a clock that was wrong.
  private func isRecent(_ date: Date?, _ wait: TimeInterval = retryAfter) -> Bool {
    date.map { (0..<wait).contains(now().timeIntervalSince($0)) } ?? false
  }

  private func report(_ machine: HostCheck.Machine?, _ reason: String) {
    log([
      ("version", version), ("processor", machine?.rawValue ?? "unknown"), ("reason", reason),
    ])
  }

  /// Without what curl or the system say in words: that can name a proxy or a person's folder.
  static func reason(_ error: any Error) -> String {
    guard let error = error as? HostSetupError else {
      let error = error as NSError
      return "\(error.domain) \(error.code)"
    }
    if case .filesUnavailable(let detail) = error, detail.hasPrefix("curl: ("),
      let end = detail.firstIndex(of: ")")
    {
      return String(detail[...end])
    }
    return error.localizedDescription
  }

  // MARK: - For a handover

  public func archive(for machine: HostCheck.Machine) async throws -> HostArchive {
    guard RemoteDaemons.isRampedOn, isRelease else {
      return try await HostArchive.fetch(from: files, machine: machine)
    }
    if let kept = await folder.checkedArchive(for: machine) { return kept }
    if let early = downloads[machine], early.isEarly {
      downloads[machine]?.mayBeStopped = false
      if let archive = try? await Self.outcome(of: early.task) { return archive }
      try Task.checkCancellation()
    }
    for (other, download) in downloads where other != machine && download.mayBeStopped {
      download.task.cancel()
    }
    let download = downloads[machine] ?? start(machine, isEarly: false)
    return try await Self.outcome(of: download.task)
  }

  /// Being cancelled ends the wait, not the download: somebody else may wait for it too.
  private static func outcome(
    of task: Task<HostArchive, any Error>
  ) async throws -> HostArchive {
    let relay = DeadlineRelay<Result<HostArchive, any Error>>()
    Task { await relay.settle(await task.result) }
    return try await withTaskCancellationHandler {
      guard let result = await relay.wait() else { throw CancellationError() }
      return try result.get()
    } onCancel: {
      Task { await relay.settle(nil) }
    }
  }

  // MARK: - Downloads

  @discardableResult
  private func start(_ machine: HostCheck.Machine, isEarly: Bool) -> Download {
    let task = Task(priority: isEarly ? .utility : nil) {
      try await self.download(machine, isEarly: isEarly)
    }
    let download = Download(task: task, isEarly: isEarly, mayBeStopped: isEarly)
    downloads[machine] = download
    return download
  }

  private func download(
    _ machine: HostCheck.Machine, isEarly: Bool
  ) async throws -> HostArchive {
    defer {
      downloads[machine] = nil
      if downloads.isEmpty, let next = waiting.popFirst() { fetchEarly(next) }
    }
    do {
      let archive = try await HostArchive.fetch(from: files, machine: machine)
      try Task.checkCancellation()
      if hasRoom {
        do {
          try await folder.keep(archive, for: machine)
          folder.removeLeftovers(at: now())
        } catch {
          report(machine, Self.reason(error))
        }
      }
      return archive
    } catch {
      if isEarly, Task.isCancelled {
        // Stopped for a handover, which is no failure: again once that has its files.
        tried[machine] = nil
        folder.forgetTry(for: machine)
        waiting.insert(machine)
      } else if isEarly {
        if error as? HostSetupError == ReleaseHostFiles.tooSlow {
          try? folder.noteTry(for: machine, at: now(), tooSlow: true)
        }
        report(machine, Self.reason(error))
      }
      throw error
    }
  }
}

/// The folder behind `HostFileCache`. It only ever deletes regular files whose names are
/// exactly as it writes them.
struct HostFileFolder: Sendable {
  /// `graphcode-linux-MACHINE-VERSION-SHA256.tar.gz`, the same with `.PID.UUID.partial` while
  /// that process writes it, and `graphcode-linux-MACHINE-VERSION.tried`, whose date is the last try.
  struct Name {
    enum Kind: Equatable {
      case archive(sha256: String)
      case partial(writer: Int32)
      case tried
    }
    let machine: HostCheck.Machine
    let version: String
    let kind: Kind

    init?(_ name: String) {
      let start = "graphcode-linux-"
      guard name.hasPrefix(start) else { return nil }
      var rest = name.dropFirst(start.count)
      guard
        let machine = [HostCheck.Machine.x8664, .arm64].first(where: {
          rest.hasPrefix($0.rawValue + "-")
        })
      else { return nil }
      rest = rest.dropFirst(machine.rawValue.count + 1)
      var writer: Int32?
      if rest.hasSuffix(".partial") {
        rest = rest.dropLast(".partial".count)
        guard rest.count > 37, UUID(uuidString: String(rest.suffix(36))) != nil else { return nil }
        rest = rest.dropLast(36)
        guard rest.last == "." else { return nil }
        rest = rest.dropLast()
        guard let dot = rest.lastIndex(of: "."), let pid = Int32(rest[rest.index(after: dot)...]),
          pid > 0
        else { return nil }
        writer = pid
        rest = rest[..<dot]
      }
      let kind: Kind
      if writer == nil, rest.hasSuffix(".tried") {
        rest = rest.dropLast(".tried".count)
        kind = .tried
      } else {
        guard rest.hasSuffix(".tar.gz") else { return nil }
        rest = rest.dropLast(".tar.gz".count)
        let sha256 = String(rest.suffix(64))
        guard sha256.count == 64, sha256.allSatisfy({ "0123456789abcdef".contains($0) })
        else { return nil }
        rest = rest.dropLast(64)
        guard rest.last == "-" else { return nil }
        rest = rest.dropLast()
        kind = writer.map { .partial(writer: $0) } ?? .archive(sha256: sha256)
      }
      guard ReleaseHostFiles.url(of: name, version: String(rest)) != nil else { return nil }
      self.machine = machine
      version = String(rest)
      self.kind = kind
    }
  }

  let url: URL
  let version: String
  var readBack: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }

  /// Off the caller's actor, because it reads and hashes the whole file. What does not match
  /// is deleted.
  func checkedArchive(for machine: HostCheck.Machine) async -> HostArchive? {
    for (file, sha256) in archives(for: machine) {
      guard let data = try? Data(contentsOf: file) else { continue }
      if GraphcodeSHA256.hex(data) == sha256,
        let archive = HostArchive(version: version, sha256: sha256, data: data)
      {
        return archive
      }
      try? FileManager.default.removeItem(at: file)
    }
    return nil
  }

  /// Renamed only once it reads back as what was checked, so a file with the final name is
  /// whole, also for another daemon that writes the same one.
  func keep(_ archive: HostArchive, for machine: HostCheck.Machine) async throws {
    let files = FileManager.default
    try files.createDirectory(at: url, withIntermediateDirectories: true)
    let file = url.appendingPathComponent(
      "graphcode-linux-\(machine.rawValue)-\(version)-\(archive.sha256).tar.gz")
    let partial = file.appendingPathExtension(
      "\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString).partial")
    defer { try? files.removeItem(at: partial) }
    try archive.data.write(to: partial)
    guard try readBack(partial) == archive.data else {
      throw HostSetupError.filesDamaged(file.lastPathComponent)
    }
    do {
      try files.moveItem(at: partial, to: file)
    } catch {
      guard files.fileExists(atPath: file.path) else { throw error }
    }
  }

  func archives(for machine: HostCheck.Machine) -> [(file: URL, sha256: String)] {
    ours().compactMap { file, name, _ in
      guard name.machine == machine, name.version == version,
        case .archive(let sha256) = name.kind
      else { return nil }
      return (file, sha256)
    }
  }

  /// With `tooSlow`, only a try that `noteTry` marked so.
  func lastTry(for machine: HostCheck.Machine, tooSlow: Bool = false) -> Date? {
    ours().first { file, name, _ in
      name.machine == machine && name.version == version && name.kind == .tried
        && (!tooSlow || (try? Data(contentsOf: file)) == Self.slowMark)
    }?.date
  }

  private static let slowMark = Data("too slow".utf8)

  func noteTry(for machine: HostCheck.Machine, at date: Date, tooSlow: Bool = false) throws {
    let files = FileManager.default
    try files.createDirectory(at: url, withIntermediateDirectories: true)
    let file = url.appendingPathComponent(
      "graphcode-linux-\(machine.rawValue)-\(version).tried")
    try (tooSlow ? Self.slowMark : Data()).write(to: file)
    try files.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
  }

  func forgetTry(for machine: HostCheck.Machine) {
    for (file, name, _) in ours()
    where name.machine == machine && name.version == version && name.kind == .tried {
      try? FileManager.default.removeItem(at: file)
    }
  }

  /// Other versions, and what a daemon that is gone left half written.
  func removeLeftovers(at date: Date) {
    for (file, name, modified) in ours() {
      let isLeftover: Bool
      if case .partial(let writer) = name.kind {
        isLeftover =
          date.timeIntervalSince(modified) >= HostFileCache.retryAfter && !Self.isRunning(writer)
      } else {
        isLeftover = name.version != version
      }
      if isLeftover { try? FileManager.default.removeItem(at: file) }
    }
  }

  private static func isRunning(_ pid: Int32) -> Bool {
    #if os(Windows)
      return true
    #else
      return kill(pid, 0) == 0 || errno != ESRCH
    #endif
  }

  private func ours() -> [(file: URL, name: Name, date: Date)] {
    let files = FileManager.default
    let names = (try? files.contentsOfDirectory(atPath: url.path)) ?? []
    return names.sorted().compactMap { text in
      let file = url.appendingPathComponent(text)
      guard let name = Name(text),
        let attributes = try? files.attributesOfItem(atPath: file.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        let date = attributes[.modificationDate] as? Date
      else { return nil }
      return (file, name, date)
    }
  }
}
