import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@MainActor
struct NodInstructionWordsTests {
  private func file(_ path: String, _ problem: String? = nil, isUnused: Bool? = nil)
    -> NodEvent.Instructions
  {
    .init(path: path, problem: problem, isUnused: isUnused)
  }

  @Test
  func theFilesAreNamedFromTheHomeFolder() {
    let files = [
      file("/Users/ann/.graphcode/AGENTS.md"), file("/home/ann/.claude/CLAUDE.md"),
      file("/root/.copilot/copilot-instructions.md"),
    ]
    #expect(
      NodInstructionWords.lines(files) == [
        "Uses your instructions: ~/.graphcode/AGENTS.md, ~/.claude/CLAUDE.md, "
          + "~/.copilot/copilot-instructions.md"
      ])
    #expect(
      NodInstructionWords.name("/Volumes/Users/ann/AGENTS.md") == "/Volumes/Users/ann/AGENTS.md")
    #expect(NodInstructionWords.lines([]).isEmpty)
  }

  @Test
  func aFileThatIsNotUsedIsNotNamedAsUsed() {
    let files = [
      file("/Users/ann/a.md", "Too long: only the first 40,000 characters are used."),
      file("/Users/ann/b.md", "Not used: it cannot be read.", isUnused: true),
    ]
    #expect(
      NodInstructionWords.lines(files) == [
        "Uses your instructions: ~/a.md",
        "~/a.md: Too long: only the first 40,000 characters are used.",
        "~/b.md: Not used: it cannot be read.",
      ])
    #expect(NodInstructionWords.lines([files[1]]).count == 1)
  }

  @Test
  func manyFilesAreCounted() {
    let files = (1...6).map { file("/Users/ann/\($0).md") }
    #expect(
      NodInstructionWords.lines(files) == ["Uses your instructions: ~/1.md, ~/2.md, ~/3.md, 3 more"]
    )
    #expect(NodInstructionWords.lines(Array(files.prefix(4))).first?.hasSuffix("~/4.md") == true)
  }

  @Test
  func manyProblemsAreCounted() {
    let files = (1...6).map { file("/Users/ann/\($0).md", "Not used: why.", isUnused: true) }
    #expect(
      NodInstructionWords.lines(files) == [
        "~/1.md: Not used: why.", "~/2.md: Not used: why.", "~/3.md: Not used: why.",
        "3 more files are cut or left out.",
      ])
    #expect(NodInstructionWords.lines(Array(files.prefix(4))).count == 4)
  }

  private func rows(_ fields: [String: Any]) -> [String] {
    var log = NodLog()
    var start: [String: Any] = [
      "engine": "claude", "model": "m", "conversationID": "c", "resumed": false,
    ]
    start.merge(fields) { $1 }
    log.add("sessionStarted", start)
    log.add("turnStarted", ["turn": 1, "origin": "user"])
    let input = NodRowInput(
      transcript: log.transcript, showsCompacted: false, hasAfterTurn: false,
      style: NodMarkdownStyle())
    return NodRowBuilder().allRows(input).compactMap { row in
      if case .note(let text) = row.content { return text } else { return nil }
    }
  }

  @Test
  func theyStandAboveTheFirstMessage() {
    let files: [[String: Any]] = [["path": "/Users/ann/.claude/CLAUDE.md"]]
    #expect(
      rows(["instructions": files]) == ["Uses your instructions: ~/.claude/CLAUDE.md"])
    #expect(rows([:]).isEmpty, "a chat of an earlier Nod says nothing")
  }
}
