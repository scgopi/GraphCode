import Foundation

/// What became of one attempt to hand a relayed command to another machine.
public enum RelayReply: Equatable, Sendable {
  /// The receiver holds the command's result on its disk.
  case applied
  /// The receiver will never apply it: the loop is gone, the text is empty.
  case refused(String)
  /// Not now, for a reason that may pass. The command stays saved.
  case retryLater(String)
  /// No answer. It may have been applied; the retry carries the same id.
  case unreachable
}

/// The messages and posts waiting for one host, on this machine's disk.
///
/// `save` returns once the command is on the disk, and it stays there until the host answers
/// for it. To keep the order, everything that may be saved goes through here even while the
/// host is online: save it, then `drain`.
public actor RelayOutbox {
  public static let maxItems = 1_000
  public static let maxBytes = 8 * 1_024 * 1_024
  /// Room for the envelope a command travels in, inside one v2 frame.
  static let maxCommandBytes = FramedMessageIO.v2MaxPayloadBytes - 4_096
  static let compactionSlack = 256

  public nonisolated let host: String
  /// Set when the file was damaged. See `RelayJournal`.
  public nonisolated let damage: String?

  private struct Item {
    let command: RelayedCommand
    let bytes: Int
  }

  private enum Record: Codable {
    case saved(RelayedCommand)
    case settled(UUID)
  }

  /// Order holds within a lane. A lane is a whole project, so a post and a message to one of
  /// the project's loops cannot pass each other either.
  private struct Lane: Hashable {
    let origin: String
    let projectPath: String

    init(_ command: RelayedCommand) {
      origin = command.origin
      projectPath = command.projectPath
    }
  }

  private var journal: RelayJournal<Record>
  private var items: [Item] = []
  private var bytes = 0
  private var isDraining = false
  private var drainAgain = false

  public init(host: String, directory: URL) throws {
    try self.init(host: host, directory: directory, append: nil, replace: nil)
  }

  init(
    host: String, directory: URL,
    append: ((Data, URL) throws -> Void)?, replace: ((URL, Data) throws -> Void)?
  ) throws {
    let name = "outbox-\(GraphcodeSHA256.hex(Data(host.utf8))).log"
    var files = RelayJournal<Record>.Files()
    if let append { files.append = append }
    if let replace { files.replace = replace }
    let opened = try RelayJournal<Record>.open(
      directory.appendingPathComponent(name), files: files)
    self.host = host
    journal = opened.journal
    damage = opened.journal.damage
    for command in Self.waiting(in: opened.records) {
      let size = try JSONEncoder().encode(command).count
      items.append(Item(command: command, bytes: size))
      bytes += size
    }
  }

  public var waiting: [RelayedCommand] { items.map(\.command) }

  private static func waiting(in records: [Record]) -> [RelayedCommand] {
    var settled: Set<UUID> = []
    var saved: Set<UUID> = []
    for case .settled(let id) in records { settled.insert(id) }
    return records.compactMap { record in
      guard case .saved(let command) = record, !settled.contains(command.id),
        saved.insert(command.id).inserted
      else { return nil }
      return command
    }
  }

  /// Whether it can have come from `save`. A file of another machine can hold anything.
  static func saves(_ command: RelayedCommand) -> Bool {
    guard command.command.maySaveForLater, let data = try? JSONEncoder().encode(command) else {
      return false
    }
    return data.count <= maxCommandBytes
  }

  /// As `save` writes it.
  static func line(saving command: RelayedCommand) throws -> Data {
    try RelayJournal.encode(Record.saved(command))
  }

  /// What waits in the file of another machine's outbox, and how many of its lines cannot be
  /// read. A last line that was never finished is one of them.
  static func waiting(in file: Data) -> (commands: [RelayedCommand], unreadable: Int) {
    let (records, unreadable, isUnfinished) = RelayJournal<Record>.parse(file)
    return (waiting(in: records), unreadable + (isUnfinished ? 1 : 0))
  }

  public func save(_ command: RelayedCommand) throws {
    try command.validated()
    guard command.command.maySaveForLater else { throw SaveError.notSaveable(host: host) }
    guard !items.contains(where: { $0.command.id == command.id }) else { return }
    let size = try JSONEncoder().encode(command).count
    guard size <= Self.maxCommandBytes else {
      throw SaveError.tooLarge(bytes: size, limit: Self.maxCommandBytes)
    }
    guard items.count < Self.maxItems, bytes + size <= Self.maxBytes else {
      throw SaveError.full(host: host, waiting: items.count)
    }
    do {
      try write(.saved(command))
    } catch {
      throw journal.isTorn
        ? SaveError.mayBeWritten(host: host, reason: "\(error)")
        : SaveError.notWritten(host: host, reason: "\(error)")
    }
    items.append(Item(command: command, bytes: size))
    bytes += size
  }

  /// A failed append can leave its record behind. The file is written again without it, so
  /// that a message its sender was told is not sent does not go out after a restart.
  private func write(_ record: Record) throws {
    if journal.isTorn { try rewriteJournal() }
    do {
      try journal.append(record)
    } catch {
      try? rewriteJournal()
      throw error
    }
  }

  private func rewriteJournal() throws {
    try journal.rewrite(items.map { .saved($0.command) })
  }

  /// Sends what is waiting, oldest first, one at a time.
  ///
  /// A host that does not answer ends the pass. One that asks for a command to be retried
  /// holds up that command's lane only. `onRefused` hears of a command the host will never
  /// apply before it leaves the outbox, so a crash between the two repeats the news rather
  /// than losing it.
  public func drain(
    deadline: Duration = .seconds(60),
    send: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @Sendable (RelayedCommand, String) async -> Void
  ) async {
    guard !isDraining else {
      drainAgain = true
      return
    }
    isDraining = true
    defer { isDraining = false }
    repeat {
      drainAgain = false
      guard await drainOnce(deadline: deadline, send: send, onRefused: onRefused) else { return }
    } while drainAgain
  }

  private func drainOnce(
    deadline: Duration,
    send: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @Sendable (RelayedCommand, String) async -> Void
  ) async -> Bool {
    var held: Set<Lane> = []
    while let item = items.first(where: { !held.contains(Lane($0.command)) }) {
      let command = item.command
      switch await withDeadline(deadline, { await send(command) }) ?? .unreachable {
      case .applied:
        guard settle(command.id) else { return false }
      case .refused(let reason):
        await onRefused(command, reason)
        guard settle(command.id) else { return false }
      case .retryLater:
        held.insert(Lane(command))
      case .unreachable:
        return false
      }
    }
    return true
  }

  /// Drops what waits for one project. `onDropped` hears of each before it goes, as in `drain`.
  public func discard(
    projectPath: String, onDropped: @Sendable (RelayedCommand) async -> Void
  ) async {
    for item in items where item.command.projectPath == projectPath {
      await onDropped(item.command)
      guard settle(item.command.id) else { return }
    }
  }

  /// Not written down, the command stays: the host knows its id and will not apply it twice.
  private func settle(_ id: UUID) -> Bool {
    guard let index = items.firstIndex(where: { $0.command.id == id }) else { return true }
    do {
      try write(.settled(id))
    } catch {
      DaemonLog.shared.record(
        "relay-settle-failed", [("id", id.uuidString), ("error", "\(error)")])
      return false
    }
    bytes -= items.remove(at: index).bytes
    if journal.recordCount > 2 * items.count + Self.compactionSlack {
      // The long file still says the same thing, so a failure here costs only space.
      try? rewriteJournal()
    }
    return true
  }

  public enum SaveError: Error, Equatable, CustomStringConvertible {
    case notSaveable(host: String)
    case tooLarge(bytes: Int, limit: Int)
    case full(host: String, waiting: Int)
    case notWritten(host: String, reason: String)
    /// Neither the write nor taking it back worked.
    case mayBeWritten(host: String, reason: String)

    public var description: String {
      switch self {
      case .notSaveable(let host):
        return "\(host) is offline, and only messages and Mailroom posts can wait for it"
      case .tooLarge(let bytes, let limit):
        return "the message is \(bytes) bytes; the limit between machines is \(limit)"
      case .full(let host, let waiting):
        return
          "not sent: \(waiting) messages already wait for \(host) and no more fit. "
          + "They are all kept; send this one again once \(host) is back"
      case .notWritten(let host, let reason):
        return "not sent: the message for \(host) could not be saved: \(reason)"
      case .mayBeWritten(let host, let reason):
        return
          "the message for \(host) may not be sent: the disk failed while saving it "
          + "(\(reason)). If graphcoded restarts it may still go out"
      }
    }
  }
}
