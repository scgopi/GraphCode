import Foundation
import Testing

@testable import graphcode

@Suite
struct SideDiffTests {
  @Test
  func readsLinesThatLookLikeHeaders() throws {
    let diff = """
      diff --git a/q.sql b/q.sql
      index 1..2 100644
      --- a/q.sql
      +++ b/q.sql
      @@ -1,3 +1,3 @@ select
       keep
      --- a comment
      +++ b/not-a-file
       end
      \\ No newline at end of file
      diff --git a/old name.txt b/new name.txt
      similarity index 90%
      rename from old name.txt
      rename to new name.txt
      diff --git a/logo.png b/logo.png
      new file mode 100644
      Binary files /dev/null and b/logo.png differ
      """
    let files = SideDiffParser.files(from: diff)
    try #require(files.count == 3)
    #expect(files[0].path == "q.sql")
    #expect(
      files[0].hunks[0].lines.map(\.text) == ["keep", "-- a comment", "++ b/not-a-file", "end"])
    #expect(files[0].hunks[0].lines.map(\.new) == [1, nil, 2, 3])
    #expect((files[0].added, files[0].removed) == (1, 1))
    #expect(files[1].path == "new name.txt")
    #expect(files[1].status == .renamed(from: "old name.txt"))
    #expect(files[2].isBinary && files[2].status == .added)
  }

  @Test
  func everyRowHasANameOfItsOwn() {
    let hunk = { (first: Int) in
      SideDiffFile.Hunk(
        header: "@@", lines: (first..<first + 2).map { .init(id: $0, kind: .context, text: "") })
    }
    let files = ["a", "b"].map { SideDiffFile(path: $0, hunks: [hunk(0), hunk(2)]) }
    let names = files.flatMap { SideDiffRow.rows(of: $0, limit: 3).map(\.id) }
    #expect(names.count == 10)
    #expect(Set(names).count == 10)
  }

  private func repository() async throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-diff-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func git(_ arguments: String..., in directory: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments =
      ["-C", directory.path, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "git \(arguments)")
  }

  @Test
  func readsARealRepository() async throws {
    let directory = try await repository()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = SideDiffClient.liveValue
    await #expect(throws: SideDiffClient.Failure.notARepository) {
      try await client.load(directory.path, .uncommitted)
    }
    try git("init", "-q", "-b", "main", in: directory)
    let file = directory.appendingPathComponent("ä file.txt")
    try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
    #expect(try await client.load(directory.path, .uncommitted).map(\.added) == [2])

    try git("add", ".", in: directory)
    try git("commit", "-qm", "a", in: directory)
    #expect(try await client.load(directory.path, .uncommitted).isEmpty)
    try git("checkout", "-qb", "work", in: directory)
    try "one\n2\n".write(to: file, atomically: true, encoding: .utf8)
    try git("commit", "-qam", "b", in: directory)
    try "new\n".write(
      to: directory.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)

    let folder = directory.appendingPathComponent("sub", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(try await client.load(folder.path, .uncommitted).map(\.path) == ["b.txt"])
    #expect(try await client.load(directory.path, .branch).map(\.path) == ["ä file.txt", "b.txt"])
  }

  @Test
  func aLargeDiffIsReadToItsEnd() async throws {
    let directory = try await repository()
    defer { try? FileManager.default.removeItem(at: directory) }
    try git("init", "-q", in: directory)
    let file = directory.appendingPathComponent("big.txt")
    try "x\n".write(to: file, atomically: true, encoding: .utf8)
    try git("add", ".", in: directory)
    try git("commit", "-qm", "a", in: directory)
    try (0..<60_000).map { "line \($0)" }.joined(separator: "\n")
      .write(to: file, atomically: true, encoding: .utf8)
    let files = try await SideDiffClient.liveValue.load(directory.path, .uncommitted)
    #expect(files.first?.added == 60_000)
  }
}
