import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct ClaudeTitleEdgeCaseTests {
  private let project = ProjectRef(path: "/tmp/claude-title-edge", name: "claude-title-edge")

  /// Renaming a local Claude loop inside a composite must forward the title sync closures
  /// through the child store so `.title` is written (and cleaned up on delete).
  @Test
  func compositeChildStoreForwardsSessionTitleClosuresOnRenameAndDelete() async {
    let compositeID = UUID()
    let childID = UUID()
    let synced = LockIsolated<[(UUID, String)]>([])
    let applied = LockIsolated<[(UUID, String)]>([])
    let removed = LockIsolated<[UUID]>([])
    let child = LoopNode(
      id: childID, title: "ChildOld", loopType: .goalBased,
      goal: GoalSpec(summary: "Work"), backend: .claudeCode)
    let subGraph = LoopGraph(
      project: ProjectRef(path: "Comp-subgraph", name: "Comp"), nodes: [child])
    let composite = LoopNode(
      id: compositeID, title: "Comp", loopType: .composite, backend: .claudeCode,
      subGraph: subGraph)
    let store = GraphStore(
      graph: LoopGraph(project: project, nodes: [composite]),
      onReadCurrentSessionTitle: { node, _ in node.id == childID ? "InSessionName" : nil },
      onSyncSessionTitle: { id, title in synced.withValue { $0.append((id, title)) } },
      onRecordAppliedSessionTitle: { id, title in applied.withValue { $0.append((id, title)) } },
      onRemoveSessionTitle: { id in removed.withValue { $0.append(id) } })

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(.renameNode(childID, title: "ChildNew"))
      #expect(
        await store.graph.nodes[id: compositeID]?.subGraph?.nodes[id: childID]?.title == "ChildNew")
      #expect(applied.value.contains { $0.0 == childID && $0.1 == "InSessionName" })
      #expect(synced.value.contains { $0.0 == childID && $0.1 == "ChildNew" })

      await store.handle(.deleteNode(compositeID))
      #expect(removed.value.contains(childID))
    }
  }

  /// A `--name` launch/resume always updates BOTH `.applied-title` and `.title` so a stale
  /// `.title` can never revert the launched name when the hook next fires.
  @Test
  func recordLaunchTitleOverwritesStaleDesiredTitleAndHookEmitsNothing() throws {
    let nodeID = UUID()
    defer { SessionNaming.removeTitleState(forNodeID: nodeID) }
    SessionNaming.writeDesiredTitle("StaleOld", forNodeID: nodeID)

    let node = LoopNode(
      id: nodeID, title: "LaunchedNew", loopType: .goalBased,
      goal: GoalSpec(summary: "Go"), backend: .claudeCode)
    SessionNaming.$rampOverride.withValue(true) {
      SessionNaming.recordLaunchTitle(for: node)
    }

    #expect(SessionNaming.readAppliedTitle(forNodeID: nodeID) == "LaunchedNew")
    #expect(SessionNaming.readDesiredTitle(forNodeID: nodeID) == "LaunchedNew")

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-launch-sync-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rampFlag = root.appendingPathComponent("session-naming.on")
    try "".write(to: rampFlag, atomically: true, encoding: .utf8)
    try "LaunchedNew".write(
      to: sessions.appendingPathComponent("\(nodeID.uuidString).title"),
      atomically: true, encoding: .utf8)
    try "LaunchedNew".write(
      to: sessions.appendingPathComponent("\(nodeID.uuidString).applied-title"),
      atomically: true, encoding: .utf8)
    let scriptURL = root.appendingPathComponent("session-title.sh")
    try PresenceHooks.sessionTitleScript(
      sessionsDirectory: PresenceHooks.singleQuoted(sessions.path),
      rampFlagPath: PresenceHooks.singleQuoted(rampFlag.path)
    ).write(to: scriptURL, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [scriptURL.path, "SessionStart"]
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": root.path,
      "ZMX_SESSION": SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName,
    ]
    let inPipe = Pipe()
    let outPipe = Pipe()
    process.standardInput = inPipe
    process.standardOutput = outPipe
    try process.run()
    inPipe.fileHandleForWriting.write(
      Data(#"{"source":"startup","session_title":"LaunchedNew"}"#.utf8))
    try? inPipe.fileHandleForWriting.close()
    let output = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(output.isEmpty)
  }

  /// Slow-path hook execution on a ~1.2 MB prompt payload must stay linear and bounded
  /// (well under 1s, never quadratic).
  @Test
  func hookHandlesOverOneMegabytePayloadInBoundedLinearTime() throws {
    let nodeID = UUID()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-big-payload-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rampFlag = root.appendingPathComponent("session-naming.on")
    try "".write(to: rampFlag, atomically: true, encoding: .utf8)
    try "RenamedAfterBigPrompt".write(
      to: sessions.appendingPathComponent("\(nodeID.uuidString).title"),
      atomically: true, encoding: .utf8)
    try "OldApplied".write(
      to: sessions.appendingPathComponent("\(nodeID.uuidString).applied-title"),
      atomically: true, encoding: .utf8)
    let scriptURL = root.appendingPathComponent("session-title.sh")
    try PresenceHooks.sessionTitleScript(
      sessionsDirectory: PresenceHooks.singleQuoted(sessions.path),
      rampFlagPath: PresenceHooks.singleQuoted(rampFlag.path)
    ).write(to: scriptURL, atomically: true, encoding: .utf8)

    let chunk = #"explain \"session_title\": \"Fake\" \\ "# + String(repeating: "a", count: 960)
    let bigPrompt = String(repeating: chunk, count: 1200)
    let payload =
      #"{"hook_event_name":"UserPromptSubmit","prompt":""# + bigPrompt
      + #"","session_title":"OldApplied"}"#
    #expect(payload.utf8.count > 1_100_000)

    let clock = ContinuousClock()
    let start = clock.now
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [scriptURL.path, "UserPromptSubmit"]
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": root.path,
      "ZMX_SESSION": SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName,
    ]
    let inPipe = Pipe()
    let outPipe = Pipe()
    process.standardInput = inPipe
    process.standardOutput = outPipe
    try process.run()
    let payloadData = Data(payload.utf8)
    DispatchQueue.global().async {
      inPipe.fileHandleForWriting.write(payloadData)
      try? inPipe.fileHandleForWriting.close()
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let elapsed = clock.now - start

    #expect(process.terminationStatus == 0)
    #expect(elapsed < .seconds(2))
    let parsed = try #require(
      JSONSerialization.jsonObject(with: outData) as? [String: Any])
    let specific = try #require(parsed["hookSpecificOutput"] as? [String: Any])
    #expect(specific["sessionTitle"] as? String == "RenamedAfterBigPrompt")
  }

  /// Reopening a resolved local Claude loop reconciles any `/rename` from before its
  /// session ended so `--resume --name` carries that title instead of overwriting it.
  @Test
  func resumingResolvedLoopReconcilesInSessionRenameBeforeResume() async {
    let nodeID = UUID()
    let resumedTitles = LockIsolated<[String]>([])
    let synced = LockIsolated<[(UUID, String)]>([])
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [
          LoopNode(
            id: nodeID, title: "OriginalDone", loopType: .goalBased,
            goal: GoalSpec(summary: "Done"), backend: .claudeCode,
            sessionTitle: "OriginalDone", state: .succeeded)
        ]),
      onReadCurrentSessionTitle: { _, _ in "RenamedWhileResolved" },
      onSessionAlive: { _, _ in false },
      onResumeSession: { node, _ in
        resumedTitles.withValue { $0.append(node.title) }
        return true
      },
      onSyncSessionTitle: { id, title in synced.withValue { $0.append((id, title)) } })

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(.resumeSession(nodeID))
    }

    #expect(await store.graph.nodes[id: nodeID]?.title == "RenamedWhileResolved")
    #expect(resumedTitles.value == ["RenamedWhileResolved"])
    #expect(synced.value.last?.1 == "RenamedWhileResolved")
  }

  /// Double quotes in BOTH desired `.title` and `.applied-title` (including trailing quotes)
  /// must round-trip intact through `read_file` without splitting on `RS="\""`.
  @Test
  func hookPreservesDoubleQuotesInDesiredAndAppliedTitles() throws {
    let nodeID = UUID()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-quotes-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rampFlag = root.appendingPathComponent("session-naming.on")
    try "".write(to: rampFlag, atomically: true, encoding: .utf8)

    let oldApplied = #"Old "quoted" title""#
    let newDesired = #"New "quoted" title""#
    let titleURL = sessions.appendingPathComponent("\(nodeID.uuidString).title")
    let appliedURL = sessions.appendingPathComponent("\(nodeID.uuidString).applied-title")
    try newDesired.write(to: titleURL, atomically: true, encoding: .utf8)
    try oldApplied.write(to: appliedURL, atomically: true, encoding: .utf8)

    let scriptURL = root.appendingPathComponent("session-title.sh")
    try PresenceHooks.sessionTitleScript(
      sessionsDirectory: PresenceHooks.singleQuoted(sessions.path),
      rampFlagPath: PresenceHooks.singleQuoted(rampFlag.path)
    ).write(to: scriptURL, atomically: true, encoding: .utf8)

    let stdinJSON = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_title": oldApplied,
      "prompt": "hi",
    ])
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [scriptURL.path, "UserPromptSubmit"]
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": root.path,
      "ZMX_SESSION": SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName,
    ]
    let inPipe = Pipe()
    let outPipe = Pipe()
    process.standardInput = inPipe
    process.standardOutput = outPipe
    try process.run()
    inPipe.fileHandleForWriting.write(stdinJSON)
    try? inPipe.fileHandleForWriting.close()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    #expect(process.terminationStatus == 0)
    let parsed = try #require(JSONSerialization.jsonObject(with: outData) as? [String: Any])
    let specific = try #require(parsed["hookSpecificOutput"] as? [String: Any])
    #expect(specific["sessionTitle"] as? String == newDesired)
    #expect((try? String(contentsOf: appliedURL, encoding: .utf8)) == newDesired)
  }
}
