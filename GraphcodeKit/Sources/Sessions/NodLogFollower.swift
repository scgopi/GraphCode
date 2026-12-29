import Foundation

/// Reads a log of JSON lines once, and after that only what was added to it.
///
/// Its place in the log holds only for the log it was taken in. A log that was replaced,
/// shortened or written anew has other bytes at its beginning or right before that place, and
/// is read from its beginning.
struct NodLogFollower {
  struct Line {
    var record: NodEventRecord
    var start: UInt64
  }

  private static let piece = 1024 * 1024
  private static let mark = 256

  /// Everything before this has been given out.
  private(set) var offset: UInt64 = 0
  private var head = Data()
  private var beforeOffset = Data()

  /// Gives each new record to `take`, after `restart` when what was given before is of another
  /// log. With `last`, a log that is new here is read from its last so many bytes.
  /// `false` when there is no log to read.
  mutating func read(
    _ log: URL, last: Int? = nil, restart: () -> Void, take: (Line) -> Void
  ) -> Bool {
    do {
      let handle = try FileHandle(forReadingFrom: log)
      defer { try? handle.close() }
      let size = try handle.seekToEnd()
      if try offset == 0 || !isSame(handle, size: size) {
        self = NodLogFollower()
        restart()
        if let last, size > UInt64(last) { offset = size - UInt64(last) }
      }
      guard size > offset else { return true }
      try readOn(handle, take: take)
      head = try Self.bytes(of: handle, from: 0, to: min(offset, UInt64(Self.mark)))
      beforeOffset = try Self.bytes(
        of: handle, from: offset - min(offset, UInt64(Self.mark)), to: offset)
      return true
    } catch {
      self = NodLogFollower()
      restart()
      return false
    }
  }

  private func isSame(_ handle: FileHandle, size: UInt64) throws -> Bool {
    guard size >= offset else { return false }
    return try Self.bytes(of: handle, from: 0, to: UInt64(head.count)) == head
      && Self.bytes(of: handle, from: offset - UInt64(beforeOffset.count), to: offset)
        == beforeOffset
  }

  private static func bytes(of handle: FileHandle, from: UInt64, to: UInt64) throws -> Data {
    guard to > from else { return Data() }
    try handle.seek(toOffset: from)
    return try handle.read(upToCount: Int(to - from)) ?? Data()
  }

  private mutating func readOn(_ handle: FileHandle, take: (Line) -> Void) throws {
    let newline = UInt8(ascii: "\n")
    let decoder = NodProtocol.makeDecoder()
    var rest = Data()
    try handle.seek(toOffset: offset)
    while let more = try handle.read(upToCount: Self.piece), !more.isEmpty {
      guard let end = more.lastIndex(of: newline) else {
        rest.append(more)
        continue
      }
      rest.append(more[...end])
      var start = rest.startIndex
      while let next = rest[start...].firstIndex(of: newline) {
        if next > start,
          let record = try? decoder.decode(NodEventRecord.self, from: rest[start..<next])
        {
          take(Line(record: record, start: offset + UInt64(start - rest.startIndex)))
        }
        start = next + 1
      }
      offset += UInt64(rest.count)
      rest = Data(more[(end + 1)...])
    }
    // No part of a record is a record itself, so one that can be read only lacks its newline.
    if !rest.isEmpty, let record = try? decoder.decode(NodEventRecord.self, from: rest) {
      take(Line(record: record, start: offset))
      offset += UInt64(rest.count)
    }
  }
}

/// What this process knows of each Nod log it has looked at.
final class NodLogReadings: @unchecked Sendable {
  static let shared = NodLogReadings()

  /// One lock for each log: the first look at a long one holds up no other.
  private final class Known: @unchecked Sendable {
    let lock = NSLock()
    var folded = NodLogFollower()
    var fold = NodSessionFold()
    var narrated = NodLogFollower()
    var narration: [NodLogFollower.Line] = []
  }

  private let lock = NSLock()
  private var known: [String: Known] = [:]

  func fold(of log: URL) -> NodSessionFold {
    let known = known(log)
    known.lock.lock()
    defer { known.lock.unlock() }
    let isThere = known.folded.read(
      log, restart: { known.fold = NodSessionFold() }, take: { known.fold.apply($0.record) })
    if !isThere { forget(log, known) }
    return known.fold
  }

  /// The records a summary is made of, from the last `bytes` of the log.
  func narration(of log: URL, last bytes: Int) -> [NodEventRecord] {
    let known = known(log)
    known.lock.lock()
    defer { known.lock.unlock() }
    let isThere = known.narrated.read(
      log, last: bytes, restart: { known.narration = [] },
      take: { if NodSessionLog.isNarration($0.record.event) { known.narration.append($0) } })
    if !isThere { forget(log, known) }
    let end = known.narrated.offset
    known.narration.removeAll { $0.start + UInt64(bytes) <= end }
    return known.narration.map(\.record)
  }

  func forget(_ log: URL) {
    lock.withLock { known[log.path] = nil }
  }

  private func known(_ log: URL) -> Known {
    lock.withLock {
      if let known = known[log.path] { return known }
      let new = Known()
      known[log.path] = new
      return new
    }
  }

  private func forget(_ log: URL, _ gone: Known) {
    lock.withLock { if known[log.path] === gone { known[log.path] = nil } }
  }
}
