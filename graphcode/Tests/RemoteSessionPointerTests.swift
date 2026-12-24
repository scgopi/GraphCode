import Foundation
import Testing

@testable import GraphcodeKit

/// A remote loop's conversation is found through `~/.graphcode/sessions/<node>.id` on its
/// host, and a resume removes that file before it starts, counting on Claude's
/// `SessionStart` hook to write it back. A host whose Claude Code does not export
/// `$CLAUDE_CODE_SESSION_ID` never wrote it back, so a loop moved Mac → host resumed once
/// and then dragged home with no conversation. These run the emitted shell for real.
@Suite
struct RemoteSessionPointerTests {
  private let nodeID = UUID()

  private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-pointer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Runs `script` under `/bin/sh` with `home` as `$HOME`, `stdin` from a file, and
  /// returns stdout's bytes.
  @discardableResult
  private func sh(
    _ script: String, home: URL, stdin: URL? = nil, environment: [String: String] = [:]
  ) throws -> Data {
    let out = home.appendingPathComponent("stdout-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: out.path, contents: nil)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
      .merging(environment) { $1 }
    process.standardInput =
      try stdin.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
    process.standardOutput = try FileHandle(forWritingTo: out)
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return try Data(contentsOf: out)
  }

  private func archiveMembers(_ data: Data, in home: URL) throws -> [String] {
    let tarball = home.appendingPathComponent("fetched.tar")
    try data.write(to: tarball)
    let listing = try sh("tar -tf \(tarball.path)", home: home)
    return String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
  }

  private var sessions: String { PresenceHooks.remoteSessionsExpression }

  private func idFile(_ home: URL) -> URL {
    home.appendingPathComponent(".graphcode/sessions/\(nodeID.uuidString).id")
  }

  // MARK: - The hook

  @Test
  func theHookBanksTheIDFromItsStdinWhenClaudeDoesNotExportIt() throws {
    let home = try scratch()
    let event = home.appendingPathComponent("event.json")
    try Data(
      #"{"session_id":"abc-123","transcript_path":"/x/abc-123.jsonl","source":"resume"}"#.utf8
    ).write(to: event)

    try sh(
      PresenceHooks.captureSessionID(sessionsDirectory: sessions), home: home, stdin: event,
      environment: ["ZMX_SESSION": SurfaceRef.zmxSessionPrefix + nodeID.uuidString])

    #expect(try String(contentsOf: idFile(home), encoding: .utf8) == "abc-123")
  }

  @Test
  func theHookStillPrefersTheExportedIDAndIgnoresSessionsItDidNotStart() throws {
    let home = try scratch()
    let event = home.appendingPathComponent("event.json")
    try Data(#"{"session_id":"from-stdin"}"#.utf8).write(to: event)
    let hook = PresenceHooks.captureSessionID(sessionsDirectory: sessions)

    try sh(hook, home: home, stdin: event, environment: ["CLAUDE_CODE_SESSION_ID": "from-env"])
    #expect(!FileManager.default.fileExists(atPath: idFile(home).path))

    try sh(
      hook, home: home, stdin: event,
      environment: [
        "ZMX_SESSION": SurfaceRef.zmxSessionPrefix + nodeID.uuidString,
        "CLAUDE_CODE_SESSION_ID": "from-env",
      ])
    #expect(try String(contentsOf: idFile(home), encoding: .utf8) == "from-env")
  }

  // MARK: - Moved to the host, resumed, fetched back

  @Test
  func aLoopMovedToAHostAndResumedThereStillFetchesItsTranscript() throws {
    let home = try scratch()
    let repo = home.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    let location = RemoteProjectLocation(user: "dev", host: "box", remotePath: repo.path)
    let artifact = SessionTransplant.Artifact(
      backend: .claudeCode, sessionID: "old", sourceWorkingDirectory: "/Users/me/repo",
      files: ["transcript.jsonl": Data("{}\n".utf8)])

    let staged = home.appendingPathComponent("staged", isDirectory: true)
    try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
    try Data("{}\n".utf8).write(to: staged.appendingPathComponent("fresh.jsonl"))
    let stream = home.appendingPathComponent("in.tar")
    try sh("tar -cf \(stream.path) -C \(staged.path) fresh.jsonl", home: home)
    let install = try #require(
      SessionTransplant.remoteInstallScript(
        for: artifact, freshID: "fresh", nodeID: nodeID, at: location))
    try sh(install, home: home, stdin: stream)
    #expect(try String(contentsOf: idFile(home), encoding: .utf8) == "fresh")

    // The ensure's resume consumes the pointer; this host's hook never writes it back.
    try FileManager.default.removeItem(at: idFile(home))

    let node = LoopNode(
      id: nodeID, title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
    let fetch = try #require(SessionTransplant.remoteExportScript(forNode: node, at: location))
    #expect(try archiveMembers(sh(fetch, home: home), in: home) == ["fresh.jsonl"])
  }

  @Test
  func theFetchPrefersThePointerOverTheHistory() throws {
    let home = try scratch()
    let directory = home.appendingPathComponent(".graphcode/sessions", isDirectory: true)
    let projects = home.appendingPathComponent(".claude/projects/-repo", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    for id in ["older", "newer"] {
      try Data("{}\n".utf8).write(to: projects.appendingPathComponent("\(id).jsonl"))
    }
    try Data("1 older /repo\n2 newer /repo\n".utf8)
      .write(to: directory.appendingPathComponent("\(nodeID.uuidString).history"))
    let node = LoopNode(
      id: nodeID, title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "ship"))
    let fetch = try #require(
      SessionTransplant.remoteExportScript(
        forNode: node, at: RemoteProjectLocation(user: "d", host: "b", remotePath: "/repo")))

    #expect(try archiveMembers(sh(fetch, home: home), in: home) == ["newer.jsonl"])
    try Data("older".utf8).write(to: idFile(home))
    #expect(try archiveMembers(sh(fetch, home: home), in: home) == ["older.jsonl"])
  }
}
