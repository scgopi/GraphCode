import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The pane of a loop on a project that its host runs, and `graphcode node open`, which that
/// pane asks with.
@MainActor
@Suite
struct HostPaneTests {
  private let nodeID = UUID()
  private let location = RemoteProjectLocation.parse(
    projectPath: "ssh://me@box.example/srv/app")!

  private func view(_ type: LoopType = .turnBased, isAgent: Bool = true) -> GhosttyTerminalView {
    GhosttyTerminalView(
      surfaceID: nodeID,
      sessionName: SurfaceRef(id: nodeID, launchesClaudeCode: isAgent).zmxSessionName,
      launchesClaudeCode: isAgent, loopType: type, initialPrompt: "fix the build",
      workingDirectory: location.projectPath, projectPath: location.projectPath,
      onProcessExited: { _ in })
  }

  // MARK: - What the pane runs on the host

  /// A machine with a `zmx` and a `graphcode` that answer as told, and note what they are asked.
  private struct Box {
    let home: URL
    var calls: [String] {
      ((try? String(contentsOf: home.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
        .split(separator: "\n").map(String.init)
    }

    func write(_ path: String, _ body: String) throws {
      let file = home.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try "#!/bin/sh\necho \"${0##*/} $*\" >> \"$HOME/calls\"\n\(body)\n"
        .write(to: file, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    func run(_ script: String, typing: String = "") throws -> (exit: Int32, text: String) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/zsh")
      process.arguments = ["-f", "-c", script]
      process.environment = [
        "HOME": home.path, "PATH": "\(home.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin",
      ]
      let input = Pipe()
      let output = Pipe()
      process.standardInput = input
      process.standardOutput = output
      process.standardError = output
      try process.run()
      input.fileHandleForWriting.write(Data(typing.utf8))
      try input.fileHandleForWriting.close()
      let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      return (process.terminationStatus, text)
    }
  }

  /// `graphcode` runs `answer`. A session exists once the file `live` does.
  private func withBox(
    _ answer: String?, attach: String = ":", _ body: (Box) throws -> Void
  ) throws {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-pane-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let box = Box(home: home)
    try box.write(
      "bin/zmx",
      """
      case "$1" in
        get) [ -e "$HOME/live" ]; exit $? ;;
        attach) \(attach) ;;
        ls) [ -e "$HOME/live" ] && printf 'name=%s\\tpid=%s\\n' graphcode-\(nodeID.uuidString) "$(cat "$HOME/live")" ;;
      esac
      """)
    try box.write("bin/sleep", ":")
    if let answer { try box.write(".graphcode/bin/graphcode", answer) }
    try body(box)
  }

  private func scripts(_ type: LoopType = .turnBased) -> (connect: String, reconnect: String) {
    view(type).hostScripts(project: "/home/me/app", at: location)
  }

  private var attached: String { "zmx attach graphcode-\(nodeID.uuidString)" }
  private var asked: String { "graphcode node open /home/me/app \(nodeID.uuidString)" }

  @Test
  func aRunningLoopIsJoinedWithoutAsking() throws {
    try withBox("exit 0") { box in
      try Data().write(to: box.home.appendingPathComponent("live"))
      let joined = try box.run(scripts().connect)
      #expect(joined.exit == 0)
      #expect(box.calls.contains(attached))
      #expect(!box.calls.contains(asked))
    }
  }

  @Test(arguments: [LoopType.turnBased, .sketch, .goalBased])
  func aLoopThatIsNotRunningIsAskedForAndThenJoined(type: LoopType) throws {
    for dial in [scripts(type).connect, scripts(type).reconnect] {
      try withBox("echo 1 > \"$HOME/live\"") { box in
        let joined = try box.run(dial)
        #expect(joined.exit == 0)
        #expect(box.calls.filter { $0 == asked }.count == 1)
        #expect(box.calls.contains(attached))
      }
    }
  }

  @Test
  func oneThatDoesNotStartIsAskedForAgainByTheNextDial() throws {
    try withBox("exit 0") { box in
      let done = try box.run(scripts().connect)
      #expect(done.exit == 255)
      #expect(done.text.contains("Waiting for graphcode"))
      #expect(!box.calls.contains(attached))
    }
    try withBox("echo 'graphcode: graphcoded is not running' >&2; exit 69") { box in
      let done = try box.run(scripts().connect)
      #expect(done.exit == 255)
      #expect(done.text.contains("graphcoded is not running"))
    }
  }

  /// The app takes a pane that ends for a loop that finished.
  @Test
  func aRefusalIsShownAndThePaneStays() throws {
    try withBox("echo 'graphcode: this loop is stopped' >&2; exit 3") { box in
      let done = try box.run(scripts().connect, typing: "\n")
      #expect(done.exit == 255)
      #expect(done.text.contains("── this loop is stopped ──"))
      #expect(done.text.contains("Press Enter to try again"))
      #expect(!box.calls.contains(attached))
    }
  }

  @Test(arguments: [
    "echo 'graphcode: unknown command: node open' >&2; exit 1",
    "echo \"graphcode: node open runs from the Mac's own shell, not from a remote host\"; exit 1",
    nil,
  ])
  func anOlderHostIsNamed(answer: String?) throws {
    try withBox(answer) { box in
      let done = try box.run(scripts().connect, typing: "\n")
      #expect(done.exit == 255)
      #expect(done.text.contains("Update graphcode on box.example to open this loop here."))
    }
  }

  private var askedAgain: String { asked + " --unless-finished" }

  /// The host's daemon may be replacing the session just then.
  @Test(arguments: [LoopType.turnBased, .goalBased])
  func oneThatIsGoneAfterADropIsTheDaemonsToJudge(type: LoopType) throws {
    try withBox("echo 2 > \"$HOME/live\"") { box in
      let live = box.home.appendingPathComponent("live")
      try Data("1".utf8).write(to: live)
      _ = try box.run(scripts(type).connect)
      try FileManager.default.removeItem(at: live)
      _ = try box.run(scripts(type).reconnect)
      #expect(box.calls.filter { $0 == askedAgain }.count == 1)
      #expect(box.calls.filter { $0 == attached }.count == 2)
    }
  }

  /// Ending the pane would report a loop that its daemon already counts as over once more.
  @Test
  func aFinishedLoopIsSaidToBeFinishedAndEnterOpensItAgain() throws {
    let answer =
      "case \"$*\" in *--unless-finished) echo 'graphcode: this loop is finished' >&2; exit 3;; "
      + "esac; echo 2 > \"$HOME/live\""
    try withBox(answer) { box in
      let live = box.home.appendingPathComponent("live")
      try Data("1".utf8).write(to: live)
      _ = try box.run(scripts().connect)
      try FileManager.default.removeItem(at: live)
      let done = try box.run(scripts().reconnect, typing: "\n")
      #expect(done.exit == 255)
      #expect(done.text.contains("── this loop is finished ──"))
      _ = try box.run(scripts().reconnect)
      #expect(box.calls.last { $0.hasPrefix("graphcode") } == asked)
    }
  }

  /// A person who opens a finished loop wants its conversation, also when the first dial fails.
  @Test
  func aPaneThatNeverJoinedAsksPlainly() throws {
    try withBox("exit 69") { box in
      let live = box.home.appendingPathComponent("live")
      try Data("1".utf8).write(to: live)
      _ = try box.run(scripts().connect)
      try FileManager.default.removeItem(at: live)
      _ = try box.run(scripts().connect)
      _ = try box.run(scripts().reconnect)
      #expect(box.calls.filter { $0 == asked }.count == 2)
      #expect(!box.calls.contains(askedAgain))
    }
  }

  /// The Mac tells a reboot from a loop that ended by this file, also after a take back.
  @Test
  func theBootMarkerIsNeverRemoved() throws {
    let refuse = "echo 'graphcode: this loop is finished' >&2; exit 3"
    try withBox(refuse) { box in
      let marker = box.home.appendingPathComponent(
        ".graphcode/boots/graphcode-\(nodeID.uuidString)")
      func boot() -> String? { try? String(contentsOf: marker, encoding: .utf8) }
      try FileManager.default.createDirectory(
        at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("an earlier boot".utf8).write(to: marker)
      for dial in [scripts().connect, scripts().reconnect] {
        _ = try box.run(dial, typing: "\n")
        #expect(boot() == "an earlier boot")
      }
      let live = box.home.appendingPathComponent("live")
      try Data("1".utf8).write(to: live)
      _ = try box.run(scripts().connect)
      let now = boot()
      #expect(now?.isEmpty == false && now != "an earlier boot")
      try FileManager.default.removeItem(at: live)
      _ = try box.run(scripts().reconnect, typing: "\n")
      #expect(boot() == now)
    }
  }

  /// `after` is what becomes of session 1 while the pane is in it, and `check` what the
  /// daemon says about the loop then.
  @Test(arguments: [
    (LoopType.goalBased, "rm \"$HOME/live\"", "exit 0", Int32(255)),
    (.goalBased, "echo 2 > \"$HOME/live\"", "exit 0", 255), (.goalBased, ":", "exit 0", 0),
    (.turnBased, "echo 2 > \"$HOME/live\"", "exit 0", 255), (.turnBased, ":", "exit 0", 0),
    (.turnBased, "rm \"$HOME/live\"", "exit 0", 0),
    (.turnBased, "rm \"$HOME/live\"", "echo 'graphcode: this loop is stopped' >&2; exit 3", 255),
    (.turnBased, "rm \"$HOME/live\"", "exit 69", 255),
  ])
  func aPaneEndsOnlyForALoopThatItsDaemonStillCountsAsOpen(
    type: LoopType, after: String, check: String, exit: Int32
  ) throws {
    try withBox(check, attach: after) { box in
      try Data("1".utf8).write(to: box.home.appendingPathComponent("live"))
      let done = try box.run(scripts(type).connect, typing: "\n")
      #expect(done.exit == exit)
      #expect(!box.calls.contains(asked))
      #expect(done.text.contains("this loop is stopped") == check.contains("stopped"))
    }
  }

  // MARK: - Which pane it is

  @Test
  func onlyAHostsProjectChangesWhatThePaneRuns() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-pane-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let list = DelegatedProjects(directory: directory)
    func argv(_ type: LoopType, isAgent: Bool = true) -> [String] {
      view(type, isAgent: isAgent).remoteCommand(
        at: location, settings: GraphcodeSettings(), list: list)
    }
    let types = [LoopType.turnBased, .goalBased, .sketch]
    let before = types.map { argv($0) } + [argv(.turnBased, isAgent: false)]
    #expect(before.allSatisfy { !$0.joined().contains("node open") })
    #expect(before[0].joined().contains("fix the build"))
    #expect(before[0].joined().contains(".shim-stamp"))

    try list.add(macName: "ssh://me@box.example/srv/else")
    #expect(types.map { argv($0) } + [argv(.turnBased, isAgent: false)] == before)

    try list.add(macName: location.projectPath)
    for type in types {
      let script = argv(type).joined()
      #expect(script.contains(nodeID.uuidString))
      #expect(script.contains("/srv/app"))
      #expect(script.contains("ask-open"))
      for launch in ["fix the build", ".shim-stamp", "GRAPHCODE_RESUME_ID"] {
        #expect(!script.contains(launch), "\(launch)")
      }
    }
    let shell = argv(.turnBased, isAgent: false).joined()
    #expect(shell.contains("zmx") && !shell.contains(".shim-stamp"))
    try list.recordHostName("/home/me/app", forMacName: location.projectPath)
    #expect(argv(.turnBased).joined().contains("/home/me/app"))

    // Nobody knows who runs it, so nothing is launched.
    try Data("{".utf8).write(to: list.fileURL)
    #expect(!argv(.turnBased).joined().contains("fix the build"))
  }

  // MARK: - The verb

  @Test
  func theVerbNamesOneLoop() throws {
    #expect(
      try GraphcodeCommand.parse(["node", "open", "/srv/app", nodeID.uuidString])
        == .openNode(projectPath: "/srv/app", nodeID: nodeID))
    #expect(
      try GraphcodeCommand.parse(
        ["node", "open", "/srv/app", nodeID.uuidString, "--unless-finished"])
        == .openNode(projectPath: "/srv/app", nodeID: nodeID, how: .unlessFinished))
    #expect(throws: (any Error).self) {
      try GraphcodeCommand.parse(["node", "open", "/srv/app"])
    }
    #expect(GraphcodeCommand.helpText.contains("graphcode node open"))
  }

  @Test
  func whatNoAskingWillOpenIsRefusedInWords() {
    func node(_ type: LoopType, _ state: LoopState = .idle) -> LoopNode {
      LoopNode(title: "Look", loopType: type, state: state)
    }
    let (fine, done) = (node(.turnBased), node(.goalBased, .succeeded))
    let stopped = node(.turnBased, .stopped)
    var lacking = node(.turnBased, .stopped)
    lacking.launchFailure = LaunchFailure(executable: "claude", backend: .claudeCode)
    let (inside, busy) = (node(.turnBased), node(.goalBased))
    var composite = node(.composite)
    composite.subGraph = LoopGraph(
      project: ProjectRef(path: "/srv/app", name: "app"), nodes: [inside, busy])
    let graph = LoopGraph(
      project: ProjectRef(path: "/srv/app", name: "app"),
      nodes: [fine, done, stopped, lacking, composite])
    func refusal(_ id: UUID) -> String { GraphcodeCommand.refusalToOpen(id, in: graph) ?? "none" }
    for open in [fine, done, stopped, busy] { #expect(refusal(open.id) == "none") }
    #expect(refusal(lacking.id).contains("claude is not on"))
    #expect(refusal(inside.id).contains("composite"))
    #expect(refusal(composite.id).contains("composite"))
    #expect(refusal(UUID()).contains("no loop"))
    for mode in [GraphcodeCommand.OpenRequest.check, .unlessFinished] {
      func again(_ id: UUID) -> String {
        GraphcodeCommand.refusalToOpen(id, in: graph, how: mode) ?? "none"
      }
      #expect(again(done.id).contains("finished"))
      #expect(again(stopped.id).contains("stopped"))
      #expect(again(fine.id) == "none")
    }
  }
}

/// What a host's daemon does about a loop that only a person starts.
@Suite
struct HostAttendedLoopTests: HostLinkTesting {
  private func withRegistry(
    isHost: Bool, _ body: (ProjectRegistry, Window, String, URL, Counter) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-attended-\(UUID().uuidString)", isDirectory: true)
      .resolvingSymlinksInPath()
    let support = root.appendingPathComponent("support", isDirectory: true)
    let project = root.appendingPathComponent("app", isDirectory: true)
    for folder in [support, project] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    if isHost { try Data().write(to: RemoteDaemons.hostMark(in: support)) }
    let launches = Counter()
    let (registry, window) = await start(support, launches)
    try await body(registry, window, project.path, support, launches)
  }

  private func start(_ support: URL, _ launches: Counter) async -> (ProjectRegistry, Window) {
    let registry = ProjectRegistry(
      persistenceDirectory: support, ensureSession: { _, _ in launches.add() },
      restoreRebootedSessions: nil, terminateSession: { _, _ in }, restartSession: nil,
      evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
      awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
      readActivity: nil, readSummary: nil, readSessionTitle: nil,
      readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: { _, _ in false },
      sessionLiveness: { _, _ in .absent }, composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
    let window = Window()
    await registry.addConnection(id: window.id, connection: window)
    await registry.handle(.restoreOpenProjects, connectionID: window.id)
    return (registry, window)
  }

  @Test(arguments: [false, true], [LoopType.turnBased, .sketch])
  func onlyAPersonStartsItAndOnlyAHostsDaemonDoesItForThem(
    isHost: Bool, type: LoopType
  ) async throws {
    try await withRegistry(isHost: isHost) { registry, window, project, support, launches in
      await registry.handle(.openProject(path: project), connectionID: window.id)
      let id = UUID()
      let draft = NodeDraft(id: id, title: "Look", loopType: type, firstInstruction: "Look")
      func send(_ command: GraphCommand) async {
        await registry.handle(
          .graphCommand(projectPath: project, command: command), connectionID: window.id)
      }
      await send(.createNode(draft))
      #expect(await window.nodes(project) == [id])
      await send(.messageNode(id, text: "hello", from: nil, followUp: false))
      await send(.messageNode(id, text: "later", from: nil, followUp: true))
      #expect(launches.value == 0)
      registry.flushPersistence()

      let (again, later) = await start(support, launches)
      await again.handle(.openProject(path: project), connectionID: later.id)
      await again.recoverSessions()
      #expect(await later.nodes(project) == [id])
      #expect(launches.value == 0)

      let open = GraphCommand.resumeSession(id)
      await again.handle(
        .graphCommand(projectPath: project, command: open), connectionID: later.id)
      #expect(launches.value == (isHost ? 1 : 0))
      await again.handle(
        .graphCommand(projectPath: project, command: .stopNode(id)), connectionID: later.id)
      await again.handle(
        .graphCommand(projectPath: project, command: open), connectionID: later.id)
      #expect(launches.value == (isHost ? 1 : 0))
    }
  }

  /// Images copied before the handover are in the folder of the Mac's name.
  @Test(arguments: [false, true])
  func deletingALoopOnAHostAlsoRemovesTheFolderOfTheMacsName(isHost: Bool) async throws {
    try await withRegistry(isHost: isHost) { registry, window, project, support, _ in
      let macName = "ssh://me@box.example\(project)"
      try JSONEncoder().encode([ProjectNames.Pair(macName: macName, hostName: project)])
        .write(to: support.appendingPathComponent("hub-names.json"))
      let ids = [UUID(), UUID()]
      await registry.handle(.openProject(path: project), connectionID: window.id)
      func folder(_ id: UUID) -> String {
        NodeMemory.directory(forProjectPath: macName, nodeID: id).path
      }
      for id in ids {
        await registry.handle(create(id, in: project), connectionID: window.id)
        try FileManager.default.createDirectory(
          atPath: folder(id), withIntermediateDirectories: true)
      }
      defer { for id in ids { try? FileManager.default.removeItem(atPath: folder(id)) } }
      await registry.handle(
        .graphCommand(projectPath: project, command: .deleteNode(ids[0])),
        connectionID: window.id)
      #expect(FileManager.default.fileExists(atPath: folder(ids[0])) == !isHost)
      #expect(FileManager.default.fileExists(atPath: folder(ids[1])))
      await registry.handle(.deleteProjectGraph(path: project), connectionID: window.id)
      #expect(FileManager.default.fileExists(atPath: folder(ids[1])) == !isHost)
    }
  }
}
