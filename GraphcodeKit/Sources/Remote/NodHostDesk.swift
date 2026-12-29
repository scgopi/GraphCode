import Foundation

/// Answers, on a host, what the Mac asks of one Nod loop: a part of its log, a command for its
/// runtime, a file for a message, its card. The registry has checked that the loop is one of
/// the project's.
actor NodHostDesk {
  struct Refusal: Error, Equatable {
    let reason: String
  }

  typealias Deliver =
    @Sendable (NodCommand, _ socketPath: String) async -> Result<Void, NodControlClient.Failure>

  private struct Taken: Codable {
    var id: UUID
    /// `nil` from before it is carried out until its outcome is known.
    var outcome: NodHostAnswer.Outcome?
  }

  static let ledgerName = "from-mac.json"
  private static let mostTaken = 200

  private let directory: URL
  private let deliver: Deliver

  init(
    directory: URL,
    deliver: @escaping Deliver = { command, socketPath in
      await NodControlClient.send(command, socketPath: socketPath, timeout: 5)
    }
  ) {
    self.directory = directory
    self.deliver = deliver
  }

  func answer(
    _ request: NodHostRequest, about node: UUID, in projectPath: String
  ) async throws -> NodHostAnswer {
    let state = directory.appendingPathComponent("nod", isDirectory: true)
      .appendingPathComponent(node.uuidString, isDirectory: true)
    switch request {
    case .events(let log, let at): return try Self.events(in: state, log: log, at: at)
    case .command(let id, let command, let keep):
      return .command(
        try await carryOut(command, id: id, keep: keep, in: state, projectPath))
    case .file(let id, let name, let at, let data, let isLast):
      return .file(
        path: try Self.keep(data, of: id, name: name, at: at, isLast: isLast, in: state))
    case .card:
      let log = state.appendingPathComponent(NodProtocol.eventsFileName)
      return .card(NodSessionFold(records: NodSessionLog.records(inLogAt: log)).cardState)
    }
  }

  // MARK: - The log

  /// Bytes, not records: the reader puts a record together that was cut between two answers or
  /// is still being written. Its place in the log is what makes nothing come twice.
  private static func events(in state: URL, log: Data?, at: Int) throws -> NodHostAnswer {
    let file = state.appendingPathComponent(NodProtocol.eventsFileName)
    guard let handle = try? FileHandle(forReadingFrom: file) else {
      return .events(log: nil, at: 0, data: Data(), size: 0)
    }
    defer { try? handle.close() }
    let size = Int(try handle.seekToEnd())
    try handle.seek(toOffset: 0)
    // Its first record says when it began, which no other log's does.
    let head = try handle.read(upToCount: NodHostLimits.logName) ?? Data()
    let isNamed =
      head.count == NodHostLimits.logName || head.contains(UInt8(ascii: "\n"))
    guard isNamed else { return .events(log: nil, at: 0, data: Data(), size: size) }
    let name = Data(head.prefix { $0 != UInt8(ascii: "\n") })
    let start = name == log && (0...size).contains(at) ? at : 0
    try handle.seek(toOffset: UInt64(start))
    let data = try handle.read(upToCount: NodHostLimits.piece) ?? Data()
    return .events(log: name, at: start, data: data, size: size)
  }

  // MARK: - Commands

  private func carryOut(
    _ command: NodCommand, id: UUID, keep: [String], in state: URL, _ projectPath: String
  ) async throws -> NodHostAnswer.Outcome {
    guard try NodProtocol.makeEncoder().encode(command).count <= NodHostLimits.command else {
      throw Refusal(reason: "this is too long for one message")
    }
    let ledger = state.appendingPathComponent(Self.ledgerName)
    var taken = try Self.taken(in: ledger)
    if let earlier = taken.first(where: { $0.id == id }) { return earlier.outcome ?? .unknown }
    let socket = state.appendingPathComponent(NodProtocol.controlSocketName).path
    guard FileManager.default.fileExists(atPath: socket) else { return .notRunning }
    // On the disk before it is carried out: a daemon that is killed now does not do it twice.
    taken.append(Taken(id: id))
    try Self.save(taken, in: ledger)

    let outcome: NodHostAnswer.Outcome?
    switch await deliver(command, socket) {
    case .success: outcome = .done
    case .failure(.refused(let reason)): outcome = .refused(reason)
    case .failure(.unreachable): outcome = .notRunning
    case .failure(.malformedReply): outcome = nil
    }
    taken = try Self.taken(in: ledger)
    if outcome == .notRunning {
      taken.removeAll { $0.id == id }
    } else if let index = taken.firstIndex(where: { $0.id == id }) {
      taken[index].outcome = outcome
    }
    try? Self.save(taken, in: ledger)
    if outcome == .done { allow(keep, after: command, in: projectPath) }
    return outcome ?? .unknown
  }

  private static func taken(in ledger: URL) throws -> [Taken] {
    guard FileManager.default.fileExists(atPath: ledger.path) else { return [] }
    // Unreadable is not the same as empty: a command could be carried out again.
    return try JSONDecoder().decode([Taken].self, from: Data(contentsOf: ledger))
  }

  private static func save(_ taken: [Taken], in ledger: URL) throws {
    try DurableFile.replace(ledger, with: JSONEncoder().encode(taken.suffix(mostTaken)))
  }

  /// The host's own list, by the host's own name of the project.
  private func allow(_ patterns: [String], after command: NodCommand, in projectPath: String) {
    guard case .resolvePermission(let answer) = command, answer.decision == .alwaysAllow,
      !patterns.isEmpty
    else { return }
    let file = directory.appendingPathComponent("settings.json")
    var settings = GraphcodeSettingsStore.loadOwn(from: file)
    var hasChanged = false
    for pattern in patterns
    where settings.nod.addAllowlistPattern(pattern, project: projectPath) {
      hasChanged = true
    }
    if hasChanged { GraphcodeSettingsStore.save(settings, to: file) }
  }

  // MARK: - Files

  private static func keep(
    _ data: Data, of id: UUID, name: String, at: Int, isLast: Bool, in state: URL
  ) throws -> String? {
    guard data.count <= NodHostLimits.piece, at >= 0, at <= NodHostLimits.file - data.count
    else { throw Refusal(reason: "files over 20 MB cannot be sent") }
    let manager = FileManager.default
    let folder = state.appendingPathComponent("attachments", isDirectory: true)
    try manager.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let whole = folder.appendingPathComponent("\(id.uuidString.prefix(8))-\(fileName(name))")
    let part = folder.appendingPathComponent(".\(id.uuidString).part")
    if at == 0, !manager.fileExists(atPath: part.path) {
      let used = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
        .reduce(0) { $0 + size(of: $1) }
      guard (used ?? 0) + NodHostLimits.file <= NodHostLimits.files else {
        throw Refusal(
          reason: "this loop has been sent 1 GB of files, which is the most it can keep")
      }
      if !isLast || !manager.fileExists(atPath: whole.path) {
        try Data().write(to: part, options: .withoutOverwriting)
      }
    }
    guard manager.fileExists(atPath: part.path) else {
      // The answer to its last piece was lost.
      if isLast, manager.fileExists(atPath: whole.path), size(of: whole) == at + data.count {
        return whole.path
      }
      throw Refusal(reason: "the beginning of \(fileName(name)) is missing")
    }
    let handle = try FileHandle(forUpdating: part)
    defer { try? handle.close() }
    guard at <= Int(try handle.seekToEnd()) else {
      throw Refusal(reason: "a part of \(fileName(name)) is missing")
    }
    try handle.truncate(atOffset: UInt64(at))
    try handle.seek(toOffset: UInt64(at))
    try handle.write(contentsOf: data)
    guard isLast else { return nil }
    try? manager.removeItem(at: whole)
    try manager.moveItem(at: part, to: whole)
    return whole.path
  }

  /// Only a name, whatever was sent as one.
  static func fileName(_ name: String) -> String {
    let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
    let plain = String(
      String.UnicodeScalarView(
        last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
    let shown = plain.drop { $0 == "." || $0 == "-" || $0 == " " }
    guard !shown.isEmpty else { return "file" }
    // The end of the name says what kind of file it is. A name may have 255 bytes.
    var short = String(shown.suffix(80))
    while short.utf8.count > 200 { short.removeFirst() }
    return short
  }

  private static func size(of file: URL) -> Int {
    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
    return (attributes?[.size] as? NSNumber)?.intValue ?? 0
  }
}
