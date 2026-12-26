import Foundation

/// A file of records that are on the disk when `append` returns.
///
/// One record a line, each with its own checksum. A last line with no newline is an append
/// the process did not live to finish; nobody was told it was saved, so it is dropped. A bad
/// line anywhere else is damage: the file is copied aside under a `.damaged-` name before
/// anything is written, and the records that still read are carried on with.
struct RelayJournal<Record: Codable> {
  let url: URL
  /// What was wrong with the file when it was opened, for a person to read.
  private(set) var damage: String?
  private(set) var recordCount: Int
  /// An append failed, so nobody knows what the file ends with. It takes a `rewrite` to go on.
  private(set) var isTorn = false
  private let files: Files

  /// The two writes a journal makes, so that a test can have a disk that fails.
  struct Files {
    var append: (Data, URL) throws -> Void = { try DurableFile.append($0, to: $1) }
    var replace: (URL, Data) throws -> Void = { try DurableFile.replace($0, with: $1) }
  }

  static func open(
    _ url: URL, files: Files = Files()
  ) throws -> (journal: RelayJournal, records: [Record]) {
    try DurableFile.createDirectory(url.deletingLastPathComponent())
    guard FileManager.default.fileExists(atPath: url.path) else {
      try DurableFile.replace(url, with: Data())
      return (RelayJournal(url: url, damage: nil, recordCount: 0, files: files), [])
    }
    let data = try Data(contentsOf: url)
    let (records, unreadable, unfinished) = parse(data)
    var journal = RelayJournal(
      url: url, damage: nil, recordCount: records.count, files: files)
    if unreadable > 0 {
      let copy = url.deletingLastPathComponent().appendingPathComponent(
        "\(url.lastPathComponent).damaged-\(UUID().uuidString.prefix(8))")
      try DurableFile.replace(copy, with: data)
      journal.damage =
        "\(url.lastPathComponent) is damaged: \(unreadable) of \(unreadable + records.count) records could "
        + "not be read. The damaged file is kept as \(copy.lastPathComponent)"
      DaemonLog.shared.record(
        "relay-file-damaged",
        [
          ("file", url.lastPathComponent), ("kept", copy.lastPathComponent),
          ("unreadable", String(unreadable)), ("read", String(records.count)),
        ])
    }
    if unreadable > 0 || unfinished { try journal.rewrite(records) }
    return (journal, records)
  }

  static func parse(_ data: Data) -> (records: [Record], unreadable: Int, isUnfinished: Bool) {
    var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    var unfinished = false
    if let last = lines.last, last.isEmpty || isUnfinishedAppend(last) {
      unfinished = !last.isEmpty
      lines.removeLast()
    }
    let records = lines.compactMap(decode)
    return (records, lines.count - records.count, unfinished)
  }

  mutating func append(_ record: Record) throws {
    guard !isTorn else {
      throw DurableFile.Failure(description: "an earlier write to \(url.lastPathComponent) failed")
    }
    let data = try Self.encode(record)
    let before = size
    do {
      try files.append(data, url)
    } catch {
      isTorn = size != before
      throw error
    }
    recordCount += 1
  }

  private var size: UInt64? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64
  }

  mutating func rewrite(_ records: [Record]) throws {
    var data = Data()
    for record in records { data.append(try Self.encode(record)) }
    try files.replace(url, data)
    recordCount = records.count
    isTorn = false
  }

  static func encode(_ record: Record) throws -> Data {
    let body = try JSONEncoder().encode(record)
    return Data(checksum(body).utf8) + Data(" ".utf8) + body + Data("\n".utf8)
  }

  private static func decode(_ line: Data.SubSequence) -> Record? {
    guard let space = line.firstIndex(of: UInt8(ascii: " ")) else { return nil }
    let body = Data(line[line.index(after: space)...])
    guard String(decoding: line[..<space], as: UTF8.self) == checksum(body) else { return nil }
    return try? JSONDecoder().decode(Record.self, from: body)
  }

  private static func isUnfinishedAppend(_ line: Data.SubSequence) -> Bool {
    let hex = Set("0123456789abcdef".utf8)
    return zip(line, 0...).allSatisfy { byte, index in
      switch index {
      case ..<16: return hex.contains(byte)
      case 16: return byte == UInt8(ascii: " ")
      case 17: return byte == UInt8(ascii: "{")
      default: return byte != 0
      }
    }
  }

  /// FNV-1a: this is for noticing damage, not tampering.
  private static func checksum(_ data: Data) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
    let digits = String(hash, radix: 16)
    return String(repeating: "0", count: 16 - digits.count) + digits
  }
}
