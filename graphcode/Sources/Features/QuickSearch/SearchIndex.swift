import Foundation

/// How far a file has been read into the index.
struct ReadFile: Equatable, Sendable {
  let loop: UUID
  let project: String
  let path: String
  /// Another number under the same path: the file was replaced.
  var number = 0
  var size = 0
  var modified = 0.0
  /// The first byte that has not been read.
  var place = 0
  /// Nothing was left to read at that size, but perhaps a last line still being written.
  var isAtEnd = false
  var reader = Data()
}

/// A message that holds the words looked for, the best of its loop.
struct ChatHit: Equatable, Sendable {
  let loop: UUID
  let author: ChatPiece.Author
  let at: Date?
  /// As it is stored, so with its keys hidden.
  let text: String
}

/// The words of the chats, in one file that only this person can read.
///
/// Whatever is stored goes through `Blanking` here, so that there is no way around it. Whatever
/// is deleted is gone from the disk's files too, not only from the answers.
final class SearchIndex {
  private static let format = 2
  static var version: Int { format * 1000 + Blanking.version }

  private let file: SQLiteFile
  /// Only a test puts something else here, to have it fail.
  var rewrite: (SQLiteFile) throws -> Void = { try $0.run("vacuum") }

  /// Opens what is there, or begins anew if it is broken or from other rules.
  init(in folder: URL, mostPages: Int? = nil) throws {
    do {
      file = try Self.opened(in: folder)
    } catch let failure as SQLiteFailure where failure.isBusy {
      throw failure
    } catch {
      try Self.delete(in: folder)
      file = try Self.opened(in: folder)
    }
    if let mostPages { try file.run("pragma max_page_count = \(mostPages)") }
  }

  static func url(in folder: URL) -> URL { folder.appendingPathComponent("chats.sqlite") }

  static func delete(in folder: URL) throws {
    for ending in ["-wal", "-shm", "-journal", ""] {
      let path = url(in: folder).path + ending
      guard unlink(path) != 0, errno != ENOENT else { continue }
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
    }
  }

  private struct FromOtherRules: Error {}

  private static func opened(in folder: URL) throws -> SQLiteFile {
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    let url = url(in: folder)
    // SQLite gives the files beside it the same rights.
    let descriptor = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let isMine = fchmod(descriptor, 0o600) == 0
    close(descriptor)
    guard isMine else { throw CocoaError(.fileWriteNoPermission) }

    let file = try SQLiteFile(url, readOnly: false)
    try file.run("pragma secure_delete = on")
    try file.run("pragma temp_store = memory")
    try file.run("pragma journal_mode = wal")
    try file.run("pragma synchronous = normal")
    switch try file.run("pragma user_version").first?.first?.int ?? 0 {
    case version: break
    case 0: try create(in: file)
    default: throw FromOtherRules()
    }
    try file.run("select count(*) from source")
    try file.run("select rowid from words limit 1")
    return file
  }

  private static func create(in file: SQLiteFile) throws {
    try file.transaction {
      try file.run(
        """
        create table source(
          id integer primary key, loop text not null, project text not null,
          path text not null unique, number integer,
          size integer, modified real, place integer, at_end integer, reader blob)
        """)
      try file.run(
        """
        create table piece(
          id integer primary key, source integer not null, loop text not null, name text not null,
          turn integer, author text not null, at real)
        """)
      try file.run("create table deleted(id integer primary key)")
      try file.run("create index piece_name on piece(source, name)")
      try file.run("create index piece_loop on piece(loop)")
      try file.run(
        """
        create virtual table words using fts5(
          text, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3')
        """)
      // Without this, deleted words stay in the lists of words. SQLite before 3.42 refuses it,
      // and then there is no index.
      try file.run("insert into words(words, rank) values('secure-delete', 1)")
      try file.run("pragma user_version = \(version)")
    }
  }

  // MARK: Writing

  func readFile(at path: String) throws -> ReadFile? {
    try file.run(
      "select loop, project, number, size, modified, place, at_end, reader from source where path = ?",
      [.text(path)]
    ).first.flatMap { row in
      guard let loop = row[0].text.flatMap(UUID.init(uuidString:)) else { return nil }
      return ReadFile(
        loop: loop, project: row[1].text ?? "", path: path, number: row[2].int ?? 0,
        size: row[3].int ?? 0, modified: row[4].double ?? 0, place: row[5].int ?? 0,
        isAtEnd: row[6].int == 1, reader: row[7].blob ?? Data())
    }
  }

  /// The words and how far was read are stored together, or neither.
  func store(_ changes: [ChatChange], of read: ReadFile, startingOver: Bool = false) throws {
    try file.transaction {
      let source = try id(of: read)
      if startingOver { try delete("source = ?", [.int(source)]) }
      // What is taken back at once is never written.
      var added: [ChatPiece] = []
      for change in changes {
        switch change {
        case .add(let piece): added.append(piece)
        case .takeBack(let names):
          added.removeAll { names.contains($0.id) }
          for name in names { try delete("source = ? and name = ?", [.int(source), .text(name)]) }
        case .takeBackTurns(let turn):
          added.removeAll { $0.turn ?? 0 >= turn }
          try delete("source = ? and turn >= ?", [.int(source), .int(turn)])
        case .takeBackAll:
          added = []
          try delete("source = ?", [.int(source)])
        }
      }
      for piece in added { try add(piece, of: read.loop, source) }
    }
  }

  /// Deletes what belongs to loops that are gone.
  func keep(_ isThere: (_ loop: UUID, _ project: String) -> Bool) throws {
    let gone = try file.run("select distinct loop, project from source").compactMap { row in
      let loop = row[0].text ?? ""
      let isKept = UUID(uuidString: loop).map { isThere($0, row[1].text ?? "") } ?? false
      return isKept ? nil : loop
    }
    if !gone.isEmpty {
      try file.transaction {
        for loop in gone {
          try delete("loop = ?", [.text(loop)])
          try file.run("delete from source where loop = ?", [.text(loop)])
        }
      }
    }
  }

  /// Deletes what came from files a loop no longer has.
  func keep(onlyFiles paths: Set<String>, of loop: UUID) throws {
    let stored = try file.run(
      "select id, path from source where loop = ?", [.text(loop.uuidString)])
    let gone = stored.filter { !paths.contains($0[1].text ?? "") }.map { $0[0] }
    if !gone.isEmpty {
      try file.transaction {
        for source in gone {
          try delete("source = ?", [source])
          try file.run("delete from source where id = ?", [source])
        }
      }
    }
  }

  private func id(of read: ReadFile) throws -> Int {
    try file.run(
      """
      insert into source(loop, project, path, number, size, modified, place, at_end, reader)
      values(?, ?, ?, ?, ?, ?, ?, ?, ?) on conflict(path) do update set
      loop = excluded.loop, project = excluded.project,
      number = excluded.number, size = excluded.size, modified = excluded.modified,
      place = excluded.place, at_end = excluded.at_end, reader = excluded.reader
      """,
      [
        .text(read.loop.uuidString), .text(read.project), .text(read.path), .int(read.number),
        .int(read.size),
        .double(read.modified), .int(read.place), .int(read.isAtEnd ? 1 : 0), .blob(read.reader),
      ])
    return try file.run("select id from source where path = ?", [.text(read.path)])
      .first?.first?.int ?? 0
  }

  private func add(_ piece: ChatPiece, of loop: UUID, _ source: Int) throws {
    try file.run(
      "insert into piece(source, loop, name, turn, author, at) values(?, ?, ?, ?, ?, ?)",
      [
        .int(source), .text(loop.uuidString), .text(piece.id), piece.turn.map { .int($0) } ?? .null,
        .text(piece.author.rawValue),
        piece.at.map { .double($0.timeIntervalSince1970) } ?? .null,
      ])
    try file.run(
      "insert into words(rowid, text) values(?, ?)",
      [.int(file.lastRow), .text(Blanking.blanked(piece.text))])
  }

  private func delete(_ which: String, _ values: [SQLiteFile.Value]) throws {
    try file.run("delete from words where rowid in (select id from piece where \(which))", values)
    try file.run("delete from piece where \(which)", values)
    // In the file, so that it is not forgotten when the app ends before the wiping.
    if file.changed > 0 { try file.run("insert or ignore into deleted values(1)") }
  }

  /// After this nothing of what was deleted is left in the file or its log. Deleting alone leaves
  /// some words in the unused room of the pages, so the file is written anew.
  ///
  /// False if a search is under way: then the mark stays, and the next time does it.
  @discardableResult
  func wipe() throws -> Bool {
    guard try !file.run("select id from deleted").isEmpty else { return true }
    do {
      try rewrite(file)
    } catch {
      // It needs room for a second copy. Without it at least the log is emptied, and the mark stays.
      _ = try? file.run("pragma wal_checkpoint(truncate)")
      throw error
    }
    guard try file.run("pragma wal_checkpoint(truncate)").first?.first?.int == 0 else {
      return false
    }
    try file.run("delete from deleted")
    return true
  }
}

// MARK: - Searching

/// Reads beside the writing, so that a search never waits for it.
final class SearchIndexReader {
  private let file: SQLiteFile

  init(in folder: URL) throws {
    file = try SQLiteFile(SearchIndex.url(in: folder), readOnly: true)
    guard try file.run("pragma user_version").first?.first?.int == SearchIndex.version else {
      throw CocoaError(.fileReadCorruptFile)
    }
  }

  private struct Best {
    let id: Int
    let author: ChatPiece.Author
    let at: Double?
    let score: Double
  }

  /// The best message of each loop, the best loop first. All words have to be in one message.
  func find(_ typed: String, limit: Int = 50, now: Date = Date()) throws -> [ChatHit] {
    guard let looked = Self.query(typed) else { return [] }
    var best: [String: Best] = [:]
    try file.each(
      """
      select piece.id, piece.loop, piece.author, piece.at, bm25(words)
      from words join piece on piece.id = words.rowid where words match ?
      """, [.text(looked)]
    ) { row in
      guard let id = row[0].int, let loop = row[1].text,
        let author = row[2].text.flatMap(ChatPiece.Author.init(rawValue:))
      else { return }
      let at = row[3].double
      let days = max(0, now.timeIntervalSince1970 - (at ?? 0)) / 86_400
      let score =
        -(row[4].double ?? 0) * (author == .person ? 2 : 1) * (0.5 + 0.5 * pow(0.5, days / 30))
      if score > best[loop]?.score ?? -.infinity {
        best[loop] = Best(id: id, author: author, at: at, score: score)
      }
    }
    return
      try best
      .sorted { ($0.value.score, $0.key) > ($1.value.score, $1.key) }.prefix(limit)
      .compactMap { loop, hit in
        guard let loop = UUID(uuidString: loop),
          let text = try file.run("select text from words where rowid = ?", [.int(hit.id)])
            .first?.first?.text
        else { return nil }
        return ChatHit(
          loop: loop, author: hit.author, at: hit.at.map(Date.init(timeIntervalSince1970:)),
          text: text)
      }
  }

  /// Every word as a beginning. What the person typed is never read as SQLite's own language.
  static func query(_ typed: String) -> String? {
    let words = typed.components(separatedBy: .alphanumerics.inverted).filter { !$0.isEmpty }
    guard words.contains(where: { $0.count > 1 }) else { return nil }
    return words.map { "\"\($0)\"*" }.joined(separator: " ")
  }
}
