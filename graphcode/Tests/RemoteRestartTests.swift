import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Remote loops across a restart of the host, of this Mac, or of both: what comes back with
/// no window open, and that a conversation is never dropped for a launch that never ran.
@Suite
struct RemoteRestartTests {
  private let location = RemoteProjectLocation(
    user: "dev", host: "build-box", port: 2222, remotePath: "/tmp")

  /// A host whose `zmx` is a script: it lists `listing`, and `run`/`attach` do `launch`.
  private final class Host {
    let home: URL
    let nodeID = UUID()

    init() throws {
      home = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-restart-\(UUID().uuidString)", isDirectory: true)
      for path in ["bin", ".graphcode/sessions", ".graphcode/boots"] {
        try FileManager.default.createDirectory(
          at: home.appendingPathComponent(path), withIntermediateDirectories: true)
      }
      try set(listing: "", launch: "exit 0")
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    var name: String { "graphcode-\(nodeID.uuidString)" }
    var id: String? { read(".graphcode/sessions/\(nodeID.uuidString).id") }
    var launches: [String] {
      (read("launches") ?? "").split(separator: "\n").map(String.init)
    }

    func read(_ path: String) -> String? {
      try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)
    }

    func write(_ text: String, to path: String) throws {
      try text.write(
        to: home.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    func bank(_ id: String) throws {
      try write(id, to: ".graphcode/sessions/\(nodeID.uuidString).id")
    }

    func set(listing: String, launch: String) throws {
      try write(listing, to: "listing")
      try write(
        """
        #!/bin/sh
        case $1 in
        ls) cat "$HOME/listing";;
        get) exit 1;;
        run|attach) case "$*" in *--resume*) echo resume;; *) echo fresh;; esac >>"$HOME/launches"
          \(launch);;
        esac
        """, to: "bin/zmx")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: home.appendingPathComponent("bin/zmx").path)
    }

    /// The row a resume launched just now and already over leaves behind.
    func husk(exitCode: Int = 1) -> String {
      "  name=\(name)\tpid=1\tclients=0\tended=\(Int(Date().timeIntervalSince1970) + 1)"
        + "\texit_code=\(exitCode)\n"
    }

    @discardableResult
    func run(_ script: String) throws -> Int32 {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", script]
      process.environment = [
        "HOME": home.path,
        "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin",
      ]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus
    }
  }

  private func goalNode(_ id: UUID = UUID(), state: LoopState = .running) -> LoopNode {
    LoopNode(
      id: id, title: "Fix", loopType: .goalBased, goal: GoalSpec(summary: "tests pass"),
      state: state)
  }

  private func ensure(on host: Host) throws -> String {
    try #require(
      ZmxSessionLauncher.remoteCreateScript(
        forNode: goalNode(host.nodeID), freshRun: "zmx run fresh", at: location,
        settings: GraphcodeSettings()))
  }

  /// The create script as the ensure runs it, behind the listing it judges by.
  private func sweep(_ host: Host) throws {
    let probe = ZmxSessionLauncher.livenessProbeFragment(
      zmxPath: "zmx", sessionName: host.name, agent: nil)
    try host.run("\(probe); \(ensure(on: host))")
  }

  // MARK: - The conversation id

  @Test
  func aLaunchThatNeverRanKeepsTheConversation() throws {
    let host = try Host()
    try host.bank("abc-123")
    try host.set(listing: "", launch: "exit 1")

    for _ in 1...4 { try sweep(host) }

    #expect(host.id == "abc-123")
    #expect(host.launches == ["resume", "resume", "resume", "resume"])
  }

  @Test
  func aSecondRebootBeforeTheAgentReportedKeepsTheConversation() throws {
    let host = try Host()
    try host.bank("abc-123")

    for _ in 1...4 { try sweep(host) }

    #expect(host.id == "abc-123")
    #expect(!host.launches.contains("fresh"))
  }

  @Test
  func aConversationSeenToDieTwiceIsDroppedAndTheLoopStartsFresh() throws {
    let host = try Host()
    try host.bank("expired")

    try sweep(host)
    try host.set(listing: host.husk(), launch: "exit 0")
    try sweep(host)
    #expect(host.id == "expired")
    try host.set(listing: host.husk(), launch: "exit 0")
    try sweep(host)

    #expect(host.launches == ["resume", "resume", "fresh"])
    #expect(host.id == nil)
  }

  @Test
  func aMissingAgentCLISaysNothingAboutTheConversation() throws {
    let host = try Host()
    try host.bank("abc-123")

    for _ in 1...4 {
      try sweep(host)
      try host.set(listing: host.husk(exitCode: 127), launch: "exit 0")
    }

    #expect(host.id == "abc-123")
    #expect(!host.launches.contains("fresh"))
  }

  @Test
  func anAgentThatRanAndWasQuitIsResumedAgain() throws {
    let host = try Host()
    try host.bank("abc-123")

    for _ in 1...4 {
      try sweep(host)
      // The agent came up and banked its id; the attempt before it is settled.
      let past = Date().addingTimeInterval(-30)
      try FileManager.default.setAttributes(
        [.modificationDate: past],
        ofItemAtPath: host.home.appendingPathComponent(
          ".graphcode/sessions/\(host.nodeID.uuidString).resume"
        ).path)
      try host.bank("abc-123")
      try host.set(listing: host.husk(), launch: "exit 0")
    }

    #expect(host.id == "abc-123")
    #expect(!host.launches.contains("fresh"))
  }

  // MARK: - The pane's own restore

  private func connectScript(_ host: Host) throws -> String {
    let view = GhosttyTerminalView(
      surfaceID: host.nodeID, sessionName: host.name, launchesClaudeCode: true,
      backend: .claudeCode, loopType: .turnBased, initialPrompt: "fix the build",
      workingDirectory: location.projectPath, projectPath: location.projectPath,
      onProcessExited: { _ in })
    return try #require(
      view.remoteAgentScripts(delivery: "", at: location, settings: GraphcodeSettings())
    ).connect
  }

  @Test
  func aPaneWhoseAttachNeverRanRedialsAndKeepsTheConversation() throws {
    let host = try Host()
    try host.bank("abc-123")
    try host.set(listing: "", launch: "exit 1")

    #expect(try host.run(connectScript(host)) == 255)
    #expect(host.id == "abc-123")
    #expect(host.launches == ["resume"])
  }

  @Test
  func aPaneStartsFreshOnlyAfterTheConversationDiedTwice() throws {
    let host = try Host()
    try host.bank("expired")
    try host.set(
      listing: "",
      launch: #"[ -z "$GRAPHCODE_RESUME_RAN" ] || : >"$GRAPHCODE_RESUME_RAN""#)

    try host.run(connectScript(host))
    #expect(host.launches == ["resume", "resume", "fresh"])
    #expect(host.id == nil)
  }

  // MARK: - Attended loops with no window open

  @Test
  func anAttendedLoopIsOnlyEverResumed() throws {
    let main = LoopNode(title: "Main", loopType: .sketch, state: .idle)
    let script = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: main, at: location, onlyAfterReboot: true, resumeOnly: true)
    ).script
    #expect(script.contains("--resume"))
    #expect(!script.contains("ensure fresh"))

    let turn = LoopNode(
      title: "Read", loopType: .turnBased, checkDescription: "Sound?",
      firstInstruction: "THE TASK", state: .idle)
    let turnScript = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: turn, at: location, onlyAfterReboot: true, resumeOnly: true)
    ).script
    #expect(!turnScript.contains("THE TASK"))
  }

  @Test
  func anOpenPaneGetsASweepsHeadStart() async {
    let gate = ZmxSessionLauncher.RebootProbeGate()
    let start = Date()
    #expect(await gate.due(among: ["a"], rebooted: ["a"], at: start).isEmpty)
    #expect(
      await gate.due(among: ["a"], rebooted: ["a"], at: start.addingTimeInterval(30)) == ["a"])
    #expect(await gate.due(among: ["a"], rebooted: [], at: start.addingTimeInterval(60)).isEmpty)
    #expect(
      await gate.due(among: ["a"], rebooted: ["a"], at: start.addingTimeInterval(90)).isEmpty)
  }

  @Test
  func theProbeLeavesOutAnAttendedLoopWithNoConversation() throws {
    let host = try Host()
    let other = "graphcode-\(UUID().uuidString)"
    for name in [host.name, other] {
      try host.write("an-earlier-boot", to: ".graphcode/boots/\(name)")
    }
    try host.bank("abc-123")
    let script = ZmxSessionLauncher.rebootProbeScript(
      forSessionNames: [host.name, other], resumeOnly: [host.name, other])
    try host.run("{ \(script); } >\"$HOME/probe\"")
    #expect(ZmxSessionLauncher.parseRebootProbe(host.read("probe") ?? "") == [host.name])
  }

  @Test
  func theProbeBringsALiveSessionsMarkerUpToThisBoot() throws {
    // A pane's own restore leaves the earlier boot's marker, and a session the human then
    // quit would be brought back as one the reboot killed.
    let host = try Host()
    try host.write("an-earlier-boot", to: ".graphcode/boots/\(host.name)")
    try host.set(listing: "  name=\(host.name)\tpid=1\tclients=0\n", launch: "exit 0")
    try host.run(ZmxSessionLauncher.rebootProbeScript(forSessionNames: [host.name]))
    let marker = host.read(".graphcode/boots/\(host.name)")
    #expect(marker?.isEmpty == false)
    #expect(marker != "an-earlier-boot")
  }

  @Test
  func theSweepAsksForAttendedLoopsAndEveryDepthOfARunningComposite() async {
    let started = LockIsolated<Set<UUID>>([])
    let restored = LockIsolated<[UUID: LoopNode]>([:])
    func composite(_ nodes: [LoopNode], _ pilot: PilotState) -> LoopNode {
      LoopNode(
        title: "Composite", loopType: .composite,
        subGraph: LoopGraph(
          scope: LoopGraphScope(projectPath: location.projectPath, name: "inner"),
          nodes: IdentifiedArray(uniqueElements: nodes)),
        pilotState: pilot, state: .running)
    }
    let deep = goalNode()
    let deepDone = goalNode(state: .succeeded)
    let template = goalNode()
    let main = LoopNode(title: "Main", loopType: .sketch, state: .idle)
    let stoppedTurn = LoopNode(
      title: "Read", loopType: .turnBased, checkDescription: "Sound?", state: .stopped)
    let store = GraphStore(
      graph: LoopGraph(
        scope: LoopGraphScope(projectPath: location.projectPath, name: "widget"),
        nodes: [
          composite([composite([deep, deepDone], .armed)], .armed),
          composite([template], .notPiloted), main, stoppedTurn,
        ]),
      onEnsureSession: { node, _ in started.withValue { _ = $0.insert(node.id) } },
      onRestoreRebootedSessions: { nodes, _ in
        restored.withValue { for node in nodes { $0[node.id] = node } }
      })

    await store.ensureUnattendedSessionsAlive()
    try? await Task.sleep(for: .milliseconds(200))

    #expect(started.value == [deep.id])
    #expect(Set(restored.value.keys) == [deepDone.id, main.id])
    #expect(restored.value[main.id]?.isResolved == false)
  }

  // MARK: - This Mac restarts

  @Test
  func theDaemonLoadsOpenSSHProjectsAndNeverACodespace() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let codespace = RemoteProjectLocation(
      host: "fluffy-space-waddle", remotePath: "/workspaces/widget", isCodespace: true)
    let persistence = ProjectPersistence(baseDirectory: directory)
    let onHost = goalNode()
    let onCodespace = goalNode()
    for (path, node) in [(location.projectPath, onHost), (codespace.projectPath, onCodespace)] {
      persistence.saveGraph(
        LoopGraph(scope: LoopGraphScope(projectPath: path, name: "widget"), nodes: [node]))
    }
    persistence.saveOpenProjects([location.projectPath, codespace.projectPath])
    let ensured = LockIsolated<Set<UUID>>([])
    let registry = ProjectRegistry(
      persistenceDirectory: directory,
      ensureSession: { node, _ in ensured.withValue { _ = $0.insert(node.id) } },
      restoreRebootedSessions: nil, terminateSession: nil, readPresence: nil,
      persistsSynchronously: true, enumerateQuickChatSessions: { [] })

    await registry.loadOpenSSHProjects()

    #expect(ensured.value == [onHost.id])
  }
}
