import Foundation
import Testing

@testable import GraphcodeKit

/// `KeptConversationTests`, for the script that starts a loop on a host.
@Suite
struct KeptConversationOnHostTests {
  private let location = RemoteProjectLocation(
    user: "dev", host: "build-box", port: 2222, remotePath: "/tmp")

  private func goalNode(_ id: UUID = UUID(), state: LoopState = .running) -> LoopNode {
    LoopNode(
      id: id, title: "Fix", loopType: .goalBased, goal: GoalSpec(summary: "tests pass"),
      state: state)
  }

  private func ensure(on host: ScriptedHost) throws -> String {
    try #require(
      ZmxSessionLauncher.remoteCreateScript(
        forNode: goalNode(host.nodeID), freshRun: "zmx run fresh", at: location,
        settings: GraphcodeSettings()))
  }

  /// The create script as the ensure runs it, behind the listing it judges by.
  private func sweep(_ host: ScriptedHost) throws {
    let probe = ZmxSessionLauncher.livenessProbeFragment(
      zmxPath: "zmx", sessionName: host.name, agent: nil)
    try host.run("\(probe); \(ensure(on: host))")
  }

  /// `sweep`, and what the ensure does with a session that has ended before it launches.
  @discardableResult
  private func sweepAfterEnd(_ host: ScriptedHost, exitCode: Int = 1, words: String) throws
    -> String
  {
    try host.set(listing: host.husk(exitCode: exitCode), launch: "exit 0")
    try host.write(words, to: "words")
    let probe = ZmxSessionLauncher.livenessProbeFragment(
      zmxPath: "zmx", sessionName: host.name, agent: nil)
    let end = ZmxSessionLauncher.endFinishedSessionFragment(sessionName: host.name)
    try host.run("{ \(probe); \(end)\(ensure(on: host)); } >\"$HOME/said\"")
    return host.read("said") ?? ""
  }

  @Test
  func aResumeThatKeepsEndingIsReportedWithItsConversationKept() throws {
    let host = try ScriptedHost()
    try host.bank("abc-123")
    try sweep(host)
    let node = goalNode(host.nodeID)
    for end in 1...3 {
      let said = try sweepAfterEnd(host, exitCode: 137, words: "Killed: 9")
      let report = KeptConversation.report(on: node, printedBy: said)
      if end == 3, case .trouble(let failure) = report {
        #expect(failure.title.contains("137"))
      } else {
        #expect(report == nil)
      }
    }

    let said = try sweepAfterEnd(host, exitCode: 137, words: "Killed: 9")

    guard case .failed(let failure) = KeptConversation.report(on: node, printedBy: said) else {
      Issue.record("no report: \(said)")
      return
    }
    #expect(failure.keepsConversation == true)
    #expect(failure.title == "Claude Code ended right after each start (code 137)")
    #expect(host.id == "abc-123")
    #expect(host.launches.filter { $0 != "kill" } == ["resume", "resume", "resume", "resume"])

    // The restart that a person asks for after that.
    try host.set(listing: "", launch: "exit 0")
    try sweep(host)
    #expect(host.launches.last == "resume")
  }

  @Test(arguments: KeptConversation.refusals)
  func aConversationTheAgentDoesNotKnowStartsFreshAndStaysOnRecord(refusal: String) throws {
    let host = try ScriptedHost()
    try host.bank("abc-123")
    try sweep(host)
    let words = refusal.replacingOccurrences(of: "%", with: "abc-123")
    let broken = words.enumerated().map {
      $0.offset % 20 == 19 ? "\($0.element)\r\n" : "\($0.element)"
    }
    #expect(try sweepAfterEnd(host, words: broken.joined()) == "")

    #expect(host.launches == ["resume", "kill", "fresh"])
    #expect(host.id == nil)
    let history = host.read(".graphcode/sessions/\(host.nodeID.uuidString).history")
    #expect(history?.contains(" abc-123 ") == true)
  }

  @Test
  func theWordsAboutAnotherConversationOrAMovedProjectSayNothing() throws {
    let host = try ScriptedHost()
    try host.bank("abc-123")
    try sweep(host)
    try sweepAfterEnd(host, words: "No conversation found with session ID: other")
    #expect(host.launches.last == "resume")

    try FileManager.default.createDirectory(
      at: host.home.appendingPathComponent(".claude/projects/-old-place"),
      withIntermediateDirectories: true)
    try host.write("{}", to: ".claude/projects/-old-place/abc-123.jsonl")
    try sweepAfterEnd(host, words: "No conversation found with session ID: abc-123")
    #expect(host.launches.last == "resume")
    #expect(host.id == "abc-123")
  }
}
