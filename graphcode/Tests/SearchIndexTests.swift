import Foundation
import SQLite3
import Testing

@testable import graphcode

/// What is stored of the chats, who can read it, and that what is deleted is gone.
@Suite
final class SearchIndexTests {
  private let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("search-index-\(UUID().uuidString)")
  private let garden = UUID()
  private let kitchen = UUID()

  deinit { try? FileManager.default.removeItem(at: folder) }

  private func piece(
    _ text: String, _ name: String = UUID().uuidString, by author: ChatPiece.Author = .person,
    turn: Int? = nil, at: Date? = Date()
  ) -> ChatChange {
    .add(ChatPiece(id: name, author: author, at: at, turn: turn, text: text))
  }

  private func read(_ loop: UUID, _ path: String = "", place: Int = 0) -> ReadFile {
    ReadFile(loop: loop, project: "p", path: path.isEmpty ? loop.uuidString : path, place: place)
  }

  private func found(_ typed: String) throws -> [UUID] {
    try SearchIndexReader(in: folder).find(typed).map(\.loop)
  }

  /// Everything SQLite keeps on the disk, as it is while the index is open.
  private func bytes() throws -> Data {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .reduce(into: Data()) { $0 += try Data(contentsOf: $1) }
  }

  private func holds(_ word: String) throws -> Bool {
    try bytes().range(of: Data(word.utf8)) != nil
  }

  // MARK: - Finding

  @Test
  func wordsAreFoundByTheirBeginningsInAnyOrder() throws {
    let index = try SearchIndex(in: folder)
    try index.store([piece("Water the tall roses at ten")], of: read(garden))
    try index.store([piece("Peel the tomatoes")], of: read(kitchen))
    #expect(try found("rose wat") == [garden])
    #expect(try found("TOMÁT") == [kitchen])
    #expect(try found("roses tomatoes").isEmpty)
    #expect(try Set(found("the")) == [garden, kitchen])
  }

  @Test(arguments: ["\"", "*", "a", "", "AND", "NEAR(", "text:", "ro\" OR \"x", "-", "(", "^"])
  func nothingTypedIsReadAsACommand(_ typed: String) throws {
    let index = try SearchIndex(in: folder)
    try index.store([piece("Water all roses")], of: read(garden))
    #expect(try found(typed).isEmpty)
  }

  /// Equal hits are in the order of their ids, the last first: so the better one gets the first id.
  @Test
  func thePersonsWordsComeBeforeTheAgentsAndNewBeforeOld() throws {
    let ids = (1...3).compactMap { UUID(uuidString: "00000000-0000-4000-8000-00000000000\($0)") }
    let index = try SearchIndex(in: folder)
    try index.store([piece("plant roses")], of: read(ids[0]))
    try index.store([piece("plant roses", at: Date() - 86_400 * 20)], of: read(ids[1]))
    try index.store([piece("plant roses", by: .loop)], of: read(ids[2]))
    try index.store([piece("nothing of it")], of: read(kitchen))
    #expect(try found("roses") == ids)
  }

  @Test
  func aLoopIsFoundOnceWithItsBestMessage() throws {
    let index = try SearchIndex(in: folder)
    try index.store(
      [piece("roses, by the agent", by: .loop), piece("roses, by the person")], of: read(garden))
    let hits = try SearchIndexReader(in: folder).find("roses")
    #expect(hits.map(\.text) == ["roses, by the person"])
    #expect(hits.first?.author == .person)
  }

  // MARK: - What is stored

  @Test
  func keysAreNeverOnTheDisk() throws {
    let index = try SearchIndex(in: folder)
    try index.store([piece("Use password: swordfish99 for roses")], of: read(garden))
    #expect(try !holds("swordfish99"))
    #expect(try SearchIndexReader(in: folder).find("swordfish99").isEmpty)
    #expect(try SearchIndexReader(in: folder).find("use").first?.text == "Use password: [hidden]")
  }

  @Test
  func onlyThePersonCanReadIt() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data().write(to: SearchIndex.url(in: folder))
    chmod(folder.path, 0o755)
    chmod(SearchIndex.url(in: folder).path, 0o644)
    let index = try SearchIndex(in: folder)
    try index.store([piece("roses")], of: read(garden))
    func rights(_ url: URL) throws -> Int? {
      try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }
    #expect(try rights(folder) == 0o700)
    let files = try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil)
    #expect(files.count == 3)
    for file in files { #expect(try rights(file) == 0o600, "\(file.lastPathComponent)") }
  }

  @Test
  func howFarWasReadIsKept() throws {
    var file = read(garden, "a", place: 70)
    file.size = 90
    file.modified = 12.5
    file.number = 7
    file.reader = Data("state".utf8)
    try SearchIndex(in: folder).store([], of: file)
    #expect(try SearchIndex(in: folder).readFile(at: "a") == file)
    #expect(try SearchIndex(in: folder).readFile(at: "b") == nil)
  }

  // MARK: - What is deleted

  private func filled() throws -> SearchIndex {
    let index = try SearchIndex(in: folder)
    for turn in 1...40 {
      try index.store(
        [
          piece("marigold\(turn) turn", "q\(turn)", turn: turn),
          piece("answerword\(turn)", "a\(turn)", by: .loop, turn: turn),
        ], of: read(garden))
      try index.store([piece("paprika\(turn)")], of: read(kitchen))
    }
    return index
  }

  @Test
  func takenBackMessagesAreGoneFromTheDisk() throws {
    let index = try filled()
    try index.store([.takeBack(["q7", "a7"]), piece("lavender")], of: read(garden))
    try index.wipe()
    #expect(try !holds("marigold7 "))
    #expect(try !holds("answerword7"))
    #expect(try found("marigold7").isEmpty)
    #expect(try found("marigold8") == [garden])
    #expect(try found("lavender") == [garden])
  }

  @Test
  func takenBackTurnsAreGoneFromTheDisk() throws {
    let index = try filled()
    try index.store([.takeBackTurns(from: 20)], of: read(garden))
    try index.wipe()
    for turn in 20...40 { #expect(try !holds("marigold\(turn)")) }
    #expect(try found("marigold19") == [garden])
    #expect(try found("paprika20") == [kitchen])
  }

  @Test(arguments: [
    ChatChange.takeBack(["q1"]), .takeBackTurns(from: 1), .takeBackAll,
  ])
  func whatIsTakenBackAtOnceIsNeverWritten(_ change: ChatChange) throws {
    let index = try SearchIndex(in: folder)
    try index.store(
      [piece("marigold", "q1", turn: 1), change, piece("lavender")], of: read(garden))
    #expect(try !holds("marigold"))
    #expect(try found("lavender") == [garden])
  }

  @Test
  func aDeletedLoopIsGoneFromTheDisk() throws {
    let index = try filled()
    try index.keep { loop, _ in loop == kitchen }
    try index.wipe()
    #expect(try !holds("marigold"))
    #expect(try !holds("answerword"))
    #expect(try !holds(garden.uuidString))
    #expect(try found("paprika1") == [kitchen])
  }

  @Test
  func aFileTheLoopNoLongerHasIsGoneFromTheDisk() throws {
    let index = try SearchIndex(in: folder)
    try index.store([piece("marigold")], of: read(garden, "old"))
    try index.store([piece("lavender")], of: read(garden, "new"))
    try index.keep(onlyFiles: ["new"], of: garden)
    try index.wipe()
    #expect(try !holds("marigold"))
    #expect(try found("lavender") == [garden])
  }

  @Test
  func startingOverLeavesNothingOfBefore() throws {
    let index = try filled()
    try index.store([piece("lavender")], of: read(garden), startingOver: true)
    try index.wipe()
    #expect(try !holds("marigold"))
    #expect(try found("lavender") == [garden])
  }

  private func madeUpWord(_ number: Int) -> String {
    var rest = UInt64(number) &* 0x9E37_79B9_7F4A_7C15
    return (0..<11).reduce(into: "q") { word, _ in
      word.append(Character(UnicodeScalar(97 + UInt8(rest % 26))))
      rest /= 26
    }
  }

  /// Enough small messages of two loops in turns that SQLite splits and joins its pages: deleting
  /// alone leaves some words behind in them.
  @Test
  func aBigLoopIsGoneFromTheDiskToTheLastWord() throws {
    let index = try SearchIndex(in: folder)
    for start in stride(from: 0, to: 40_000, by: 250) {
      let messages = stride(from: start, to: start + 250, by: 5).map { first in
        piece((first..<first + 5).map(madeUpWord).joined(separator: " "))
      }
      try index.store(messages, of: read(start / 250 % 2 == 1 ? garden : kitchen))
    }
    try index.keep { loop, _ in loop == kitchen }
    #expect(try index.wipe())
    let all = try bytes()
    let there = (0..<40_000).filter { all.range(of: Data(madeUpWord($0).utf8)) != nil }
    #expect(there.filter { $0 / 250 % 2 == 1 }.isEmpty)
    #expect(there.count > 19_000)
    #expect(try found(madeUpWord(0)) == [kitchen])
  }

  @Test
  func withoutRoomForASecondCopyTheLogIsEmptiedAtLeast() throws {
    let index = try SearchIndex(in: folder)
    try index.store([piece("marigold")], of: read(garden))
    try index.store((0..<3000).map { piece("paprika\($0)") }, of: read(kitchen))
    try index.keep { loop, _ in loop == kitchen }
    let log = SearchIndex.url(in: folder).path + "-wal"
    #expect(try !Data(contentsOf: URL(fileURLWithPath: log)).isEmpty)
    index.rewrite = { _ in throw SQLiteFailure(code: SQLITE_FULL) }
    #expect(throws: SQLiteFailure.self) { try index.wipe() }
    #expect(try Data(contentsOf: URL(fileURLWithPath: log)).isEmpty)
    #expect(try SearchIndex(in: folder).wipe())
    #expect(try !holds("marigold"))
  }

  @Test
  func aWipingPutOffByASearchIsNotForgottenWhenTheAppEnds() throws {
    var other: SQLiteFile?
    do {
      let index = try filled()
      other = try SQLiteFile(SearchIndex.url(in: folder), readOnly: true)
      try other?.run("begin")
      try other?.run("select count(*) from piece")
      try index.keep { loop, _ in loop == kitchen }
      #expect(try !index.wipe())
    }
    #expect(try holds("marigold"))
    try other?.run("commit")
    #expect(try SearchIndex(in: folder).wipe())
    #expect(try !holds("marigold"))
  }

  @Test
  func deletingTheIndexLeavesNoFile() throws {
    _ = try filled()
    try SearchIndex.delete(in: folder)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    try SearchIndex.delete(in: folder)
  }

  // MARK: - A bad file

  @Test
  func aBrokenFileIsBuiltAnew() throws {
    _ = try filled()
    let url = SearchIndex.url(in: folder)
    try Data("this is not a database, but long enough to look at".utf8).write(to: url)
    #expect(throws: (any Error).self) { try SearchIndexReader(in: folder) }
    let index = try SearchIndex(in: folder)
    #expect(try index.readFile(at: garden.uuidString) == nil)
    try index.store([piece("lavender")], of: read(garden))
    #expect(try found("lavender") == [garden])
  }

  @Test
  func anIndexFromOtherRulesIsBuiltAnew() throws {
    do {
      _ = try filled()
      try SQLiteFile(SearchIndex.url(in: folder), readOnly: false)
        .run("pragma user_version = \(SearchIndex.version + 1)")
    }
    #expect(throws: (any Error).self) { try SearchIndexReader(in: folder) }
    let index = try SearchIndex(in: folder)
    #expect(try index.readFile(at: garden.uuidString) == nil)
    #expect(try !holds("marigold"))
  }

  @Test
  func aFileInUseIsLeftAlone() throws {
    _ = try filled()
    do {
      let other = try SQLiteFile(SearchIndex.url(in: folder), readOnly: false)
      try other.run("pragma locking_mode = exclusive")
      try other.run("begin exclusive")
      let failure = #expect(throws: SQLiteFailure.self) { try SearchIndex(in: folder) }
      #expect(failure?.isBusy == true)
      try other.run("commit")
    }
    _ = try SearchIndex(in: folder)
    #expect(try found("marigold1") == [garden])
  }
}
