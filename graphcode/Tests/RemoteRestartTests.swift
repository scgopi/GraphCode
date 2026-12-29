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
        get) [ -e "$HOME/alive" ]; exit $?;;
        kill) echo kill >>"$HOME/launches"; : >"$HOME/listing";;
        run|attach) case "$*" in *--resume*) echo resume;; *) echo fresh;; esac >>"$HOME/launches"
          \(launch);;
        esac
        """, to: "bin/zmx")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: home.appendingPathComponent("bin/zmx").path)
    }

    var claims: [String] {
      (try? FileManager.default.contentsOfDirectory(
        atPath: home.appendingPathComponent(".graphcode/launching").path)) ?? []
    }

    /// `input` is typed once the script has said `question`: a shell started in between
    /// throws away what was typed before it. `script` can pass the end of its input on ahead
    /// of the input itself, so that comes last.
    func runInTerminal(
      _ script: String, input: Data = Data(), after question: String? = nil
    ) throws -> Int32 {
      try write(script, to: "script")
      let (process, stdin) = try start(
        "exec script -q /dev/null zsh -i -c \"$(cat \"$HOME/script\")\" >\"$HOME/said\"")
      if let question {
        for _ in 0..<200 where process.isRunning && read("said")?.contains(question) != true {
          Thread.sleep(forTimeInterval: 0.05)
        }
      }
      stdin.write(input + Data("\n".utf8))
      if question == nil { try stdin.close() }
      process.waitUntilExit()
      return process.terminationStatus
    }

    /// `zmx attach` runs what it was given, and the agent it reaches exits so.
    func setAgent(exitCode: Int) throws {
      try set(listing: "", launch: #"shift 2; "$@"; exit 0"#)
      try write("PATH=\"$HOME/bin:$PATH\"\n", to: ".zshrc")
      try write("#!/bin/sh\nexit \(exitCode)\n", to: "bin/claude")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: home.appendingPathComponent("bin/claude").path)
    }

    /// The row a resume launched just now and already over leaves behind.
    func husk(exitCode: Int = 1) -> String {
      "  name=\(name)\tpid=1\tclients=0\tended=\(Int(Date().timeIntervalSince1970) + 1)"
        + "\texit_code=\(exitCode)\n"
    }

    @discardableResult
    func run(_ script: String, input: Data = Data()) throws -> Int32 {
      let (process, stdin) = try start(script)
      stdin.write(input + Data("\n".utf8))
      try stdin.close()
      process.waitUntilExit()
      return process.terminationStatus
    }

    func start(_ script: String) throws -> (Process, FileHandle) {
      let process = Process()
      let stdin = Pipe()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", script]
      process.environment = [
        "HOME": home.path,
        "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin",
      ]
      process.standardInput = stdin
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      return (process, stdin.fileHandleForWriting)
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
  func twoEarlyExitsWithALongRunBetweenThemAreNotADeadConversation() throws {
    // Copilot and Codex do not write their id again on a resume, so nothing but the length
    // of its run shows that one took.
    let host = try Host()
    try host.bank("abc-123")
    let attempt = ".graphcode/sessions/\(host.nodeID.uuidString).resume"
    let now = Int(Date().timeIntervalSince1970)

    try host.write("abc-123 1 \(now - 4000)", to: attempt)
    try host.set(listing: host.husk(), launch: "exit 0")
    try sweep(host)
    #expect(host.read(attempt)?.hasPrefix("abc-123 0 ") == true)
    #expect(host.launches == ["resume"])

    try host.write("abc-123 1 ", to: attempt)
    try sweep(host)
    #expect(host.launches == ["resume", "resume"])
    #expect(host.id == "abc-123")
  }

  @Test
  func aHostShellWithNoclobberStillCountsTheSecondDeath() throws {
    let host = try Host()
    try host.bank("expired")
    let probe = ZmxSessionLauncher.livenessProbeFragment(
      zmxPath: "zmx", sessionName: host.name, agent: nil)
    let script = "set -C; \(probe); \(try ensure(on: host))"
    for _ in 1...3 {
      try host.run(script)
      try host.set(listing: host.husk(), launch: "exit 0")
    }
    #expect(host.launches == ["resume", "resume", "fresh"])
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

  /// zmx goes on reporting the old task's end for whatever is run in the same session next,
  /// so an agent relaunched there reads as dead and has the next launch typed into it.
  @Test
  func aLaunchNeverReusesASessionWhoseTaskEnded() throws {
    let host = try Host()
    func launch() throws -> [String] {
      let remote = try #require(
        ZmxSessionLauncher.remoteEnsureDialScript(forNode: goalNode(host.nodeID), at: location))
      try host.run(remote.script, input: remote.input)
      defer { try? host.write("", to: "launches") }
      return host.launches
    }
    #expect(try launch() == ["fresh"])
    try host.set(listing: host.husk(), launch: "exit 0")
    #expect(try launch() == ["kill", "fresh"])
  }

  @Test
  func anUnattendedPaneRedialsOnlyWhenItsSessionWasReplaced() throws {
    let host = try Host()
    let view = GhosttyTerminalView(
      surfaceID: host.nodeID, sessionName: host.name, launchesClaudeCode: true,
      backend: .claudeCode, loopType: .goalBased, initialPrompt: "fix the build",
      workingDirectory: location.projectPath, projectPath: location.projectPath,
      onProcessExited: { _ in })
    let script = try #require(
      view.remoteAgentScripts(delivery: "", at: location, settings: GraphcodeSettings())
    ).reconnect
    let row = { (pid: Int) in "  name=\(host.name)\tpid=\(pid)\tclients=0\tcreated=1" }
    try host.write("", to: "alive")
    try host.write(row(2), to: "replacement")

    try host.set(listing: row(1), launch: #"cp "$HOME/replacement" "$HOME/listing"; exit 0"#)
    #expect(try host.run(script) == 255)
    // Detached: the same session is still there.
    try host.set(listing: row(1), launch: "exit 0")
    #expect(try host.run(script) == 0)
    // Gone for good.
    try host.set(listing: row(1), launch: #": >"$HOME/listing"; exit 0"#)
    #expect(try host.run(script) == 0)
  }

  // MARK: - The pane's own restore

  private func connectScript(_ host: Host) throws -> String { try paneScripts(host).connect }

  private func paneScripts(
    _ host: Host, loopType: LoopType = .turnBased
  ) throws -> (connect: String, reconnect: String) {
    let view = GhosttyTerminalView(
      surfaceID: host.nodeID, sessionName: host.name, launchesClaudeCode: true,
      backend: .claudeCode, loopType: loopType, initialPrompt: "fix the build",
      workingDirectory: location.projectPath, projectPath: location.projectPath,
      onProcessExited: { _ in })
    return try #require(
      view.remoteAgentScripts(delivery: "", at: location, settings: GraphcodeSettings()))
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
  func aPaneStartsFreshOnlyWhenToldToAfterTheConversationDiedTwice() throws {
    let host = try Host()
    try host.bank("expired")
    try host.setAgent(exitCode: 1)

    #expect(try host.run(connectScript(host)) == 255)
    #expect(host.launches == ["resume", "resume"])
    #expect(host.id == "expired")

    try host.run(connectScript(host), input: Data("y\n".utf8))
    #expect(host.launches == ["resume", "resume", "resume", "resume", "fresh"])
    #expect(host.id == nil)
  }

  /// A pane's shell has a terminal, and an interactive zsh that has one answers 0, not 255,
  /// for an exit with a job of its own still running: the pane would close.
  @Test
  func aRefusedRestoreRedialsFromATerminalAndLeavesNoClaim() throws {
    let host = try Host()
    try host.bank("abc-123")
    try host.setAgent(exitCode: 127)

    #expect(try host.runInTerminal(connectScript(host)) == 255)
    #expect(host.id == "abc-123")
    #expect(host.claims.isEmpty)
  }

  @Test
  func aPaneHoldsTheClaimUntilItsResumeIsDecided() throws {
    let host = try Host()
    try host.bank("expired")
    try host.set(
      listing: "", launch: #"ls "$HOME/.graphcode/launching" >>"$HOME/held"; exit 0"#)
    try host.run(connectScript(host))
    #expect(host.read("held") == "\(host.name)\n")
    #expect(host.claims.isEmpty)
  }

  @Test
  func aPaneWhoseAgentIsNotOnThePathKeepsTheConversation() throws {
    let host = try Host()
    try host.bank("abc-123")
    try host.setAgent(exitCode: 127)

    #expect(try host.run(connectScript(host)) == 255)
    #expect(host.id == "abc-123")
    #expect(host.launches == ["resume"])
  }

}

extension RemoteRestartTests {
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
  func anOpenPaneGetsASweepsHeadStartCountedFromTheAnswer() async {
    let gate = ZmxSessionLauncher.RebootProbeGate()
    let start = Date()
    func probe(asked: TimeInterval, answered: TimeInterval, missing: Set<String>) async
      -> (launch: Set<String>, isSettled: Bool)
    {
      await gate.decide(
        among: ["main", "done"], rebooted: missing, waiting: ["main"],
        asked: start.addingTimeInterval(asked), answered: start.addingTimeInterval(answered))
    }
    // A finished loop has no pane to wait for. The slow first answer is what the head start
    // runs from, not the question.
    let first = await probe(asked: 0, answered: 29, missing: ["main", "done"])
    #expect(first.launch == ["done"])
    #expect(!first.isSettled)
    #expect(await probe(asked: 30, answered: 31, missing: ["main"]).launch.isEmpty)
    #expect(await probe(asked: 60, answered: 61, missing: ["main"]).launch == ["main"])
    #expect(await probe(asked: 90, answered: 91, missing: []).isSettled)
  }

  @Test
  func aSessionThatWillNotStayUpIsNotLaunchedForEver() async {
    let gate = ZmxSessionLauncher.RebootProbeGate()
    var launches = 0
    for _ in 1...20 {
      launches += await gate.decide(
        among: ["done"], rebooted: ["done"], waiting: [], asked: Date(), answered: Date()
      ).launch.count
    }
    #expect(launches == ZmxSessionLauncher.RebootProbeGate.maximumLaunches)
  }

  @Test
  func aRestoreLeavesTheBootMarkerToTheProbeThatSeesItRunning() throws {
    let node = LoopNode(title: "Main", loopType: .sketch, state: .idle)
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let script = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: node, at: location, onlyAfterReboot: true, resumeOnly: true)
    ).script
    let write = ">\(RemoteBootMarker.markerExpression(forSessionName: name))"
    let launch = try #require(script.range(of: "'run'"))
    #expect(!script[launch.upperBound...].contains(write))
  }

  @Test
  func theDaemonDoesNotLaunchBesideAPaneHoldingTheClaim() throws {
    let host = try Host()
    try host.bank("abc-123")
    let main = LoopNode(id: host.nodeID, title: "Main", loopType: .sketch, state: .idle)
    try host.write("an-earlier-boot", to: ".graphcode/boots/\(host.name)")
    let built = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: main, at: location, onlyAfterReboot: true, resumeOnly: true))
    let claim = host.home.appendingPathComponent(".graphcode/launching/\(host.name)")
    try FileManager.default.createDirectory(at: claim, withIntermediateDirectories: true)

    try host.run(built.script, input: built.input)
    #expect(host.launches.isEmpty)
    try FileManager.default.removeItem(at: claim)
    try host.run(built.script, input: built.input)
    #expect(host.launches == ["resume"])
    #expect(!FileManager.default.fileExists(atPath: claim.path))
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
    let forwarded = LockIsolated<[String]>([])
    let registry = ProjectRegistry(
      persistenceDirectory: directory,
      ensureSession: { node, _ in ensured.withValue { _ = $0.insert(node.id) } },
      restoreRebootedSessions: nil, terminateSession: nil, readPresence: nil,
      persistsSynchronously: true, enumerateQuickChatSessions: { [] })

    await registry.loadOpenSSHProjects(forward: { location in
      forwarded.withValue { $0.append(location.host) }
    })

    #expect(ensured.value == [onHost.id])
    #expect(forwarded.value == [location.host])
  }

  // MARK: - Codespaces are never started

  private func codespace() -> RemoteProjectLocation {
    RemoteProjectLocation(
      host: "test-\(UUID().uuidString.lowercased())", remotePath: "/workspaces/widget",
      isCodespace: true)
  }

  @Test
  func aGuardedDialRunsOnlyWhileTheCodespaceIsRunning() throws {
    let location = codespace()
    let host = try Host()
    let gh = host.home.appendingPathComponent("bin/gh")
    let dialGuard = CodespaceDialGuard()
    #expect(dialGuard.guarded(["dial"], host: location.host) == ["dial"])
    dialGuard.insert(location.host)
    let dial = dialGuard.guarded(
      ["/bin/sh", "-c", "echo \"$1\" >>\"$HOME/dialed\"", "sh", "it's one arg"],
      host: location.host, gh: gh.path
    ).map(RemoteProjectLocation.shellQuoted).joined(separator: " ")

    for (answer, dials) in [
      ("echo Shutdown", 0), ("echo Starting", 0), ("exit 1", 0), ("echo Available", 1),
    ] {
      try host.write("#!/bin/sh\n\(answer)\n", to: "bin/gh")
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
      #expect(try host.run(dial) == (dials == 0 ? 255 : 0))
      #expect((host.read("dialed") ?? "") == (dials == 0 ? "" : "it's one arg\n"))
    }
  }

  @Test
  func everyWayTheDaemonDialsACodespaceIsGuarded() {
    let location = codespace()
    let dials = {
      [
        location.sshInvocation(remoteCommand: "true").joined(separator: " "),
        location.multiplexedCodespaceInvocation(
          user: "dev", remoteCommand: "true", interactive: false
        ).joined(separator: " "),
        CodespaceSSHUser.learnInvocation(for: location).joined(separator: " "),
        RemoteSocketForwarder.forwardCommandLine(for: location, localSocketPath: "/tmp/s"),
      ]
    }
    let isGuarded = { (dial: String) in
      dial.contains("api \"user/codespaces/$2\"") && dial.contains("Available")
    }
    #expect(!dials().contains(where: isGuarded))
    CodespaceDialGuard.shared.insert(location.host)
    defer { CodespaceDialGuard.shared.remove(location.host) }
    #expect(dials().allSatisfy(isGuarded))
  }

  @Test(.timeLimit(.minutes(1)))
  func aRestartedForwarderStartsOnlyAfterTheOldOneIsGone() async throws {
    let host = try Host()
    let log = RemoteProjectLocation.shellQuoted(host.home.appendingPathComponent("log").path)
    let forwarder = try RemoteSocketForwarder(
      logHome: throwawayHome(host.home),
      script: { _ in
        // The trap first: "start" is what the test waits for before it ends this.
        "trap 'sleep 1; echo stop >>\(log); exit 0' TERM; echo start >>\(log); "
          + "while :; do sleep 0.1; done"
      })
    let location = codespace()
    await forwarder.ensureForwarding(to: location)
    while host.read("log") == nil { try await Task.sleep(for: .milliseconds(50)) }
    await forwarder.restart(location)
    while host.read("log") == "start\nstop\n" { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.read("log") == "start\nstop\nstart\n")
    await forwarder.release(location)
  }

  @Test
  func aStoppedCodespaceIsAskedAboutOnceAMinuteHoweverManyLoopsWantIt() async {
    let asked = LockIsolated(0)
    let check = CodespaceRunningCheck { _ in
      asked.withValue { $0 += 1 }
      return false
    }
    let start = Date()
    for _ in 1...10 { #expect(await !check.isRunning("widget", now: start)) }
    #expect(asked.value == 1)
    #expect(await !check.isRunning("widget", now: start.addingTimeInterval(60)))
    #expect(asked.value == 2)
    #expect(await check.permits(location))
    #expect(await check.permits(codespace()))
    #expect(asked.value == 2)
  }

  @Test
  func aCodespaceLoadsOnceSomebodyElseHasStartedItAndAWindowLiftsTheGuard() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let location = codespace()
    defer { CodespaceDialGuard.shared.remove(location.host) }
    let node = goalNode()
    let persistence = ProjectPersistence(baseDirectory: directory)
    persistence.saveGraph(
      LoopGraph(
        scope: LoopGraphScope(projectPath: location.projectPath, name: "widget"), nodes: [node]))
    persistence.saveOpenProjects([location.projectPath])
    let ensured = LockIsolated<[UUID]>([])
    let registry = ProjectRegistry(
      persistenceDirectory: directory,
      ensureSession: { node, _ in ensured.withValue { $0.append(node.id) } },
      restoreRebootedSessions: nil, terminateSession: nil, readPresence: nil,
      persistsSynchronously: true, enumerateQuickChatSessions: { [] },
      releaseRemoteHost: nil, admitRemoteHost: nil)
    await registry.guardOpenCodespaces()

    #expect(await registry.loadRunningCodespaces(isRunning: { _ in false }, forward: { _ in }))
    #expect(ensured.value.isEmpty)
    #expect(await !registry.loadRunningCodespaces(isRunning: { _ in true }, forward: { _ in }))
    #expect(ensured.value == [node.id])

    let client = IdleConnection()
    await registry.addConnection(id: client.id, connection: client)
    await registry.handle(.openProject(path: location.projectPath), connectionID: client.id)
    #expect(CodespaceDialGuard.shared.contains(location.host))
    await registry.handle(.restoreOpenProjects, connectionID: client.id)
    #expect(!CodespaceDialGuard.shared.contains(location.host))
  }
}

private struct IdleConnection: DaemonConnection {
  let id = UUID()
  let endpoint = DaemonEndpoint.unixSocket(URL(fileURLWithPath: "/dev/null"))
  func receiveFrame() async throws -> Data { Data() }
  func sendFrame(_ data: Data) async throws {}
  func close() async throws {}
}

extension RemoteRestartTests {
  // MARK: - A project handed over while a script runs

  /// Makes the host the owner of the project the `count`th time the script calls `zmx verb`,
  /// which is after its first look at the owner.
  private func handOver(_ host: Host, at verb: String, count: Int = 1) throws {
    let path = try #require(ProjectOwnership.realPath(location.remotePath))
    let record = #"{"by":"A","number":1,"owner":"host","path":"\#(path)"}"#
    let file = ProjectOwnership.fileName(forRealPath: path)
    let bin = host.home.appendingPathComponent("bin")
    try? FileManager.default.createSymbolicLink(
      at: bin.appendingPathComponent("sha256sum"),
      withDestinationURL: URL(fileURLWithPath: "/sbin/sha256sum"))
    try FileManager.default.moveItem(
      at: bin.appendingPathComponent("zmx"), to: bin.appendingPathComponent("zmx.real"))
    try host.write(
      """
      #!/bin/sh
      if [ "$1" = \(verb) ]; then
        echo >>"$HOME/calls"
        if [ $(wc -l <"$HOME/calls") -eq \(count) ]; then
          mkdir -p "$HOME/.graphcode/ownership"
          echo '\(record)' >"$HOME/.graphcode/ownership/\(file)"
        fi
      fi
      [ "$1" != send ] || echo send >>"$HOME/launches"
      exec zmx.real "$@"
      """, to: "bin/zmx")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("zmx").path)
  }

  private func ensureDial(_ host: Host, output: String? = nil) throws {
    let remote = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(forNode: goalNode(host.nodeID), at: location))
    let script = output.map { "{ \(remote.script); } >\"$HOME/\($0)\"" } ?? remote.script
    try host.run(script, input: remote.input)
  }

  @Test
  func aLaunchUnderWayStopsWhenTheProjectIsHandedOver() throws {
    for conversation in [nil, "abc-123"] {
      let host = try Host()
      if let conversation { try host.bank(conversation) }
      try handOver(host, at: "ls")
      try ensureDial(host)
      #expect(host.launches.isEmpty)
      #expect(host.id == conversation)
    }
  }

  @Test
  func aRefusedLaunchSaysSoAndAnyOtherSaysNothing() throws {
    let host = try Host()
    let said = {
      try ensureDial(host, output: "said")
      return try #require(host.read("said")).contains("graphcode-not-owner")
    }
    #expect(try !said())
    try handOver(host, at: "ls")
    #expect(try said())
    #expect(try said())
  }

  @Test
  func aFinishedSessionIsLeftToTheNewOwner() throws {
    let host = try Host()
    try host.set(listing: host.husk(), launch: "exit 0")
    try handOver(host, at: "ls")
    try ensureDial(host)
    #expect(host.launches.isEmpty)
  }

  @Test
  func aHandoverWhileTheFinishedSessionEndsStillStopsTheLaunch() throws {
    let host = try Host()
    try host.set(listing: host.husk(), launch: "exit 0")
    try handOver(host, at: "kill")
    try ensureDial(host)
    #expect(host.launches == ["kill"])
  }

  @Test
  func aMessageIsNotTypedOnceTheProjectIsHandedOver() throws {
    let node = goalNode()
    let command = try #require(
      ZmxSessionLauncher.remoteSendInvocation("hello", toNode: node, at: location).last)
    #expect(command.contains("skipped-not-owner"))
    let alive = try #require(command.range(of: "ended="))
    let check = try #require(command.range(of: "gc_own="))
    let send = try #require(command.range(of: "hello"))
    #expect(alive.lowerBound < check.lowerBound)
    #expect(check.lowerBound < send.lowerBound)
  }

  @Test
  func aPaneChecksTheOwnerAgainBeforeEveryLaunch() throws {
    let fresh = try Host()
    try handOver(fresh, at: "get", count: 2)
    #expect(try fresh.run(connectScript(fresh)) == 255)
    #expect(fresh.launches.isEmpty)

    let resumed = try Host()
    try resumed.bank("expired")
    try resumed.setAgent(exitCode: 1)
    try handOver(resumed, at: "attach")
    #expect(try resumed.run(connectScript(resumed), input: Data("y\n".utf8)) == 255)
    #expect(resumed.launches == ["resume"])
    #expect(resumed.id == "expired")
    #expect(resumed.claims.isEmpty)
  }

  /// Where a pane can find out that another machine runs the project: when it looks first,
  /// and right before each of its launches.
  enum Refusal: CaseIterable {
    case atOnce, beforeFresh, beforeResume, beforeSecondResume, beforeStartingOver

    var moment: (verb: String, count: Int) {
      switch self {
      case .atOnce: return ("get", 1)
      case .beforeFresh, .beforeResume: return ("get", 2)
      case .beforeSecondResume: return ("attach", 1)
      case .beforeStartingOver: return ("attach", 2)
      }
    }

    var hasConversation: Bool { self != .atOnce && self != .beforeFresh }

    var launches: [String] {
      switch self {
      case .atOnce, .beforeFresh, .beforeResume: return []
      case .beforeSecondResume: return ["resume"]
      case .beforeStartingOver: return ["resume", "resume"]
      }
    }
  }

  /// The app takes a pane that ends with 0 for a loop that finished, and the machine that
  /// runs the project would be told so.
  @Test(arguments: Refusal.allCases, [false, true])
  func aPaneRefusedForTheOwnerNeverEndsAsFinished(_ refusal: Refusal, afterReboot: Bool) throws {
    for inTerminal in [false, true] {
      let host = try Host()
      try host.setAgent(exitCode: 1)
      if refusal.hasConversation { try host.bank("expired") }
      if afterReboot { try host.write("another boot", to: ".graphcode/boots/\(host.name)") }
      try handOver(host, at: refusal.moment.verb, count: refusal.moment.count)
      let scripts = try paneScripts(host)
      let script = afterReboot ? scripts.reconnect : scripts.connect
      let startsOver = refusal == .beforeStartingOver
      let input = Data((startsOver ? "y\n" : "").utf8)

      let code =
        inTerminal
        ? try host.runInTerminal(
          script, input: input, after: startsOver ? StartOverPrompt.question : nil)
        : try host.run("{ \(script); } >\"$HOME/said\"", input: input)

      #expect(code == 255)
      #expect(host.launches == refusal.launches)
      #expect(host.claims.isEmpty)
      let said = try #require(host.read("said"))
      #expect(said.contains("Another machine runs this project now."))
      #expect(said.contains("Press Enter to try again, or close this pane."))
    }
  }

  /// The session is gone in the same boot. What the host's record says about the project
  /// decides whether the loop finished or its owner is only replacing the session.
  enum Record: CaseIterable {
    case none, otherProject, thisMac, host, anotherMac

    var isAnotherOwner: Bool { self == .host || self == .anotherMac }
  }

  @Test(arguments: Record.allCases, [LoopType.turnBased, .goalBased])
  func aSessionGoneInTheSameBootIsFinishedUnlessAnotherOwnerIsNamed(
    _ record: Record, loopType: LoopType
  ) throws {
    let host = try Host()
    try handOver(host, at: "never")
    try host.run(
      RemoteBootMarker.writeFragment(forSessionName: host.name))
    let path = try #require(ProjectOwnership.realPath(location.remotePath))
    let owner = record == .host ? "host" : "mac"
    let number = record == .anotherMac ? 7 : 0
    if record != .none {
      let recorded = record == .otherProject ? "/other" : path
      try FileManager.default.createDirectory(
        at: host.home.appendingPathComponent(".graphcode/ownership"),
        withIntermediateDirectories: true)
      try host.write(
        #"{"by":"A","number":\#(number),"owner":"\#(owner)","path":"\#(recorded)"}"# + "\n",
        to: ".graphcode/ownership/\(ProjectOwnership.fileName(forRealPath: recorded))")
    }

    let code = try host.run(
      "{ \(paneScripts(host, loopType: loopType).reconnect); } >\"$HOME/said\" 2>&1")

    let log = try #require(host.read(".graphcode/dials.log"))
    #expect(host.launches.isEmpty)
    if record.isAnotherOwner {
      #expect(code == 255)
      #expect(
        host.read("said")
          == "\u{1B}[1;33m── Another machine runs this project now. ──\u{1B}[0m\r\n"
          + "Press Enter to try again, or close this pane.\r\n")
      #expect(!log.contains("session-ended"))
    } else {
      #expect(code == 0)
      #expect(
        host.read("said")
          == "\u{1B}[2m── Remote session ended while disconnected. ──\u{1B}[0m\r\n")
      #expect(log.hasSuffix("\(host.name) reconnect session-ended\n"))
      #expect(log.split(separator: "\n").count == 1)
    }
  }

  /// A Mac that has a number for the project, on a host that lost its records: nothing names
  /// another owner, so a loop that ended still finishes.
  @Test
  func aSessionGoneWithoutARecordIsFinishedWhateverThisMacRemembers() throws {
    let host = try Host()
    let check = ProjectOwnership.anotherOwnerFragment(
      remotePath: location.remotePath, lastSeen: 4, otherwise: "exit 9")
    #expect(try host.run(check + "exit 3") == 3)
    try FileManager.default.createDirectory(
      at: host.home.appendingPathComponent(".graphcode/ownership"),
      withIntermediateDirectories: true)
    #expect(try host.run(check + "exit 3") == 3)
  }

  /// While the claim is held, the machine that runs the project cannot start the loop.
  @Test(arguments: [Refusal.atOnce, .beforeFresh])
  func aRefusedPaneWaitsForAPersonWithoutHoldingTheClaim(_ refusal: Refusal) async throws {
    let host = try Host()
    try handOver(host, at: refusal.moment.verb, count: refusal.moment.count)
    let (process, stdin) = try host.start(
      "{ \(try connectScript(host)); } >\"$HOME/said\"")
    defer { if process.isRunning { process.terminate() } }

    for _ in 0..<100 where host.read("said")?.contains("Press Enter") != true {
      try await Task.sleep(for: .milliseconds(100))
    }
    try await Task.sleep(for: .milliseconds(500))
    #expect(host.read("said")?.contains("Press Enter") == true)
    #expect(process.isRunning)
    #expect(host.claims.isEmpty)

    // Taken by the owner meanwhile: the pane must not remove it when it ends.
    let claim = host.home.appendingPathComponent(".graphcode/launching/\(host.name)")
    try FileManager.default.createDirectory(at: claim, withIntermediateDirectories: true)
    if process.isRunning { stdin.write(Data("\n".utf8)) }
    for _ in 0..<100 where process.isRunning {
      try await Task.sleep(for: .milliseconds(100))
    }
    try #require(!process.isRunning)
    #expect(process.terminationStatus == 255)
    #expect(host.claims == [host.name])
  }

  @Test
  func aHostWithoutRecordsGetsNoNewFiles() throws {
    let host = try Host()
    try ensureDial(host)
    try host.run(connectScript(host))
    #expect(host.launches == ["fresh", "fresh"])
    let files = try FileManager.default.contentsOfDirectory(
      atPath: host.home.appendingPathComponent(".graphcode").path)
    #expect(!files.contains("ownership"))
  }
}
