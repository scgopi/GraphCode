import Foundation

/// A file with words of a loop.
struct ChatFile: Equatable, Sendable {
  enum Kind: Sendable { case claude, nod, memory }
  let kind: Kind
  let url: URL
}

/// What the app knows of its loops. They arrive a project at a time, so what is missing here need
/// not be gone.
struct ChatList: Equatable, Sendable {
  struct Loop: Equatable, Sendable {
    let id: UUID
    let project: String
    var files: [ChatFile] = []
  }

  var loops: [Loop]
  /// The projects whose loops are all in `loops`.
  var loaded: Set<String>
  /// Every project there is, open or not. Nil until it is known.
  var known: Set<String>?

  func isGone(_ loop: UUID, of project: String) -> Bool {
    guard !loops.contains(where: { $0.id == loop }) else { return false }
    return loaded.contains(project) || known.map { !$0.contains(project) } ?? false
  }
}

/// The loop's own notes, one in each line.
struct MemoryReader: ChatReader {
  private var count = 0

  init() {}

  mutating func read(_ lines: [Data]) -> ChatReading {
    var reading = ChatReading(linesRead: lines.count)
    for line in lines {
      count += 1
      let text = String(bytes: line, encoding: .utf8) ?? ""
      guard text.contains(where: { !$0.isWhitespace }) else { continue }
      reading.changes.append(
        .add(ChatPiece(id: "\(count)", author: .note, at: nil, text: text)))
    }
    return reading
  }

  mutating func settle() {}
}

/// Brings the index up to date with the chats, a slice at a time and each file in its turn, so
/// that one huge chat holds up neither the others nor the memory.
actor ChatIndexer {
  struct Limits {
    var slice = 4 << 20
    /// A line, or an answer, longer than this is passed over.
    var longest = 64 << 20
    var leastFreeSpace: Int64 = 2_000_000_000
  }

  enum Ending: Equatable {
    case done, cancelled, diskFull
    /// Another has the index open. Nothing is lost; the next time does it.
    case busy
    case failed
  }

  private let folder: URL
  private let limits: Limits
  private let freeSpace: @Sendable (URL) -> Int64?
  private let mostPages: Int?
  private var index: SearchIndex?
  private var isRunning = false
  /// Goes up when everything is deleted, which ends a reading that is under way.
  private var deletions = 0

  init(
    folder: URL, limits: Limits = Limits(),
    freeSpace: @escaping @Sendable (URL) -> Int64? = ChatIndexer.freeSpace, mostPages: Int? = nil
  ) {
    self.folder = folder
    self.limits = limits
    self.freeSpace = freeSpace
    self.mostPages = mostPages
  }

  func update(to list: ChatList) async -> Ending {
    guard !Task.isCancelled else { return .cancelled }
    guard !isRunning else { return .busy }
    isRunning = true
    defer { isRunning = false }
    let deletions = deletions
    do {
      return try await bring(list)
    } catch let failure as SQLiteFailure where failure.isBusy {
      return .busy
    } catch let failure as SQLiteFailure where failure.isFull {
      return .diskFull
    } catch {
      guard deletions == self.deletions else { return .cancelled }
      // The next time begins with an empty one.
      index = nil
      try? SearchIndex.delete(in: folder)
      return .failed
    }
  }

  func deleteAll() throws {
    deletions += 1
    index = nil
    try SearchIndex.delete(in: folder)
  }

  static func freeSpace(at folder: URL) -> Int64? {
    var folder = folder
    while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
      folder.deleteLastPathComponent()
    }
    return try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity.map(Int64.init)
  }

  private func bring(_ list: ChatList) async throws -> Ending {
    let deletions = deletions
    let index = try self.index ?? SearchIndex(in: folder, mostPages: mostPages)
    self.index = index
    // Before the look at the disk: what has to go must not wait for room.
    try index.keep { !list.isGone($0, of: $1) }
    for loop in list.loops {
      try index.keep(onlyFiles: Set(loop.files.map(\.url.path)), of: loop.id)
    }
    try index.wipe()
    let ending = try await read(list, into: index)
    if deletions == self.deletions { try index.wipe() }
    return ending
  }

  private func read(_ list: ChatList, into index: SearchIndex) async throws -> Ending {
    let deletions = deletions
    var open = list.loops.flatMap { loop in loop.files.map { OpenChat($0, of: loop, limits) } }
    while !open.isEmpty {
      var unfinished: [OpenChat] = []
      for chat in open {
        if Task.isCancelled || deletions != self.deletions { return .cancelled }
        if let free = freeSpace(folder), free < limits.leastFreeSpace { return .diskFull }
        if try autoreleasepool(invoking: { try chat.step(into: index) }) { unfinished.append(chat) }
        await Task.yield()
      }
      open = unfinished
    }
    return .done
  }
}

/// One file on its way into the index.
private final class OpenChat {
  private let loop: ChatList.Loop
  private let file: ChatFile
  private let limits: ChatIndexer.Limits
  private var slice: Int
  private var reader: any ChatReader
  private var read: ReadFile?
  private var startsOver = false

  init(_ file: ChatFile, of loop: ChatList.Loop, _ limits: ChatIndexer.Limits) {
    self.loop = loop
    self.file = file
    self.limits = limits
    slice = limits.slice
    reader = Self.fresh(file.kind)
  }

  private static func fresh(_ kind: ChatFile.Kind) -> any ChatReader {
    switch kind {
    case .claude: ClaudeChatReader()
    case .nod: NodChatReader()
    case .memory: MemoryReader()
    }
  }

  private static func again<Reader: ChatReader>(_ type: Reader, from state: Data) -> Reader? {
    try? JSONDecoder().decode(Reader.self, from: state)
  }

  /// Reads the next slice. True if there is more.
  func step(into index: SearchIndex) throws -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file.url) else { return false }
    defer { try? handle.close() }
    var status = stat()
    guard fstat(handle.fileDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
      return false
    }
    var now = ReadFile(loop: loop.id, project: loop.project, path: file.url.path)
    now.number = Int(truncatingIfNeeded: status.st_ino)
    now.size = Int(status.st_size)
    now.modified =
      Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000

    if read == nil, let before = try index.readFile(at: now.path), before.loop == loop.id {
      if before.size == now.size, before.modified == now.modified, before.number == now.number {
        // Read to its end, or to a last line that is still being written.
        if before.isAtEnd { return false }
      }
      if before.number == now.number, before.place <= now.size,
        let reader = Self.again(self.reader, from: before.reader)
      {
        self.reader = reader
        read = before
      } else {
        startsOver = true
      }
    }
    if let read, read.number != now.number || read.place > now.size {
      startOver()
    }
    now.place = read?.place ?? 0
    return try readSlice(of: handle, now, into: index)
  }

  private func startOver() {
    startsOver = true
    read = nil
    reader = Self.fresh(file.kind)
  }

  private func readSlice(
    of handle: FileHandle, _ start: ReadFile, into index: SearchIndex
  ) throws -> Bool {
    var now = start
    guard (try? handle.seek(toOffset: UInt64(now.place))) != nil,
      let data = try? handle.read(upToCount: slice) ?? Data()
    else { return false }
    let isEnd = now.place + data.count >= now.size
    let lines = Self.lines(of: data)
    let reading = reader.read(lines)
    if reading.mustStartOver {
      startOver()
      now.place = 0
      now.reader = Data()
      try index.store([.takeBackAll], of: now)
      return true
    }
    let length = lines.prefix(reading.linesRead).reduce(0) { $0 + $1.count + 1 }
    now.place += length
    if length == 0, !isEnd {
      if slice < limits.longest {
        slice = min(slice * 2, limits.longest)
        return true
      }
      now.place += try Self.toNextLine(after: data, in: handle)
    } else {
      slice = limits.slice
    }
    now.isAtEnd = isEnd
    now.reader = (try? Self.state(of: reader)) ?? Data()
    try index.store(reading.changes, of: now, startingOver: startsOver)
    startsOver = false
    read = now
    return !isEnd
  }

  private static func state(of reader: some ChatReader) throws -> Data {
    var settled = reader
    settled.settle()
    return try JSONEncoder().encode(settled)
  }

  /// Only whole ones.
  private static func lines(of data: Data) -> [Data] {
    guard let last = data.lastIndex(of: 10) else { return [] }
    return data[..<last].split(separator: 10, omittingEmptySubsequences: false)
  }

  private static func toNextLine(after data: Data, in handle: FileHandle) throws -> Int {
    if let last = data.lastIndex(of: 10) {
      return data.distance(from: data.startIndex, to: last) + 1
    }
    var passed = data.count
    while let more = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }),
      !more.isEmpty
    {
      if let end = more.firstIndex(of: 10) {
        return passed + more.distance(from: more.startIndex, to: end) + 1
      }
      passed += more.count
    }
    return passed
  }
}
