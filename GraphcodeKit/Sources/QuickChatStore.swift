import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// An ad-hoc backend session with no loop semantics: no goal, no trigger, no place in
/// any graph — just a conversation. The daemon owns the record and broadcasts mutations;
/// the app still owns the attended terminal surface and attaches to the same zmx session.
public struct QuickChat: Identifiable, Codable, Equatable, Sendable {
  public let id: UUID
  public var title: String
  /// Fixed at creation from the Settings default, not re-read per open: a chat that
  /// silently switched backends mid-history would join a session whose scrollback came
  /// from a different agent.
  public var backend: CLISessionBackendKind
  public var createdAt: Date
  public var activity: QuickChatActivity?
  /// The place among the pinned chats, from 0. Nil for one that is not pinned.
  public var pinnedPlace: Int?
  /// When a message was last sent in it or answered, not when it was last looked at.
  public var lastUsedAt: Date?
  /// Its title is a stand-in until the first message names it.
  public var awaitsName: Bool?
  /// What was picked for a Nod chat before its first message.
  public var nodPick: NodPick?

  public init(
    id: UUID = UUID(),
    title: String,
    backend: CLISessionBackendKind = .claudeCode,
    createdAt: Date = Date(),
    activity: QuickChatActivity? = nil,
    pinnedPlace: Int? = nil,
    lastUsedAt: Date? = nil,
    awaitsName: Bool? = nil,
    nodPick: NodPick? = nil
  ) {
    self.id = id
    self.title = title
    self.backend = backend
    self.createdAt = createdAt
    self.activity = activity
    self.pinnedPlace = pinnedPlace
    self.lastUsedAt = lastUsedAt
    self.awaitsName = awaitsName
    self.nodPick = nodPick
  }

  public static let keptRunningFor: TimeInterval = 7 * 24 * 60 * 60

  /// Whether the daemon brings its session back by itself. An older chat starts again when a
  /// person opens it. This never ends a session.
  public func isKeptRunning(at now: Date = Date()) -> Bool {
    guard let lastUsedAt else { return true }
    return now.timeIntervalSince(lastUsedAt) <= Self.keptRunningFor
  }
}

public struct QuickChatActivity: Codable, Equatable, Sendable {
  public var sequence: UInt64
  public var text: String?
  public var presence: PresenceReading?

  public init(sequence: UInt64, text: String? = nil, presence: PresenceReading? = nil) {
    self.sequence = sequence
    self.text = text
    self.presence = presence
  }
}

public enum QuickChatStoreError: Error, Equatable, Sendable {
  case encodingFailed
  case persistenceFailed
  case corruptOrUnreadable
  /// Another process was changing the chats for longer than this one may wait.
  case busy
}

public enum QuickChatStoreLoad: Equatable, Sendable {
  case missing
  case loaded([QuickChat])
}

/// The quick-chat list, one JSON file under `<baseDirectory>`. The app and the daemon both write
/// it, so a change is made to the one chat it is about, in the file as it is at that moment.
/// Chats and fields this version does not know are written back as they were.
public struct QuickChatStore: Sendable {
  private typealias Record = [String: Any]

  private static let waitsAtMost: Duration = .milliseconds(500)

  private let directory: URL
  private let fileURL: URL

  public init(baseDirectory: URL) {
    try? FileManager.default.createDirectory(
      at: baseDirectory, withIntermediateDirectories: true)
    directory = baseDirectory
    fileURL = baseDirectory.appendingPathComponent("quick-chats.json")
  }

  public func load() -> [QuickChat] {
    guard case .loaded(let chats) = (try? loadResult()) ?? .missing else { return [] }
    return chats
  }

  /// Without the chats this version cannot read.
  public func loadResult() throws -> QuickChatStoreLoad {
    guard let records = try records() else { return .missing }
    return .loaded(records.compactMap(Self.chat))
  }

  /// Whose sessions must stay, including chats this version cannot read. Throws when that is not
  /// known for certain: then no session may be ended for having no chat. Nil without a file.
  public func sessionOwners() throws -> Set<UUID>? {
    guard try setAside().isEmpty else { throw QuickChatStoreError.corruptOrUnreadable }
    return try records().map { records in
      Set(
        try records.map { record in
          guard let id = Self.id(record) else { throw QuickChatStoreError.corruptOrUnreadable }
          return id
        })
    }
  }

  /// Replaces the whole list.
  public func save(_ chats: [QuickChat]) throws {
    try write(try chats.map(Self.record))
  }

  /// A file that is damaged is put aside and never written over. The new one then starts with
  /// `known`, what the caller still has of it.
  public func create(_ chat: QuickChat, known: [QuickChat] = []) throws {
    try locked {
      var records: [Record]
      do {
        records = try self.records() ?? []
      } catch {
        // Bytes that cannot be had at all say nothing about damage.
        guard (try? Data(contentsOf: fileURL)) != nil else { throw error }
        try putAside()
        records = try known.map(Self.record)
      }
      records.removeAll { Self.id($0) == chat.id }
      records.append(try Self.record(chat))
      try write(records)
    }
  }

  public func chat(id: UUID) -> QuickChat? {
    load().first { $0.id == id }
  }

  public func rename(id: UUID, title: String) throws -> QuickChat? {
    try change(id) {
      $0["title"] = title
      $0["awaitsName"] = nil
    }
  }

  /// Gives a new chat its name. Nil when it has one already, also one that a person gave in
  /// another program meanwhile.
  public func name(id: UUID, title: String) throws -> QuickChat? {
    var isNamed = false
    let chat = try change(id) {
      guard $0["awaitsName"] as? Bool == true else { return }
      $0["title"] = title
      $0["awaitsName"] = nil
      isNamed = true
    }
    return isNamed ? chat : nil
  }

  public func noteUse(id: UUID, at now: Date = Date()) throws -> QuickChat? {
    let value = try Self.json(now)
    return try change(id) { $0["lastUsedAt"] = value }
  }

  /// A chat from before this was written down counts as used now.
  public func noteUseOfUndated(at now: Date = Date()) throws {
    guard try records()?.contains(where: { $0["lastUsedAt"] == nil }) == true else { return }
    let value = try Self.json(now)
    try locked {
      var records = try records() ?? []
      for index in records.indices where records[index]["lastUsedAt"] == nil {
        records[index]["lastUsedAt"] = value
      }
      try write(records)
    }
  }

  /// Pins exactly these, in this order.
  public func pin(_ order: [UUID]) throws {
    try locked {
      var records = try records() ?? []
      for index in records.indices {
        let place = Self.id(records[index]).flatMap(order.firstIndex(of:))
        records[index]["pinnedPlace"] = place
      }
      try write(records)
    }
  }

  /// What was written for this chat and no agent has yet.
  public func firstMessage(of id: UUID) -> FirstMessage { FirstMessage(chat: id, in: directory) }

  public func delete(id: UUID) throws -> QuickChat? {
    defer { if chat(id: id) == nil { firstMessage(of: id).remove() } }
    return try locked {
      var records = try records() ?? []
      guard let index = records.firstIndex(where: { Self.id($0) == id }) else { return nil }
      let removed = records.remove(at: index)
      try write(records)
      return Self.chat(removed)
    }
  }

  public func updateActivity(id: UUID, activity: QuickChatActivity) throws -> QuickChat? {
    let value = try Self.json(activity)
    return try change(id) { $0["activity"] = value }
  }

  // MARK: The file

  private func change(_ id: UUID, _ edit: (inout Record) -> Void) throws -> QuickChat? {
    try locked {
      var records = try records() ?? []
      guard let index = records.firstIndex(where: { Self.id($0) == id }) else { return nil }
      edit(&records[index])
      try write(records)
      return Self.chat(records[index])
    }
  }

  private func records() throws -> [Record]? {
    guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
    guard let data = try? Data(contentsOf: fileURL),
      let records = try? JSONSerialization.jsonObject(with: data) as? [Record]
    else { throw QuickChatStoreError.corruptOrUnreadable }
    return records
  }

  private func write(_ records: [Record]) throws {
    guard let data = try? JSONSerialization.data(withJSONObject: records) else {
      throw QuickChatStoreError.encodingFailed
    }
    do {
      try data.write(to: fileURL, options: .atomic)
    } catch {
      throw QuickChatStoreError.persistenceFailed
    }
  }

  private static let asidePrefix = "quick-chats.damaged-"

  private func setAside() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter { $0.hasPrefix(Self.asidePrefix) }
  }

  private func putAside() throws {
    let name = "\(Self.asidePrefix)\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json"
    do {
      try FileManager.default.moveItem(at: fileURL, to: directory.appendingPathComponent(name))
    } catch {
      throw QuickChatStoreError.persistenceFailed
    }
  }

  private static func id(_ record: Record) -> UUID? {
    (record["id"] as? String).flatMap(UUID.init(uuidString:))
  }

  private static func chat(_ record: Record) -> QuickChat? {
    (try? JSONSerialization.data(withJSONObject: record))
      .flatMap { try? JSONDecoder().decode(QuickChat.self, from: $0) }
  }

  private static func record(_ chat: QuickChat) throws -> Record {
    guard let record = try json(chat) as? Record else { throw QuickChatStoreError.encodingFailed }
    return record
  }

  private static func json(_ value: some Encodable) throws -> Any {
    guard let data = try? JSONEncoder().encode(value),
      let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    else { throw QuickChatStoreError.encodingFailed }
    return json
  }

  /// The app calls this on its main thread, so the wait has a limit.
  private func locked<Value>(_ body: () throws -> Value) throws -> Value {
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
      let lock = open(
        directory.appendingPathComponent("quick-chats.lock").path, O_CREAT | O_RDWR | O_CLOEXEC,
        0o600)
      guard lock >= 0 else { throw QuickChatStoreError.persistenceFailed }
      defer { close(lock) }
      let deadline = ContinuousClock.now + Self.waitsAtMost
      while flock(lock, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EINTR || errno == EWOULDBLOCK else {
          throw QuickChatStoreError.persistenceFailed
        }
        guard ContinuousClock.now < deadline else { throw QuickChatStoreError.busy }
        Thread.sleep(forTimeInterval: 0.01)
      }
    #endif
    return try body()
  }
}
