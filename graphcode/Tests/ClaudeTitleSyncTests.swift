import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// End-to-end tests for keeping Claude Code session names synchronized with loop titles:
/// 1. Holding blank-titled Claude launches briefly for a suggested title (daemon + pane).
/// 2. Delivering title updates through Claude hooks (`SessionStart` / `UserPromptSubmit`)
///    instead of typing `/rename` into the live PTY.
/// 3. Reconciling `/rename` typed inside Claude with sidebar renames via three-way
///    comparison without ping-pong or clobbering `--name` records.
@Suite
struct ClaudeTitleSyncTests {
  private let project = ProjectRef(path: "/tmp/claude-title-sync", name: "claude-title-sync")

  private func attach(to store: GraphStore) async -> Int32 {
    let descriptor = open("/dev/null", O_WRONLY)
    await store.addConnection(id: UUID(), fileDescriptor: descriptor)
    return descriptor
  }

  private func claudeNode(
    id: UUID = UUID(), title: String = "FixAuth", loopType: LoopType = .goalBased,
    state: LoopState = .running, sessionTitle: String? = nil, awaitingTitleUntil: Date? = nil
  ) -> LoopNode {
    LoopNode(
      id: id, title: title, loopType: loopType,
      goal: loopType == .goalBased ? GoalSpec(summary: "Tests pass") : nil,
      backend: .claudeCode,
      sessionTitle: sessionTitle,
      awaitingTitleUntil: awaitingTitleUntil,
      state: state)
  }

  // MARK: - 1. Holding blank-titled Claude launches

  @Test
  func blankTitledClaudeGoalLoopHoldsLaunchUntilSuggestedTitleArrives() async {
    let launched = LockIsolated<[LoopNode]>([])
    let synced = LockIsolated<[(UUID, String)]>([])
    let applied = LockIsolated<[(UUID, String)]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node) } },
      onSyncSessionTitle: { id, title in synced.withValue { $0.append((id, title)) } },
      onRecordAppliedSessionTitle: { id, title in applied.withValue { $0.append((id, title)) } },
      titleLaunchHoldDuration: .seconds(5))

    let draftID = UUID()
    let draft = NodeDraft(
      id: draftID, title: "", loopType: .goalBased,
      goal: GoalSpec(summary: "Fix auth"), backend: .claudeCode,
      awaitsSuggestedTitle: true)

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(.createNode(draft))
      // Card appears immediately with placeholder title, but launch is held.
      let created = await store.graph.nodes[id: draftID]
      #expect(created?.title == NodeDraft.untitledFallback)
      #expect(created?.awaitingTitleUntil != nil)
      #expect(launched.value.isEmpty)

      // Suggested title arrives inside the hold window -> launches immediately with it.
      await store.handle(.renameNode(draftID, title: "FixAuth"))
      let renamed = await store.graph.nodes[id: draftID]
      #expect(renamed?.title == "FixAuth")
      #expect(renamed?.awaitingTitleUntil == nil)
      #expect(renamed?.sessionTitle == "FixAuth")
      #expect(launched.value.map(\.title) == ["FixAuth"])
      #expect(synced.value.last?.1 == "FixAuth")
      #expect(applied.value.last?.1 == "FixAuth")
    }
  }

  @Test
  func blankTitledClaudeLoopLaunchesOnTimeoutAndLateTitleSyncsViaHook() async {
    let launched = LockIsolated<[LoopNode]>([])
    let typed = LockIsolated<[String]>([])
    let synced = LockIsolated<[(UUID, String)]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node) } },
      onDeliverMessage: { _, text, _ in
        typed.withValue { $0.append(text) }
        return true
      },
      onSyncSessionTitle: { id, title in synced.withValue { $0.append((id, title)) } },
      titleLaunchHoldDuration: .milliseconds(60))

    let draftID = UUID()
    let draft = NodeDraft(
      id: draftID, title: "", loopType: .goalBased,
      goal: GoalSpec(summary: "Fix auth"), backend: .claudeCode,
      awaitsSuggestedTitle: true)

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(.createNode(draft))
      #expect(launched.value.isEmpty)

      // Wait for timeout to fire and launch as NewNode (no --name).
      for _ in 0..<40 where launched.value.isEmpty {
        try? await Task.sleep(for: .milliseconds(20))
      }
      #expect(launched.value.map(\.title) == [NodeDraft.untitledFallback])
      #expect(await store.graph.nodes[id: draftID]?.awaitingTitleUntil == nil)

      // Suggested title arrives after the bound -> updates desired title for hooks, no typing.
      await store.handle(.renameNode(draftID, title: "LateTitle"))
      await store.finishSessionTyping()
      #expect(await store.graph.nodes[id: draftID]?.title == "LateTitle")
      #expect(typed.value.isEmpty)
      #expect(synced.value.last?.1 == "LateTitle")
    }
  }

  @Test
  func blankTitledClaudeLoopReleasesImmediatelyOnSuggestionFailure() async {
    let launched = LockIsolated<[LoopNode]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node) } },
      titleLaunchHoldDuration: .seconds(10))

    let draftID = UUID()
    let draft = NodeDraft(
      id: draftID, title: "", loopType: .goalBased,
      goal: GoalSpec(summary: "Fix auth"), backend: .claudeCode,
      awaitsSuggestedTitle: true)

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(.createNode(draft))
      #expect(launched.value.isEmpty)

      await store.handle(.releaseTitleLaunchHold(draftID))
      #expect(launched.value.map(\.title) == [NodeDraft.untitledFallback])
      #expect(await store.graph.nodes[id: draftID]?.awaitingTitleUntil == nil)
    }
  }

  @Test
  func stoppedOrDeletedHeldLoopNeverLaunchesAfterTimeout() async {
    let launched = LockIsolated<[LoopNode]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node) } },
      titleLaunchHoldDuration: .milliseconds(60))

    let stopID = UUID()
    let deleteID = UUID()
    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(
        .createNode(
          NodeDraft(
            id: stopID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "One"), backend: .claudeCode,
            awaitsSuggestedTitle: true)))
      await store.handle(
        .createNode(
          NodeDraft(
            id: deleteID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "Two"), backend: .claudeCode,
            awaitsSuggestedTitle: true)))
      await store.handle(.stopNode(stopID))
      await store.handle(.deleteNode(deleteID))
      try? await Task.sleep(for: .milliseconds(120))
      #expect(launched.value.isEmpty)
    }
  }

  @Test
  func titledCLICreatedNonClaudeAndRampOffLoopsNeverWait() async {
    let launched = LockIsolated<[UUID]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node.id) } },
      titleLaunchHoldDuration: .seconds(10))

    let titledID = UUID()
    let cliBlankID = UUID()
    let copilotID = UUID()
    let codexID = UUID()
    let rampOffID = UUID()

    await SessionNaming.$rampOverride.withValue(true) {
      await store.handle(
        .createNode(
          NodeDraft(
            id: titledID, title: "AlreadyNamed", loopType: .goalBased,
            goal: GoalSpec(summary: "Go"), backend: .claudeCode,
            awaitsSuggestedTitle: true)))
      await store.handle(
        .createNode(
          NodeDraft(
            id: cliBlankID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "Go"), backend: .claudeCode,
            awaitsSuggestedTitle: false)))
      await store.handle(
        .createNode(
          NodeDraft(
            id: copilotID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "Go"), backend: .copilotCLI,
            awaitsSuggestedTitle: true)))
      await store.handle(
        .createNode(
          NodeDraft(
            id: codexID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "Go"), backend: .codex,
            awaitsSuggestedTitle: true)))
    }
    await SessionNaming.$rampOverride.withValue(false) {
      await store.handle(
        .createNode(
          NodeDraft(
            id: rampOffID, title: "", loopType: .goalBased,
            goal: GoalSpec(summary: "Go"), backend: .claudeCode,
            awaitsSuggestedTitle: true)))
    }

    #expect(launched.value == [titledID, cliBlankID, copilotID, codexID, rampOffID])
  }

  @Test
  @MainActor
  func nodeFormFlagsBlankClaudeDraftAndReleasesHoldWhenSuggestionReturnsNil() async {
    let sent = LockIsolated<[DaemonCommand]>([])
    let store = TestStore(
      initialState: ProjectFeature.State(graph: LoopGraph(project: project))
    ) {
      ProjectFeature()
    } withDependencies: {
      $0.gitClient.listWorktrees = { _ in [] }
      $0.orchestratorClient.send = { command in sent.withValue { $0.append(command) } }
      $0.titleSuggestionClient.suggest = { _, _, _ in nil }
    }
    store.exhaustivity = .off

    await SessionNaming.$rampOverride.withValue(true) {
      UserDefaults.standard.set(LoopType.goalBased.rawValue, forKey: ProjectFeature.lastLoopTypeKey)
      await store.send(.addNodeButtonTapped(parentBackend: .claudeCode))
      await store.send(.binding(.set(\.draftGoal, "Fix auth")))
      await store.send(.createNodeConfirmed)
      await store.finish()
    }

    let commands = sent.value
    let draftID = store.state.draftID
    guard case .graphCommand(_, .createNode(let draft)) = commands.first else {
      return #expect(Bool(false), "expected createNode, got \(commands)")
    }
    #expect(draft.awaitsSuggestedTitle == true)
    #expect(
      commands.last
        == .graphCommand(
          projectPath: project.path, command: .releaseTitleLaunchHold(draftID)))
  }

  @Test
  func paneHoldPredicateOnlyHoldsUnlaunchedBlankClaudeAgentSurface() {
    let now = Date()
    let future = now.addingTimeInterval(8)
    let past = now.addingTimeInterval(-1)
    let heldNode = claudeNode(
      title: NodeDraft.untitledFallback, loopType: .turnBased, state: .idle,
      awaitingTitleUntil: future)
    let expiredNode = claudeNode(
      title: NodeDraft.untitledFallback, loopType: .turnBased, state: .idle,
      awaitingTitleUntil: past)
    let copilotNode = LoopNode(
      title: NodeDraft.untitledFallback, loopType: .turnBased, backend: .copilotCLI,
      awaitingTitleUntil: future)

    SessionNaming.$rampOverride.withValue(true) {
      #expect(
        LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: heldNode, launchesClaudeCode: true, isRetained: false,
          hasBankedSessionID: false, now: now))
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: heldNode, launchesClaudeCode: false, isRetained: false,
          hasBankedSessionID: false, now: now))
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: heldNode, launchesClaudeCode: true, isRetained: true,
          hasBankedSessionID: false, now: now))
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: heldNode, launchesClaudeCode: true, isRetained: false,
          hasBankedSessionID: true, now: now))
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: expiredNode, launchesClaudeCode: true, isRetained: false,
          hasBankedSessionID: false, now: now))
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: copilotNode, launchesClaudeCode: true, isRetained: false,
          hasBankedSessionID: false, now: now))
    }
    SessionNaming.$rampOverride.withValue(false) {
      #expect(
        !LoopWorkspaceView.shouldHoldTerminalForInitialTitle(
          node: heldNode, launchesClaudeCode: true, isRetained: false,
          hasBankedSessionID: false, now: now))
    }
  }

  // MARK: - 2. Claude hook delivery (no /rename typing)
}

@Suite
struct ClaudeTitleHookTests {
  private let project = ProjectRef(path: "/tmp/claude-title-sync", name: "claude-title-sync")

  private func claudeNode(
    id: UUID = UUID(), title: String = "FixAuth", loopType: LoopType = .goalBased,
    state: LoopState = .running
  ) -> LoopNode {
    LoopNode(
      id: id, title: title, loopType: loopType,
      goal: loopType == .goalBased ? GoalSpec(summary: "Tests pass") : nil,
      backend: .claudeCode, state: state)
  }

  @Test
  func claudeCodeNeverTypesRenameLocallyAndKeepsTypedFallbackForRemoteOnly() async {
    #expect(
      CLISessionBackendKind.claudeCode.renameCommand(
        displayName: "FixAuth", sessionName: "graphcode-11111111-2222-3333-4444-555555555555")
        == nil)
    #expect(
      CLISessionBackendKind.claudeCode.renameCommand(
        displayName: "FixAuth", sessionName: "graphcode-11111111-2222-3333-4444-555555555555",
        isRemote: true)
        == "/rename FixAuth")
    // Copilot's /rename path must remain untouched.
    #expect(
      CLISessionBackendKind.copilotCLI.renameCommand(
        displayName: "FixAuth", sessionName: "graphcode-11111111-2222-3333-4444-555555555555")
        == "/rename FixAuth · 11111111")

    // Remote Claude loop in GraphStore keeps the typed `/rename` fallback until remote
    // hooks carry desired titles; local Claude loops never type `/rename`.
    let remoteID = UUID()
    let typed = LockIsolated<[String]>([])
    let remoteStore = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "ssh://box/srv/repo", name: "repo"),
        nodes: [claudeNode(id: remoteID, title: "OldRemote")]),
      onDeliverMessage: { _, text, _ in
        typed.withValue { $0.append(text) }
        return true
      })
    await SessionNaming.$rampOverride.withValue(true) {
      await remoteStore.handle(.renameNode(remoteID, title: "NewRemote"))
      await remoteStore.finishSessionTyping()
    }
    #expect(typed.value == ["/rename NewRemote"])
  }

  @Test
  func localSessionTitleHookHasNoPythonDependency() {
    let script = PresenceHooks.sessionTitleScript()
    #expect(!script.contains("python3"))
    #expect(!script.contains("python "))
  }

  @Test
  func claudeHooksWireSessionTitleOnSessionStartAndUserPromptSubmitOnly() throws {
    let json = try #require(
      PresenceHooks.json(forBackend: .claudeCode, zmxPath: "/opt/zmx"))
    let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
    let hooks = try #require(parsed["hooks"] as? [String: Any])
    func commands(_ event: String) -> [String] {
      let matchers = hooks[event] as? [[String: Any]] ?? []
      let entries = matchers.first?["hooks"] as? [[String: Any]] ?? []
      return entries.compactMap { $0["command"] as? String }
    }

    #expect(
      commands("SessionStart").contains {
        $0.contains("session-title.sh") && $0.contains("SessionStart")
      })
    #expect(
      commands("UserPromptSubmit").contains {
        $0.contains("session-title.sh") && $0.contains("UserPromptSubmit")
      })
    for other in ["PreToolUse", "Notification", "Stop", "SessionEnd"] {
      #expect(!commands(other).contains { $0.contains("session-title.sh") })
    }

    // Remote hooks fragment must not reference the local-only session-title script.
    let remote = try #require(PresenceHooks.remoteWriteFragment(forBackend: .claudeCode))
    #expect(!remote.contains("session-title.sh"))
  }

  private struct HookProbeResult {
    let exitCode: Int32
    let stdout: String
    let appliedOnDisk: String?
  }

  private func runTitleHook(
    event: String,
    stdin: String,
    desired: String?,
    applied: String?,
    rampOn: Bool = true,
    nodeID: UUID = UUID(),
    setZmxSession: Bool = true
  ) throws -> HookProbeResult {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-title-hook-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let rampFlag = root.appendingPathComponent("session-naming.on")
    if rampOn { try "".write(to: rampFlag, atomically: true, encoding: .utf8) }
    if let desired {
      try desired.write(
        to: sessions.appendingPathComponent("\(nodeID.uuidString).title"),
        atomically: true, encoding: .utf8)
    }
    let appliedURL = sessions.appendingPathComponent("\(nodeID.uuidString).applied-title")
    if let applied {
      try applied.write(to: appliedURL, atomically: true, encoding: .utf8)
    }

    let script = PresenceHooks.sessionTitleScript(
      sessionsDirectory: PresenceHooks.singleQuoted(sessions.path),
      rampFlagPath: PresenceHooks.singleQuoted(rampFlag.path))
    let scriptURL = root.appendingPathComponent("session-title.sh")
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [scriptURL.path, event]
    var env = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "HOME": root.path]
    if setZmxSession {
      env["ZMX_SESSION"] = SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName
    }
    process.environment = env
    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    stdinPipe.fileHandleForWriting.write(Data(stdin.utf8))
    try? stdinPipe.fileHandleForWriting.close()
    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    let appliedAfter = try? String(contentsOf: appliedURL, encoding: .utf8)
    return HookProbeResult(
      exitCode: process.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      appliedOnDisk: appliedAfter)
  }

  private func parsedSessionTitle(from stdout: String) throws -> (event: String, title: String)? {
    let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let root = try #require(
      JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any])
    let specific = try #require(root["hookSpecificOutput"] as? [String: Any])
    let event = try #require(specific["hookEventName"] as? String)
    let title = try #require(specific["sessionTitle"] as? String)
    return (event, title)
  }

  @Test
  func hookEmitsSessionTitleOnUserPromptSubmitAndTracksApplied() throws {
    let result = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","prompt":"hello"}"#,
      desired: "FixAuth",
      applied: nil)
    #expect(result.exitCode == 0)
    let emitted = try #require(try parsedSessionTitle(from: result.stdout))
    #expect(emitted.event == "UserPromptSubmit")
    #expect(emitted.title == "FixAuth")
    #expect(result.appliedOnDisk == "FixAuth")
  }

  @Test(arguments: ["startup", "resume", "fork"])
  func hookEmitsOnSessionStartForDocumentedSources(_ source: String) throws {
    let result = try runTitleHook(
      event: "SessionStart",
      stdin: #"{"hook_event_name":"SessionStart","source":"\#(source)"}"#,
      desired: "FixAuth",
      applied: nil)
    #expect(result.exitCode == 0)
    let emitted = try #require(try parsedSessionTitle(from: result.stdout))
    #expect(emitted.event == "SessionStart")
    #expect(emitted.title == "FixAuth")
  }

  @Test(arguments: ["clear", "compact"])
  func hookEmitsNothingOnSessionStartForUnsupportedSources(_ source: String) throws {
    let result = try runTitleHook(
      event: "SessionStart",
      stdin: #"{"hook_event_name":"SessionStart","source":"\#(source)"}"#,
      desired: "FixAuth",
      applied: nil)
    #expect(result.exitCode == 0)
    #expect(result.stdout.isEmpty)
  }

  @Test
  func hookEmitsNothingWhenAlreadyMatchingOrRampOffOrNotGraphcodeSession() throws {
    let matching = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","session_title":"FixAuth","prompt":"hi"}"#,
      desired: "FixAuth",
      applied: nil)
    #expect(matching.exitCode == 0)
    #expect(matching.stdout.isEmpty)
    #expect(matching.appliedOnDisk == "FixAuth")

    let rampOff = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#,
      desired: "FixAuth",
      applied: nil,
      rampOn: false)
    #expect(rampOff.exitCode == 0)
    #expect(rampOff.stdout.isEmpty)

    let foreign = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#,
      desired: "FixAuth",
      applied: nil,
      setZmxSession: false)
    #expect(foreign.exitCode == 0)
    #expect(foreign.stdout.isEmpty)
  }

  @Test
  func hookNeverOverwritesInSessionRenameAndAppliesNewSidebarRename() throws {
    // Session was renamed via /rename to OAuthRefactor while graphcode last applied FixAuth.
    let preserved = try runTitleHook(
      event: "UserPromptSubmit",
      stdin:
        #"{"hook_event_name":"UserPromptSubmit","session_title":"OAuthRefactor","prompt":"hi"}"#,
      desired: "SidebarPending",
      applied: "FixAuth")
    #expect(preserved.exitCode == 0)
    #expect(preserved.stdout.isEmpty)
    #expect(preserved.appliedOnDisk == "FixAuth")

    // Session still carries what graphcode applied; sidebar renamed loop -> hook pushes update.
    let updated = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","session_title":"FixAuth","prompt":"hi"}"#,
      desired: "SidebarNew",
      applied: "FixAuth")
    #expect(updated.exitCode == 0)
    let emitted = try #require(try parsedSessionTitle(from: updated.stdout))
    #expect(emitted.title == "SidebarNew")
    #expect(updated.appliedOnDisk == "SidebarNew")
  }

  @Test
  func hookSafelyJsonEscapesSpecialCharactersAndNeverExecutesShell() throws {
    let sentinel = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-title-pwn-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: sentinel) }
    let nasty = "Quote \"here\" \\ slash $(touch \(sentinel.path)) `id` $HOME café 日本語\nLine2"

    let result = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: #"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#,
      desired: nasty,
      applied: nil)
    #expect(result.exitCode == 0)
    let emitted = try #require(try parsedSessionTitle(from: result.stdout))
    #expect(emitted.title == nasty)
    #expect(!FileManager.default.fileExists(atPath: sentinel.path))
  }

  @Test
  func hookReadsOnlyTopLevelSessionTitleNotPromptTextAndNeverFailsOnBadStdin() throws {
    let bigPadding = String(repeating: "x", count: 50_000)
    let promptPayload =
      #"{"hook_event_name":"UserPromptSubmit","nested":{"session_title":"Nested"},"prompt":"explain \"session_title\": \"Fake\" bug "#
      + bigPadding + #""}"#
    let result = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: promptPayload,
      desired: "RealTitle",
      applied: nil)
    #expect(result.exitCode == 0)
    let emitted = try #require(try parsedSessionTitle(from: result.stdout))
    #expect(emitted.title == "RealTitle")

    // Unicode escapes (\u00e9 and UTF-16 surrogate pair \ud83d\ude80) decode identically to
    // raw UTF-8 in the title file so matching titles emit nothing.
    let unicodeMatch = try runTitleHook(
      event: "UserPromptSubmit",
      stdin:
        #"{"hook_event_name":"UserPromptSubmit","session_title":"caf\u00e9 \ud83d\ude80","prompt":"hi"}"#,
      desired: "café 🚀",
      applied: nil)
    #expect(unicodeMatch.exitCode == 0)
    #expect(unicodeMatch.stdout.isEmpty)
    #expect(unicodeMatch.appliedOnDisk == "café 🚀")

    let malformed = try runTitleHook(
      event: "UserPromptSubmit",
      stdin: "not json at all {{{",
      desired: "RealTitle",
      applied: nil)
    #expect(malformed.exitCode == 0)
    #expect(malformed.stdout.isEmpty)
  }

  // MARK: - 3. /rename inside Claude & three-way reconciliation
}

@Suite
struct ClaudeTitleReconciliationTests {
  private let project = ProjectRef(path: "/tmp/claude-title-sync", name: "claude-title-sync")

  private func attach(to store: GraphStore) async -> Int32 {
    let descriptor = open("/dev/null", O_WRONLY)
    await store.addConnection(id: UUID(), fileDescriptor: descriptor)
    return descriptor
  }

  private func claudeNode(
    id: UUID = UUID(), title: String = "FixAuth", loopType: LoopType = .goalBased,
    state: LoopState = .running, sessionTitle: String? = nil
  ) -> LoopNode {
    LoopNode(
      id: id, title: title, loopType: loopType,
      goal: loopType == .goalBased ? GoalSpec(summary: "Tests pass") : nil,
      backend: .claudeCode, sessionTitle: sessionTitle, state: state)
  }

  private func lines(_ objects: [String]) -> [Data] {
    objects.compactMap { $0.data(using: .utf8) }
  }

  @Test
  func customTitleParserReadsLastCustomTitleAndIgnoresAgentNameAndBlanks() {
    #expect(
      ClaudeSessionLog.customTitle(
        inLines: lines([
          #"{"type":"custom-title","customTitle":"first","sessionId":"s"}"#,
          #"{"type":"agent-name","agentName":"angleReuse2","sessionId":"s"}"#,
          #"{"type":"custom-title","customTitle":"second","sessionId":"s"}"#,
          #"{"type":"custom-title","customTitle":"   ","sessionId":"s"}"#,
        ])) == "second")
    #expect(
      ClaudeSessionLog.customTitle(
        inLines: lines([#"{"type":"agent-name","agentName":"angleReuse2","sessionId":"s"}"#]))
        == nil)
  }

  @Test
  func inSessionRenameUpdatesLoopTitlePersistsAndSyncsFiles() async {
    let nodeID = UUID()
    let synced = LockIsolated<[(UUID, String)]>([])
    let applied = LockIsolated<[(UUID, String)]>([])
    let saved = LockIsolated<[LoopGraph]>([])
    let store = GraphStore(
      graph: LoopGraph(project: project, nodes: [claudeNode(id: nodeID, title: "OldTitle")]),
      onGraphChanged: { g in saved.withValue { $0.append(g) } },
      onReadSessionTitle: { _, _ in "RenamedInClaude" },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onSyncSessionTitle: { id, title in synced.withValue { $0.append((id, title)) } },
      onRecordAppliedSessionTitle: { id, title in applied.withValue { $0.append((id, title)) } })
    let fd = await attach(to: store)
    defer { close(fd) }

    await SessionNaming.$rampOverride.withValue(true) {
      await store.pollPresence()
    }

    #expect(await store.graph.nodes[id: nodeID]?.title == "RenamedInClaude")
    #expect(await store.graph.nodes[id: nodeID]?.sessionTitle == "RenamedInClaude")
    #expect(synced.value.last?.1 == "RenamedInClaude")
    #expect(applied.value.last?.1 == "RenamedInClaude")
    #expect(saved.value.contains { $0.nodes[id: nodeID]?.title == "RenamedInClaude" })
  }

  @Test
  func launchNameCustomTitleRecordDoesNotRevertNewerSidebarRename() async {
    let nodeID = UUID()
    let appliedOnDisk = LockIsolated<[UUID: String]>([nodeID: "LaunchTitle"])
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [claudeNode(id: nodeID, title: "SidebarRename", sessionTitle: nil)]),
      onReadSessionTitle: { _, _ in "LaunchTitle" },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onReadAppliedSessionTitle: { id in appliedOnDisk.value[id] })
    let fd = await attach(to: store)
    defer { close(fd) }

    await SessionNaming.$rampOverride.withValue(true) {
      await store.pollPresence()
    }

    // "LaunchTitle" came from --name (recorded in applied-title), so it must NOT clobber
    // the newer sidebar rename.
    #expect(await store.graph.nodes[id: nodeID]?.title == "SidebarRename")
    #expect(await store.graph.nodes[id: nodeID]?.sessionTitle == "LaunchTitle")
  }

  @Test
  func sidebarRenameImmediatelyAfterInSessionRenameWinsWithoutPingPong() async {
    let nodeID = UUID()
    let desired = LockIsolated<[UUID: String]>([:])
    let applied = LockIsolated<[UUID: String]>([nodeID: "Initial"])
    let transcriptTitle = LockIsolated<String?>("InClaudeBeforePoll")
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [claudeNode(id: nodeID, title: "Initial", sessionTitle: "Initial")]),
      onReadSessionTitle: { _, _ in transcriptTitle.value },
      onReadCurrentSessionTitle: { _, _ in transcriptTitle.value },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onSyncSessionTitle: { id, title in desired.withValue { $0[id] = title } },
      onReadAppliedSessionTitle: { id in applied.value[id] },
      onRecordAppliedSessionTitle: { id, title in applied.withValue { $0[id] = title } })
    let fd = await attach(to: store)
    defer { close(fd) }

    await SessionNaming.$rampOverride.withValue(true) {
      // Human renamed in Claude to "InClaudeBeforePoll", then renamed in sidebar to "SidebarWins"
      // before the 15s poll ran.
      await store.handle(.renameNode(nodeID, title: "SidebarWins"))
      #expect(await store.graph.nodes[id: nodeID]?.title == "SidebarWins")
      #expect(await store.graph.nodes[id: nodeID]?.sessionTitle == "InClaudeBeforePoll")
      #expect(applied.value[nodeID] == "InClaudeBeforePoll")
      #expect(desired.value[nodeID] == "SidebarWins")

      // Next poll sees the older transcript title -> must NOT overwrite "SidebarWins".
      await store.pollPresence()
      #expect(await store.graph.nodes[id: nodeID]?.title == "SidebarWins")

      // Next prompt hook emits "SidebarWins" -> Claude writes "SidebarWins" -> next poll converges.
      applied.withValue { $0[nodeID] = "SidebarWins" }
      transcriptTitle.withValue { $0 = "SidebarWins" }
      await store.pollPresence()
      #expect(await store.graph.nodes[id: nodeID]?.title == "SidebarWins")
      #expect(await store.graph.nodes[id: nodeID]?.sessionTitle == "SidebarWins")
    }
  }

  @Test
  func inSessionRenameAfterSidebarRenameWinsOnNextPoll() async {
    let nodeID = UUID()
    let desired = LockIsolated<[UUID: String]>([nodeID: "Initial"])
    let applied = LockIsolated<[UUID: String]>([nodeID: "Initial"])
    let transcriptTitle = LockIsolated<String?>("Initial")
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [claudeNode(id: nodeID, title: "Initial", sessionTitle: "Initial")]),
      onReadSessionTitle: { _, _ in transcriptTitle.value },
      onReadCurrentSessionTitle: { _, _ in transcriptTitle.value },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onSyncSessionTitle: { id, title in desired.withValue { $0[id] = title } },
      onReadAppliedSessionTitle: { id in applied.value[id] },
      onRecordAppliedSessionTitle: { id, title in applied.withValue { $0[id] = title } })
    let fd = await attach(to: store)
    defer { close(fd) }

    await SessionNaming.$rampOverride.withValue(true) {
      // 1. Sidebar renames to "SidebarFirst" (applied stays "Initial").
      await store.handle(.renameNode(nodeID, title: "SidebarFirst"))
      #expect(desired.value[nodeID] == "SidebarFirst")
      #expect(applied.value[nodeID] == "Initial")

      // 2. Before any prompt, human runs `/rename ClaudeSecond` in Claude.
      transcriptTitle.withValue { $0 = "ClaudeSecond" }

      // 3. Poll observes "ClaudeSecond" != "Initial" -> Claude's newer rename wins!
      await store.pollPresence()
      #expect(await store.graph.nodes[id: nodeID]?.title == "ClaudeSecond")
      #expect(await store.graph.nodes[id: nodeID]?.sessionTitle == "ClaudeSecond")
      #expect(desired.value[nodeID] == "ClaudeSecond")
      #expect(applied.value[nodeID] == "ClaudeSecond")
    }
  }

  @Test
  func resolvedLocalLoopsReconcileOnPollWhileRampOffSkipsAll() async {
    let asked = LockIsolated(0)
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [
          claudeNode(title: "Done", state: .succeeded),
          claudeNode(title: "Live", state: .running),
        ]),
      onReadSessionTitle: { node, _ in
        asked.withValue { $0 += 1 }
        return node.state == .succeeded ? "FollowUpRename" : "Changed"
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) })
    let fd = await attach(to: store)
    defer { close(fd) }

    // Ramp off: nothing polled at all.
    await SessionNaming.$rampOverride.withValue(false) {
      await store.pollPresence()
    }
    #expect(asked.value == 0)

    // Ramp on: both live and resolved local Claude loops reconcile `/rename`.
    await SessionNaming.$rampOverride.withValue(true) {
      await store.pollPresence()
    }
    #expect(asked.value == 2)
    #expect(await store.graph.nodes[0].title == "FollowUpRename")
    #expect(await store.graph.nodes[1].title == "Changed")
  }

  @Test
  func preUpgradeInSessionRenameIsNotOverwrittenOnFirstResumeOrDaemonBoot() async throws {
    // 1. Daemon boot (`ensureUnattendedSessions`) reconciles a pre-upgrade `/rename`
    // before launching/resuming unattended Claude sessions with `--name`.
    let bootID = UUID()
    let launched = LockIsolated<[LoopNode]>([])
    let store = GraphStore(
      graph: LoopGraph(
        project: project,
        nodes: [claudeNode(id: bootID, title: "PreUpgradeTitle", sessionTitle: nil)]),
      onEnsureSession: { node, _ in launched.withValue { $0.append(node) } },
      onReadSessionTitle: { _, _ in "HumanRenamedBeforeUpgrade" })
    await SessionNaming.$rampOverride.withValue(true) {
      await store.ensureUnattendedSessions()
    }
    #expect(await store.graph.nodes[id: bootID]?.title == "HumanRenamedBeforeUpgrade")
    #expect(launched.value.map(\.title) == ["HumanRenamedBeforeUpgrade"])

    // 2. First local resume before any poll runs: when no `applied-title` exists yet
    // (pre-upgrade) and the transcript already holds a different `custom-title`,
    // `resumeDisplayName` and `resumeArguments` omit `--name` so Claude keeps the
    // human's `/rename` until the next poll updates the loop title.
    let nodeID = UUID()
    let sessionID = "pre-upgrade-\(UUID().uuidString)"
    let tempProjects = FileManager.default.temporaryDirectory
      .appendingPathComponent("claude-upgrade-\(UUID().uuidString)", isDirectory: true)
    let projDir = tempProjects.appendingPathComponent("proj", isDirectory: true)
    try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
    let previousProjects = ClaudeSessionLog.projectsDirectory
    ClaudeSessionLog.projectsDirectory = tempProjects
    SessionIDStore.save(sessionID, forNodeID: nodeID)
    SessionNaming.removeTitleState(forNodeID: nodeID)
    defer {
      ClaudeSessionLog.projectsDirectory = previousProjects
      SessionIDStore.remove(forNodeID: nodeID)
      SessionNaming.removeTitleState(forNodeID: nodeID)
      try? FileManager.default.removeItem(at: tempProjects)
    }
    let transcript = projDir.appendingPathComponent("\(sessionID).jsonl")
    try #"{"type":"custom-title","customTitle":"RenamedBeforeUpgrade","sessionId":"s"}"#
      .write(to: transcript, atomically: true, encoding: .utf8)

    let node = claudeNode(id: nodeID, title: "OldCardTitle", sessionTitle: nil)
    SessionNaming.$rampOverride.withValue(true) {
      #expect(
        SessionNaming.resumeDisplayName(
          forTitle: node.title, nodeID: node.id, backend: .claudeCode, projectPath: project.path)
          == nil)
      let resumeArgs =
        ZmxSessionLauncher.resumeArguments(
          forNode: node, sessionID: sessionID, projectPath: project.path) ?? []
      #expect(!resumeArgs.contains("--name"))

      // Once applied-title exists (post-upgrade loop), `--name` is passed as normal.
      SessionNaming.writeAppliedTitle("RenamedBeforeUpgrade", forNodeID: nodeID)
      #expect(
        SessionNaming.resumeDisplayName(
          forTitle: "NewSidebarTitle", nodeID: node.id, backend: .claudeCode,
          projectPath: project.path) == "NewSidebarTitle")
    }
  }

  @Test
  func legacyLoopNodeAndNodeDraftDecodeWithoutNewFields() throws {
    let legacyNodeJSON = #"{"id":"11111111-2222-3333-4444-555555555555","title":"Legacy"}"#
    let node = try JSONDecoder().decode(LoopNode.self, from: Data(legacyNodeJSON.utf8))
    #expect(node.title == "Legacy")
    #expect(node.sessionTitle == nil)
    #expect(node.awaitingTitleUntil == nil)

    let legacyDraftJSON = #"{"title":"","loopType":"goalBased"}"#
    let draft = try JSONDecoder().decode(NodeDraft.self, from: Data(legacyDraftJSON.utf8))
    #expect(draft.awaitsSuggestedTitle == false)
  }
}
