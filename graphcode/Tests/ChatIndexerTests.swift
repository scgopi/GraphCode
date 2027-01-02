import Foundation
import Testing

@testable import graphcode

/// Brings files of chats into the index: in parts, in turns, and again after anything happened.
@Suite
final class ChatIndexerTests {
  private let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("chat-indexer-\(UUID().uuidString)")
  private var folder: URL { root.appendingPathComponent("index") }
  private let garden = UUID()
  private let kitchen = UUID()

  init() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  private func line(_ text: String, turn: Int = 1) -> String {
    """
    {"type":"assistantText","turn":\(turn),"messageID":"\(UUID().uuidString)",\
    "delta":"\(text)","final":true}\n
    """
  }

  private struct Chat {
    let loop: UUID
    let kind: ChatFile.Kind
    let url: URL
  }

  private func chat(_ loop: UUID, _ text: String) throws -> Chat {
    let url = root.appendingPathComponent(loop.uuidString)
    try text.write(to: url, atomically: false, encoding: .utf8)
    return Chat(loop: loop, kind: .nod, url: url)
  }

  private func list(
    _ chats: [Chat], loaded: Set<String> = ["p"], known: Set<String>? = nil
  ) -> ChatList {
    ChatList(
      loops: chats.map {
        .init(id: $0.loop, project: "p", files: [.init(kind: $0.kind, url: $0.url)])
      },
      loaded: loaded, known: known)
  }

  private func add(_ text: String, to file: Chat) throws {
    let handle = try FileHandle(forWritingTo: file.url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
  }

  private func indexer(
    slice: Int = 4 << 20, longest: Int = 64 << 20,
    free: @escaping @Sendable (URL) -> Int64? = { _ in .max }
  ) -> ChatIndexer {
    ChatIndexer(
      folder: folder, limits: .init(slice: slice, longest: longest), freeSpace: free)
  }

  private func found(_ typed: String) throws -> [UUID] {
    try SearchIndexReader(in: folder).find(typed).map(\.loop)
  }

  private func count(_ typed: String) throws -> Int {
    try SQLiteFile(SearchIndex.url(in: folder), readOnly: true)
      .run("select count(*) from words where words match ?", [.text(typed)])[0][0].int ?? 0
  }

  @Test(arguments: [64, 300, 4096])
  func allOfAFileIsReadWhateverTheSlice(_ slice: Int) async throws {
    let words = (1...50).map { "rose\($0)x" }
    let file = try chat(garden, words.map { line($0) }.joined())
    #expect(await indexer(slice: slice).update(to: list([file])) == .done)
    for word in words { #expect(try count(word) == 1) }
  }

  @Test
  func onlyWhatIsNewIsReadTheNextTime() async throws {
    let file = try chat(garden, line("tulip"))
    _ = await indexer().update(to: list([file]))
    // Changed behind the place read to: it would show if the file were read again.
    let handle = try FileHandle(forWritingTo: file.url)
    let place = try #require(try Data(contentsOf: file.url).range(of: Data("tulip".utf8)))
      .lowerBound
    try handle.seek(toOffset: UInt64(place))
    try handle.write(contentsOf: Data("TULPE".utf8))
    try handle.close()
    try add(line("violet"), to: file)
    _ = await indexer().update(to: list([file]))
    #expect(try count("violet") == 1)
    #expect(try count("tulip") == 1)
    #expect(try count("tulpe") == 0)
  }

  @Test
  func aLineStillBeingWrittenIsReadWhenItIsWhole() async throws {
    let whole = line("violet")
    let file = try chat(garden, line("tulip") + whole.prefix(40))
    let indexer = indexer()
    #expect(await indexer.update(to: list([file])) == .done)
    #expect(try found("violet").isEmpty)
    try add(String(whole.dropFirst(40)), to: file)
    _ = await indexer.update(to: list([file]))
    #expect(try count("violet") == 1)
    #expect(try count("tulip") == 1)
  }

  @Test
  func aShorterOrReplacedFileIsReadAnew() async throws {
    let file = try chat(garden, line("tulip") + line("violet"))
    _ = await indexer().update(to: list([file]))
    _ = try chat(garden, line("rose"))
    _ = await indexer().update(to: list([file]))
    #expect(try found("tulip").isEmpty)
    #expect(try count("rose") == 1)

    let other = root.appendingPathComponent("other")
    try (line("lavender") + line("marigold")).write(to: other, atomically: false, encoding: .utf8)
    #expect(rename(other.path, file.url.path) == 0)
    _ = await indexer().update(to: list([file]))
    #expect(try found("rose").isEmpty)
    #expect(try count("marigold") == 1)
  }

  @Test
  func whatIsTakenBackIsGoneFromTheDiskAfterTheReading() async throws {
    let file = try chat(garden, line("rose") + line("marigold", turn: 2))
    // Kept: closing the index would empty its log anyway.
    let indexer = indexer()
    _ = await indexer.update(to: list([file]))
    try add("{\"type\":\"rewound\",\"fromTurn\":2,\"throughTurn\":2}\n", to: file)
    #expect(await indexer.update(to: list([file])) == .done)
    let bytes = try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil
    ).reduce(into: Data()) { $0 += try Data(contentsOf: $1) }
    #expect(bytes.range(of: Data("marigold".utf8)) == nil)
    #expect(bytes.range(of: Data("rose".utf8)) != nil)
    withExtendedLifetime(indexer) {}
  }

  @Test
  func aHugeFileDoesNotHoldUpTheSmallOnes() async throws {
    let huge = try chat(garden, (1...400).map { line("rose\($0)x") }.joined())
    let small = try chat(kitchen, line("pepper"))
    let steps = StepCounter()
    // Space runs out after a few slices: what is there by then came first.
    let indexer = indexer(slice: 1000) { _ in steps.next() > 6 ? 0 : .max }
    #expect(await indexer.update(to: list([huge, small])) == .diskFull)
    #expect(try found("pepper") == [kitchen])
    #expect(try count("rose400x") == 0)
    #expect(await self.indexer(slice: 1000).update(to: list([huge, small])) == .done)
    #expect(try count("rose1x") == 1)
    #expect(try count("rose400x") == 1)
  }

  @Test
  func aLineThatIsTooLongIsPassedOver() async throws {
    let long = line(String(repeating: "tulip ", count: 2000))
    let file = try chat(garden, line("rose") + long + line("violet"))
    #expect(await indexer(slice: 200, longest: 2000).update(to: list([file])) == .done)
    #expect(try found("tulip").isEmpty)
    #expect(try count("rose") == 1)
    #expect(try count("violet") == 1)
  }

  @Test
  func aDeletedLoopGoesEvenWithAFullDisk() async throws {
    let files = [try chat(garden, line("rose")), try chat(kitchen, line("pepper"))]
    _ = await indexer().update(to: list(files))
    #expect(await indexer(free: { _ in 0 }).update(to: list([files[1]])) == .diskFull)
    #expect(try found("rose").isEmpty)
    #expect(try found("pepper") == [kitchen])
  }

  @Test
  func whatHasNotArrivedYetIsNotGone() async throws {
    let files = [try chat(garden, line("rose")), try chat(kitchen, line("pepper"))]
    _ = await indexer().update(to: list(files))
    _ = await indexer().update(to: list([], loaded: []))
    _ = await indexer().update(to: list([], loaded: ["other"], known: ["p", "other"]))
    #expect(try found("rose") == [garden])
    #expect(try found("pepper") == [kitchen])
    // Its project is here and the loop is not in it.
    _ = await indexer().update(to: list([files[0]]))
    #expect(try found("pepper").isEmpty)
    // Its project is not among those there are.
    _ = await indexer().update(to: list([], loaded: ["other"], known: ["other"]))
    #expect(try found("rose").isEmpty)
  }

  /// Ends the reading at the chosen look at the disk, which is between two slices.
  @Test
  func switchedOffInTheMiddleItStopsAtOnceAndLeavesNothing() async throws {
    let file = try chat(garden, (1...400).map { line("rose\($0)x") }.joined())
    let steps = StepCounter()
    let box = Box()
    let indexer = indexer(slice: 1000) { _ in
      if steps.next() == 5 { box.task?.cancel() }
      return .max
    }
    let (start, go) = AsyncStream.makeStream(of: Void.self)
    let all = list([file])
    box.task = Task {
      for await _ in start {}
      return await indexer.update(to: all)
    }
    go.finish()
    #expect(await box.task?.value == .cancelled)
    #expect(steps.next() == 6)
    try await indexer.deleteAll()
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  @Test
  func stoppedInTheMiddleItGoesOnWhereItWas() async throws {
    let words = (1...400).map { "rose\($0)x" }
    let file = try chat(garden, words.map { line($0) }.joined())
    let steps = StepCounter()
    let first = indexer(slice: 1000) { _ in steps.next() > 5 ? 0 : .max }
    #expect(await first.update(to: list([file])) == .diskFull)
    let place = try SearchIndex(in: folder).readFile(at: file.url.path)?.place ?? 0
    #expect(place > 3000)
    let more = StepCounter()
    let second = indexer(slice: 1000) { _ in
      _ = more.next()
      return .max
    }
    #expect(await second.update(to: list([file])) == .done)
    let size = try Data(contentsOf: file.url).count
    #expect(more.next() <= (size - place) / 700 + 2)
    #expect(try count("rose1x") == 1)
    #expect(try count("rose400x") == 1)
  }

  /// With SQLite's own "disk is full", in the middle of writing.
  @Test
  func aFullDiskOrABrokenIndexNeverTouchesTheChats() async throws {
    let file = try chat(garden, (1...4000).map { line("rose\($0)x") }.joined())
    func seen() throws -> [String] {
      var status = stat()
      #expect(stat(file.url.path, &status) == 0)
      return [
        "\(status.st_ino) \(status.st_size) \(status.st_mode)",
        "\(status.st_mtimespec.tv_sec).\(status.st_mtimespec.tv_nsec)",
        "\(try Data(contentsOf: file.url).hashValue)",
      ]
    }
    let before = try seen()
    let tight = ChatIndexer(
      folder: folder, limits: .init(slice: 5000), freeSpace: { _ in .max }, mostPages: 40)
    #expect(await tight.update(to: list([file])) == .diskFull)
    #expect(try count("rose1x") == 1)
    #expect(try seen() == before)
    try Data(repeating: 7, count: 90_000).write(to: SearchIndex.url(in: folder))
    _ = await tight.update(to: list([file]))
    #expect(try seen() == before)
    #expect(await indexer().update(to: list([file])) == .done)
    #expect(try count("rose4000x") == 1)
    #expect(try seen() == before)
  }

  @Test
  func aNewChatOfTheSameLoopReplacesTheOld() async throws {
    let old = try chat(garden, line("rose"))
    _ = await indexer().update(to: list([old]))
    let new = Chat(loop: garden, kind: .nod, url: root.appendingPathComponent("new"))
    try line("violet").write(to: new.url, atomically: false, encoding: .utf8)
    _ = await indexer().update(to: list([new]))
    #expect(try found("rose").isEmpty)
    #expect(try found("violet") == [garden])
  }

  @Test
  func aBrokenIndexIsBuiltAnew() async throws {
    let file = try chat(garden, line("rose"))
    _ = await indexer().update(to: list([file]))
    try Data(repeating: 7, count: 9000).write(to: SearchIndex.url(in: folder))
    #expect(await indexer().update(to: list([file])) == .done)
    #expect(try found("rose") == [garden])
  }

  @Test
  func anythingButAFileIsPassedOver() async throws {
    let missing = Chat(loop: garden, kind: .nod, url: root.appendingPathComponent("missing"))
    let directory = Chat(loop: garden, kind: .claude, url: root)
    #expect(await indexer().update(to: list([missing, directory])) == .done)
  }

  @Test
  func switchingOffLeavesNoFile() async throws {
    let indexer = indexer()
    _ = await indexer.update(to: list([try chat(garden, line("rose"))]))
    try await indexer.deleteAll()
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  @Test
  func aStoppedTaskEnds() async throws {
    let all = list([try chat(garden, line("rose"))])
    let indexer = indexer()
    let task = Task {
      try? await Task.sleep(for: .seconds(60))
      return await indexer.update(to: all)
    }
    task.cancel()
    #expect(await task.value == .cancelled)
  }

  @Test
  func theLoopsNotesAreFound() async throws {
    let url = root.appendingPathComponent("log.md")
    try "first note\n\nsecond about parsley\n".write(to: url, atomically: false, encoding: .utf8)
    _ = await indexer().update(to: list([Chat(loop: garden, kind: .memory, url: url)]))
    #expect(try found("parsley") == [garden])
  }

  @Test
  func goingBackFurtherThanIsRememberedReadsTheFileAgain() async throws {
    func id(_ number: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", number) }
    func record(_ number: Int, after before: Int, _ text: String) -> String {
      """
      {"parentUuid":\(before == 0 ? "null" : "\"\(id(before))\""),"type":"user",\
      "message":{"content":"\(text)"},"uuid":"\(id(number))"}\n
      """
    }
    let url = root.appendingPathComponent("claude")
    try (1...900).map { record($0, after: $0 - 1, "rose\($0)x") }.joined()
      .write(to: url, atomically: false, encoding: .utf8)
    let file = Chat(loop: garden, kind: .claude, url: url)
    _ = await indexer(slice: 5000).update(to: list([file]))
    #expect(try count("rose900x") == 1)
    try add(record(1000, after: 50, "violet"), to: file)
    #expect(await indexer(slice: 5000).update(to: list([file])) == .done)
    #expect(try count("rose50x") == 1)
    #expect(try count("rose51x") == 0)
    #expect(try count("rose900x") == 0)
    #expect(try count("violet") == 1)
  }
}

private final class StepCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func next() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private final class Box: @unchecked Sendable {
  var task: Task<ChatIndexer.Ending, Never>?
}
