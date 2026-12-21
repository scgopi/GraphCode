import Foundation
import Testing

@testable import GraphcodeKit

/// Antigravity (`agy`) as a real backend, spiked against 1.6.1.
///
/// Flags read off the installed `agy --help`; hook payloads captured from a probe
/// `hooks.json` loaded through `--add-dir` against the real binary. The shape that matters:
/// the prompt rides `--prompt-interactive`, resume is `--conversation <id>`, folder trust
/// is per session through `--settings`, and the reporter is a workspace folder.
@Suite
struct AntigravityBackendTests {
  private let agy = CLISessionBackendKind.antigravity

  private func node(_ loopType: LoopType = .goalBased) -> LoopNode {
    LoopNode(
      title: "Ship it", loopType: loopType, goal: GoalSpec(summary: "Tests pass"),
      backend: .antigravity)
  }

  @Test
  func theSessionRunsAgyNotClaude() {
    let arguments = ZmxSessionLauncher.arguments(forNode: node()) ?? []

    #expect(arguments.contains(where: { $0.hasSuffix(#"agy "$@""#) }))
    #expect(!arguments.contains(where: { $0.contains("claude ") }))
  }

  @Test
  func thePromptRidesPromptInteractive() {
    let arguments = agy.launchArguments(
      prompt: "go", tier: .standard, settings: GraphcodeSettings())

    #expect(Array(arguments.suffix(2)) == ["--prompt-interactive", "go"])
    #expect(agy.promptFlag == "--prompt-interactive")
  }

  @Test
  func aGoalOpensWithTheGoalDirective() {
    #expect(agy.capabilities.goalDirective == "/goal")
    #expect(node().sessionPrompt?.hasPrefix("/goal ") == true)
  }

  private func trusted(_ arguments: [String]) throws -> [String]? {
    let index = try #require(arguments.firstIndex(of: "--settings"))
    let object = try JSONSerialization.jsonObject(with: Data(arguments[index + 1].utf8))
    return (object as? [String: [String]])?["trustedWorkspaces"]
  }

  @Test
  func theUnattendedDefaultSkipsPermissionsAndTrustsOnlyWhereItOpens() throws {
    // agy matches trust exactly against its cwd; the project and every attachment folder
    // would only spend typed-line bytes.
    let arguments = agy.launchArguments(
      prompt: "go", tier: .standard, settings: GraphcodeSettings(),
      workspacePaths: ["/work/repo", "/work/repo/worktrees/a", "/attachments"],
      trustedFolders: ["/work/repo/worktrees/a", "/work/repo/worktrees/a"])

    #expect(arguments.contains("--dangerously-skip-permissions"))
    #expect(try trusted(arguments) == ["/work/repo/worktrees/a"])
  }

  @Test
  func aSymlinkedFolderIsTrustedAsAgyResolvesIt() {
    // agy compares trust against its resolved cwd: trusting only `/tmp/x` left a loop
    // opened in `/private/tmp/x` parked at the trust prompt.
    #expect(
      GraphcodeSettings.AntigravityPermissions.localSpellings(of: "/tmp") == [
        "/tmp", "/private/tmp",
      ])
    #expect(GraphcodeSettings.AntigravityPermissions.localSpellings(of: "/usr") == ["/usr"])
  }

  @Test
  func aGlobalGraphLoopOpensAtHomeAndTrustsHome() throws {
    // The global graph's path names no folder, so the session opens at home — which is
    // a trust prompt like any other, and it was the one folder never trusted.
    let home = NSHomeDirectory()
    #expect(
      ZmxSessionLauncher.trustedFolders(forNode: node(), projectPath: "graphcode://global")
        == GraphcodeSettings.AntigravityPermissions.localSpellings(of: home))
    let arguments = try #require(
      ZmxSessionLauncher.arguments(forNode: node(), projectPath: "graphcode://global"))
    #expect(arguments.contains(where: { $0.contains("trustedWorkspaces") && $0.contains(home) }))
  }

  @Test
  func aRemoteFolderIsTrustedUnresolved() {
    // Only the remote host could resolve its own symlinks; realpath here answers for the
    // wrong machine.
    let location = RemoteProjectLocation(user: "dev", host: "box", remotePath: "/tmp/widget")
    #expect(
      ZmxSessionLauncher.trustedFolders(forNode: node(), projectPath: location.projectPath)
        == ["/tmp/widget", "/tmp/widget"])
    #expect(ZmxSessionLauncher.trustedFolders(forNode: node(), projectPath: "/tmp").count == 2)
  }

  @Test
  func otherBackendsAreNeverHandedTrust() {
    let claude = LoopNode(title: "x", loopType: .goalBased, goal: GoalSpec(summary: "y"))
    #expect(ZmxSessionLauncher.trustedFolders(forNode: claude, projectPath: "/tmp").isEmpty)
  }

  @Test
  func autoModeStillTrustsButAskLeavesAgyAlone() {
    let auto = agy.launchArguments(
      prompt: "go", tier: .standard,
      settings: GraphcodeSettings(antigravityPermissions: .auto), trustedFolders: ["/w"])
    #expect(auto.contains("--settings"))
    #expect(auto.contains("auto"))
    #expect(!auto.contains("--dangerously-skip-permissions"))

    let asking = agy.launchArguments(
      prompt: "go", tier: .standard,
      settings: GraphcodeSettings(antigravityPermissions: .ask), trustedFolders: ["/w"])
    #expect(!asking.contains("--settings"))
    #expect(!asking.contains("--dangerously-skip-permissions"))
    #expect(!asking.contains("--mode"))
  }

  @Test
  func aResumedSessionIsTrustedToo() {
    // A resume is a fresh process, and the trust prompt is asked per session start.
    let arguments = agy.launchArguments(
      prompt: nil, tier: .standard, settings: GraphcodeSettings(), trustedFolders: ["/w"])
    #expect(arguments.contains("--settings"))
  }

  @Test
  func noTierNamesAModelBecauseTheCatalogIsTheAccounts() {
    for tier in ModelTier.allCases {
      #expect(agy.modelArguments(for: tier).isEmpty)
    }
  }

  @Test
  func theBriefingIsAPointerInThePromptWithNoFolderGrant() {
    // Auto mode and skip-permissions read outside the workspace without asking, and a
    // grant's bytes cost the briefing itself on a deep project path.
    let arguments = agy.launchArguments(
      prompt: "go", tier: .standard, briefingPath: "/Users/x/.graphcode/briefings/b.md",
      workspacePaths: ["/work"])

    #expect(!agy.briefingNeedsDirectoryGrant)
    #expect(!arguments.contains("--add-dir"))
    #expect(arguments.last?.contains("/Users/x/.graphcode/briefings/b.md") == true)
    #expect(arguments.last?.hasSuffix(" go") == true)
  }

  @Test
  func theReporterIsAWorkspaceFolder() {
    let folder = URL(fileURLWithPath: "/Users/x/.graphcode/hooks/antigravity")

    #expect(agy.presenceArguments(hooksFile: folder) == ["--add-dir", folder.path])
    #expect(agy.presenceArguments(hooksFile: nil).isEmpty)
    #expect(agy.presenceEnvironment(hooksFile: folder).isEmpty)
  }

  @Test
  func resumeNamesTheExactConversation() {
    // `--continue` picks the most recent conversation, which with several loops is
    // somebody else's.
    #expect(agy.supportsResume)
    #expect(agy.resumeArguments(sessionID: "abc") == ["--conversation", "abc"])
  }

  @Test
  func theHooksFileNamesItsScriptRelatively() throws {
    let object = try JSONSerialization.jsonObject(
      with: Data(AntigravityPresenceHooks.hooksJSON.utf8))
    let hook = try #require((object as? [String: [String: Any]])?["graphcode-presence"])

    for event in ["SessionStart", "PreInvocation", "PreToolUse", "Stop"] {
      #expect(hook[event] != nil, "\(event) is not hooked")
    }
    #expect(AntigravityPresenceHooks.hooksJSON.contains("./graphcode-report.sh"))
    #expect(!AntigravityPresenceHooks.hooksJSON.contains("/Users/"))
  }

  @Test
  func aRemoteLaunchWritesAndAddsItsReporter() throws {
    let remoteNode = LoopNode(
      title: "Ship it", loopType: .goalBased, goal: GoalSpec(summary: "Tests pass"),
      backend: .antigravity, state: .running)
    let location = RemoteProjectLocation(
      user: "dev", host: "build-box", remotePath: "/home/dev/widget")
    let invocation = try #require(
      ZmxSessionLauncher.remoteEnsureInvocation(forNode: remoteNode, at: location))
    let command = try #require(invocation.last)

    #expect(command.contains("graphcode-report.sh"))
    #expect(command.contains("--add-dir"))
    #expect(command.contains(".graphcode/hooks/antigravity"))
  }

  @Test
  func itHostsEveryLoopType() {
    for loopType in [LoopType.goalBased, .turnBased, .sketch, .timeBased, .composite] {
      #expect(agy.canHost(loopType), "\(loopType)")
    }
    #expect(CLISessionBackendKind.offerableAsDefault.contains(.antigravity))
    #expect(CLISessionBackendKind(rawValue: "antigravity") == .antigravity)
  }

  @Test
  func settingsRoundTripAndDefaultToSkippingPermissions() throws {
    let decoded = try JSONDecoder().decode(GraphcodeSettings.self, from: Data("{}".utf8))
    #expect(decoded.antigravityPermissions == .skipPermissions)

    var settings = GraphcodeSettings()
    settings.antigravityPermissions = .ask
    let data = try JSONEncoder().encode(settings)
    let back = try JSONDecoder().decode(GraphcodeSettings.self, from: data)
    #expect(back.antigravityPermissions == .ask)
  }

  @Test
  func theHeadlessInvocationIsPrintMode() {
    #expect(
      SummaryModelWriter.invocation(forBackend: .antigravity, prompt: "say hi")
        == ["agy", "-p", "say hi"])
  }
}

/// The report script, run under `/bin/sh` against a fake `zmx` that records its arguments,
/// with payloads shaped as agy 1.6.1 sends them.
@Suite
struct AntigravityReportScriptTests {
  private struct Run {
    let stdout: String
    let zmxCalls: [String]
    let sessions: URL
  }

  private let nodeID = UUID()

  private func run(_ event: String, payload: String, files: [String: String] = [:]) throws -> Run {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-report-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let calls = root.appendingPathComponent("calls")
    let zmx = root.appendingPathComponent("zmx")
    try "#!/bin/sh\necho \"$*\" >> '\(calls.path)'\n".write(
      to: zmx, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: zmx.path)
    for (name, contents) in files {
      try contents.write(
        to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    let script = root.appendingPathComponent("report.sh")
    try AntigravityPresenceHooks.reportScript(
      zmxPath: zmx.path, sessionsDirectory: PresenceHooks.singleQuoted(sessions.path)
    ).write(to: script, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script.path, event]
    process.environment = [
      "ZMX_SESSION": "\(SurfaceRef.zmxSessionPrefix)\(nodeID.uuidString)",
      "PATH": "/usr/bin:/bin",
    ]
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    input.fileHandleForWriting.write(
      Data(payload.replacingOccurrences(of: "ROOT", with: root.path).utf8))
    try input.fileHandleForWriting.close()
    let stdout =
      String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    process.waitUntilExit()
    let zmxCalls =
      (try? String(contentsOf: calls, encoding: .utf8))?
      .split(separator: "\n").map(String.init) ?? []
    // Copied out before `defer` removes the root.
    let kept = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-sessions-\(UUID().uuidString)", isDirectory: true)
    if FileManager.default.fileExists(atPath: sessions.path) {
      try FileManager.default.copyItem(at: sessions, to: kept)
    }
    return Run(stdout: stdout, zmxCalls: zmxCalls, sessions: kept)
  }

  private var session: String { "\(SurfaceRef.zmxSessionPrefix)\(nodeID.uuidString)" }

  @Test
  func sessionStartBanksTheRootConversationAndReportsBusy() throws {
    let result = try run(
      "start",
      payload: #"{"conversationId":"sub-1","cwd":"/work/repo","hookEventName":"SessionStart","#
        + #""rootConversationId":"94a71d25-a31f"}"#)
    defer { try? FileManager.default.removeItem(at: result.sessions) }

    #expect(result.stdout == "{}\n")
    #expect(result.zmxCalls == ["set \(session) presence=busy activity="])
    let id = try String(
      contentsOf: result.sessions.appendingPathComponent("\(nodeID.uuidString).id"),
      encoding: .utf8)
    #expect(id == "94a71d25-a31f")
    let history = try String(
      contentsOf: result.sessions.appendingPathComponent("\(nodeID.uuidString).history"),
      encoding: .utf8)
    #expect(history.hasSuffix(" 94a71d25-a31f /work/repo\n"))
  }

  @Test
  func aToolCallNamesWhatTheSessionIsDoing() throws {
    let result = try run(
      "tool",
      payload: #"{"hookEventName":"PreToolUse","toolCall":{"args":{"CommandLine":"make check","#
        + #""WaitMsBeforeAsync":5000},"id":"call_1","name":"run_command"}}"#)
    #expect(result.stdout == "{}\n")
    #expect(result.zmxCalls == ["set \(session) presence=busy activity=running_20make_20check"])

    let edit = try run(
      "tool",
      payload: #"{"toolCall":{"args":{"Path":"/w/a_b.swift","Replacement":"x"},"#
        + #""id":"c","name":"edit_file"}}"#)
    #expect(edit.zmxCalls == ["set \(session) presence=busy activity=editing_20a_5Fb.swift"])

    // agy's payloads escape `&` as `&`, which would otherwise read as "u0026".
    let chained = try run(
      "tool",
      payload: #"{"toolCall":{"args":{"CommandLine":"make && make test"},"#
        + #""id":"c","name":"run_command"}}"#)
    #expect(
      chained.zmxCalls == ["set \(session) presence=busy activity=running_20make_20make_20test"])

    // An escaped quote inside a value ended the field there: `echo "x"` read "running echo".
    let quoted = try run(
      "tool",
      payload: #"{"toolCall":{"args":{"CommandLine":"echo \"hello there\""},"#
        + #""id":"c","name":"run_command"}}"#)
    #expect(
      quoted.zmxCalls == ["set \(session) presence=busy activity=running_20echo_20hello_20there"])
  }

  @Test
  func aSubAgentStoppingLeavesTheSessionBusy() throws {
    let result = try run(
      "stop",
      payload: #"{"continuationActive":false,"fullyIdle":false,"hookEventName":"Stop"}"#)
    #expect(result.stdout == "{}\n")
    #expect(result.zmxCalls.isEmpty)
  }

  @Test
  func aGoalThatKeepsGoingIsNotIdle() throws {
    let result = try run(
      "stop", payload: #"{"continuationActive": true, "fullyIdle": true}"#)
    #expect(result.zmxCalls.isEmpty)
  }

  @Test
  func aFullyIdleStopReportsIdleAndUsage() throws {
    let transcript = [
      #"{"step_index": 0, "source": "USER", "content": "go"}"#,
      #"{"step_index": 1, "type": "PLANNER_RESPONSE", "input_tokens": 11628, "#
        + #""cache_read_tokens": 0, "output_tokens": 479}"#,
      #"{"step_index": 3, "type": "PLANNER_RESPONSE", "input_tokens": 2723, "#
        + #""cache_read_tokens": 9415, "output_tokens": 70}"#,
    ].joined(separator: "\n")
    let result = try run(
      "stop",
      payload: #"{"continuationActive":false,"fullyIdle":true,"transcriptPath":"ROOT/t.jsonl"}"#,
      files: ["t.jsonl": transcript])

    #expect(result.stdout == "{}\n")
    #expect(
      result.zmxCalls == [
        "set \(session) presence=idle activity=",
        "set \(session) usage=input.23766_output.549",
      ])
  }

  @Test
  func outsideAGraphcodeSessionItOnlyAnswers() throws {
    let script = AntigravityPresenceHooks.reportScript(
      zmxPath: "/nonexistent/zmx", sessionsDirectory: "'/nonexistent'")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script, "sh", "start"]
    process.environment = ["PATH": "/usr/bin:/bin"]
    let output = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    try process.run()
    let stdout =
      String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    process.waitUntilExit()
    #expect(stdout == "{}\n")
    #expect(process.terminationStatus == 0)
  }
}
