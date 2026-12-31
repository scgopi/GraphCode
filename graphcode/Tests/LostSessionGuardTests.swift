import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// A session can live on without a socket, where no `zmx ls` shows it. Nothing may be started
/// beside it, and it is ended only when it is certainly this session. The process here is a
/// real one; `zmx`, `ps` and `lsof` are not.
@Suite
struct LostSessionGuardTests {
  static let id = "5E11BA5E-0001-4000-8000-000000000001"
  static let name = "graphcode-\(id)"

  private func ensure(_ rig: LostSessionRig, shell: String = "/bin/sh") throws {
    try rig.run(
      ZmxSessionLauncher.launchDecisionScript(
        zmxPath: rig.zmx, sessionName: Self.name, agent: nil,
        run: ZmxSessionLauncher.quotedCommand([rig.zmx, "run", Self.name, "-d", "agent"]),
        logFragment: nil, stampCommand: nil), shell: shell)
  }

  @Test(arguments: ["/bin/sh", "/bin/dash", "/bin/bash", "/bin/zsh"])
  func aSessionWithoutASocketIsEndedBeforeAnotherIsStarted(shell: String) throws {
    let rig = try LostSessionRig()
    try ensure(rig, shell: shell)
    #expect(!rig.isAlive)
    #expect(rig.starts == 1)
    #expect(rig.wasAliveAtStart == false)
    #expect(rig.log.contains("\(Self.name) ensure lost-ended"))
  }

  /// Linux's `ps` takes macOS's column for the terminal and prints a dash for every process.
  @Test
  func aSessionIsFoundWithTheProcessListOfLinux() throws {
    let rig = try LostSessionRig()
    try rig.write("", to: "linux")
    try ensure(rig)
    #expect(!rig.isAlive)
    #expect(rig.starts == 1)
    #expect(rig.wasAliveAtStart == false)
  }

  @Test
  func aSessionThatWasOnlySlowIsLeftAlone() throws {
    let rig = try LostSessionRig()
    try rig.list("name=\(Self.name)\tpid=1\tclients=0\n", from: 4)
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-listed-again"))
  }

  @Test
  func aSessionWhoseSocketIsThereIsNeverEnded() throws {
    let rig = try LostSessionRig()
    try rig.write("", to: "z/\(Self.name)")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  @Test
  func aSessionThatShowsUpButDoesNotAnswerIsNeverEnded() throws {
    let rig = try LostSessionRig()
    try rig.list("name=\(Self.name)\terr=Timeout\tstatus=unreachable\n", from: 3)
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  @Test
  func theSameNameInAnotherFolderIsNeitherEndedNorStartedAgain() throws {
    let rig = try LostSessionRig()
    try rig.write("n/somewhere/else\n", to: "lsof.out")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  @Test
  func nothingStartsBesideASessionThatWillNotEnd() throws {
    let rig = try LostSessionRig(ignoresTerm: true)
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  @Test
  func nothingStartsBesideAnAgentThatOutlivesItsSession() async throws {
    let rig = try LostSessionRig()
    let agent = try LostSessionRig()
    // No system gives a process such a number: a real one would count as living.
    let (login, launcher) = (4_999_990, 4_999_991)
    try rig.addProcess(
      """
      \(login) \(rig.pid) \(login) ttys001 bash -bash
      \(launcher) \(login) \(launcher) ttys001 node node codex
      \(agent.pid) \(launcher) \(launcher) ttys001 codex codex
      """)
    try ensure(rig)
    #expect(!rig.isAlive)
    #expect(agent.isAlive)
    #expect(rig.starts == 0)

    try ensure(rig)
    #expect(rig.starts == 0, "its session is gone, but the agent still works")
    let listing = await ZmxSessionLauncher.listSessions(
      zmx: URL(fileURLWithPath: rig.zmx), environment: rig.environment)
    #expect(listing?.output == "name=\(Self.name)\terr=NoSocket\tstatus=unreachable\n")
    #expect(
      try rig.run(ZmxSessionLauncher.remoteKillScript(forNode: node(), at: location(rig))).status
        == 1)

    agent.end()
    try ensure(rig)
    #expect(rig.starts == 1)
  }

  @Test
  func aNewProcessWithAnOldNumberHoldsNothingBack() throws {
    let rig = try LostSessionRig(isDaemon: false)
    try rig.write("\(rig.pid) Thu Jan 1 00:00:00 1970\n", to: ".graphcode/lost/\(Self.name)")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 1)
  }

  @Test
  func aSessionThatCannotBeRememberedIsNotEnded() throws {
    let rig = try LostSessionRig()
    try rig.write("", to: ".graphcode/lost")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  @Test
  func aListingThatFailsEndsNothing() throws {
    let rig = try LostSessionRig()
    try rig.write("3", to: "fails.from")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unreachable"))
  }

  /// An agent that ended leaves its session listed, with a living process and `ended=`.
  @Test
  func aFinishedAgentIsReplacedWithoutEndingItsSession() throws {
    let rig = try LostSessionRig()
    try rig.list("name=\(Self.name)\tpid=1\tended=5\n", from: 1)
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 1)
  }

  @Test
  func aProcessTableThatCannotBeReadStartsNothing() throws {
    let rig = try LostSessionRig()
    try rig.write("", to: "ps.fails")
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
    #expect(rig.log.contains("skipped-unknown"))
  }

  @Test(arguments: [
    // A pane that is attached, or was: the client of a session, not the session.
    "92 1 92 ttys001 zmx /a b/zmx attach \(name)",
    // Another loop, told about this one.
    "92 1 92 ?? zmx /a/zmx run graphcode-0 -d claude ask zmx run \(name) ",
    "92 1 92 ?? zmx /a/zmx run \(name)0 -d claude",
    "92 1 92 ?? sh /bin/sh -c zmx run \(name) -d",
  ])
  func aLoopThatHasEndedStarts(besides process: String) throws {
    let rig = try LostSessionRig(isDaemon: false)
    try rig.addProcess(process)
    try ensure(rig)
    #expect(rig.isAlive)
    #expect(rig.starts == 1)
  }

  // MARK: - On a host

  private func node() throws -> LoopNode {
    LoopNode(
      id: try #require(UUID(uuidString: Self.id)), title: "Fix", loopType: .goalBased,
      goal: GoalSpec(summary: "tests pass"), backend: .claudeCode)
  }

  private func location(_ rig: LostSessionRig) -> RemoteProjectLocation {
    RemoteProjectLocation(user: "dev", host: "box", port: nil, remotePath: rig.directory.path)
  }

  private func hostEnsure(
    _ rig: LostSessionRig, shell: String = "/bin/sh", flags: [String] = []
  ) throws {
    let built = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: node(), at: location(rig), settings: GraphcodeSettings()))
    try rig.run(built.script, shell: shell, flags: flags)
  }

  @Test(arguments: ["/bin/sh", "/bin/zsh"])
  func aHostEndsALostSessionBeforeItStartsAnother(shell: String) throws {
    let rig = try LostSessionRig()
    try hostEnsure(rig, shell: shell)
    #expect(rig.starts == 1)
    #expect(rig.wasAliveAtStart == false)
  }

  @Test(arguments: ["/bin/sh", "/bin/zsh"])
  func aHostStartsNothingBesideASessionItCannotReach(shell: String) throws {
    let rig = try LostSessionRig()
    try rig.write("", to: "z/\(Self.name)")
    try hostEnsure(rig, shell: shell)
    #expect(rig.isAlive)
    #expect(rig.starts == 0)
  }

  @Test(arguments: [[], ["-e"]])
  func aHostStartsALoopThatHasEnded(flags: [String]) throws {
    let rig = try LostSessionRig(isDaemon: false)
    try hostEnsure(rig, flags: flags)
    #expect(rig.starts == 1)
  }

  @Test
  func anOrdinaryStartOnAHostWaitsForTheOneUnderWay() throws {
    let rig = try LostSessionRig(isDaemon: false)
    let claim = rig.directory.appendingPathComponent(".graphcode/launching/\(Self.name)")
    try FileManager.default.createDirectory(at: claim, withIntermediateDirectories: true)
    try hostEnsure(rig)
    #expect(rig.starts == 0)
    try FileManager.default.removeItem(at: claim)
    try hostEnsure(rig)
    #expect(rig.starts == 1)
    #expect(!FileManager.default.fileExists(atPath: claim.path))
  }

  @Test
  func aLostSessionReadsAsUnreachableNotAsGone() throws {
    let rig = try LostSessionRig()
    let status = ZmxSessionLauncher.remoteStatusScript(forNode: try node(), label: "presence")
    let output = try rig.run(status).output
    #expect(ZmxSessionLauncher.parseRemoteStatus(succeeded: true, output: output) == .unreachable)
    rig.end()
    let after = try rig.run(status).output
    #expect(ZmxSessionLauncher.parseRemoteStatus(succeeded: true, output: after) == .absent)

    let listing = LostSessionGuard.listing(
      "name=other\tpid=1", addingLost: ["other", "graphcode-1"])
    #expect(listing == "name=other\tpid=1\nname=graphcode-1\terr=NoSocket\tstatus=unreachable\n")
    #expect(
      ZmxSessionLauncher.parseSessionTaskState(lsOutput: listing, sessionName: "graphcode-1")
        == .unknown)
  }

  @Test
  func endingALoopOnAHostEndsItsLostSessionOrSaysSo() throws {
    let script = ZmxSessionLauncher.remoteKillScript(
      forNode: try node(), at: RemoteProjectLocation(host: "box", remotePath: "/x"))
    let lost = try LostSessionRig()
    #expect(try lost.run(script).status == 0)
    #expect(!lost.isAlive)
    let stuck = try LostSessionRig(ignoresTerm: true)
    #expect(try stuck.run(script).status == 1)
  }

  // MARK: - On this Mac

  @Test
  func theLocalListingShowsALostSession() async throws {
    let rig = try LostSessionRig()
    let lost = await ZmxSessionLauncher.listSessions(
      zmx: URL(fileURLWithPath: rig.zmx), environment: rig.environment)
    #expect(lost?.output == "name=\(Self.name)\terr=NoSocket\tstatus=unreachable\n")
    rig.end()
    let gone = await ZmxSessionLauncher.listSessions(
      zmx: URL(fileURLWithPath: rig.zmx), environment: rig.environment)
    #expect(gone?.output == "")
  }

  @Test
  func endingALoopIsConfirmedOnlyWhenItsLostSessionIsGone() async throws {
    let lost = try LostSessionRig()
    #expect(
      await ZmxSessionLauncher.killConfirmingDeath(
        sessionNamed: Self.name, zmx: URL(fileURLWithPath: lost.zmx),
        environment: lost.environment))
    #expect(!lost.isAlive)
    let stuck = try LostSessionRig(ignoresTerm: true)
    #expect(
      await !ZmxSessionLauncher.killConfirmingDeath(
        sessionNamed: Self.name, zmx: URL(fileURLWithPath: stuck.zmx),
        environment: stuck.environment))
  }

  // MARK: - In a pane

  @Test
  func everyPaneThatCreatesASessionLooksFirst() throws {
    func position(_ text: String, in script: Substring) throws -> Substring.Index {
      try #require(script.range(of: text), "\(text)").lowerBound
    }
    let id = UUID()
    func pane(at path: String) -> GhosttyTerminalView {
      GhosttyTerminalView(
        surfaceID: id, sessionName: SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName,
        launchesClaudeCode: true, loopType: .turnBased, initialPrompt: "fix the build",
        workingDirectory: path, projectPath: path, onProcessExited: { _ in })
    }
    let first = try #require(
      pane(at: "/tmp").localResumeOrFreshCommand(agentLaunch: ["claude"])?.last)
    #expect(try position("gc_lost=$(", in: first[...]) < position("open fresh", in: first[...]))
    SessionIDStore.save("abc-123", forNodeID: id)
    defer { SessionIDStore.remove(forNodeID: id) }
    let resumed = try #require(
      pane(at: "/tmp").localResumeOrFreshCommand(agentLaunch: ["claude"])?.last)
    #expect(
      try position("gc_lost=$(", in: resumed[...]) < position("open resume", in: resumed[...]))

    let location = RemoteProjectLocation(user: "dev", host: "box", remotePath: "/x")
    let remote = try #require(
      pane(at: location.projectPath).remoteCommand(at: location, settings: GraphcodeSettings())
        .last)
    let split = try #require(remote.range(of: "while :; do"))
    for (half, dial) in [
      (remote[..<split.lowerBound], "connect"), (remote[split.upperBound...], "reboot"),
    ] {
      let look = try position("gc_lost=$(", in: half)
      #expect(try look < position("\(dial) resume", in: half))
      #expect(try look < position("\(dial) fresh", in: half))
    }
  }

  @Test
  func aPaneStartsNothingBesideASessionItCannotReach() throws {
    func open(_ rig: LostSessionRig) throws -> (output: String, status: Int32) {
      try rig.run(
        LostSessionGuard.paneFragment(
          zmxPath: rig.zmx, sessionName: Self.name, dial: "open", exitCode: 7) + "echo started")
    }
    #expect(try open(LostSessionRig()).output == "started\n")
    #expect(try open(LostSessionRig(isDaemon: false)).output == "started\n")
    let rig = try LostSessionRig()
    try rig.write("", to: "z/\(Self.name)")
    let refused = try open(rig)
    #expect(refused.status == 7)
    #expect(!refused.output.contains("started"))
    #expect(rig.log.contains("open skipped-unreachable"))
  }
}

// MARK: - With the real zmx

extension LostSessionGuardTests {
  private static let zmx = ZmxLocator.binaryURL

  /// macOS's temporary folder is a link, and with its target in front of it the path of a
  /// session's socket is too long for a socket.
  @Test(.enabled(if: ZmxLocator.isInstalled), arguments: [false, true])
  func aSessionIsStartedAgainOnlyOnceItsHolderIsGone(isGone: Bool) async throws {
    let folder = URL(fileURLWithPath: "/private/tmp/gc-dead-\(UUID().uuidString.prefix(8))")
    let target = folder.appendingPathComponent(String(repeating: "d", count: 100))
    let link = folder.appendingPathComponent("z")
    let name = "graphcode-\(UUID().uuidString)"
    let environment = ["HOME": folder.path, "ZMX_DIR": link.path]
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    defer { try? FileManager.default.removeItem(at: folder) }

    func ensure() async -> Int32? {
      let script = ZmxSessionLauncher.launchDecisionScript(
        zmxPath: Self.zmx.path, sessionName: name, agent: nil,
        run: ZmxSessionLauncher.quotedCommand([Self.zmx.path, "run", name, "-d", "sleep", "600"]),
        logFragment: nil, stampCommand: nil)
      return await ZmxSessionLauncher.runCollectingOutput(
        URL(fileURLWithPath: "/bin/sh"), ["-c", script], extraEnvironment: environment)?.status
    }
    func session() async throws -> (liveness: SessionLiveness, pid: Int32?) {
      let listing = try #require(
        await ZmxSessionLauncher.listSessions(zmx: Self.zmx, environment: environment))
      return (
        ZmxSessionLauncher.sessionLiveness(
          lsStatus: listing.status, lsOutput: listing.output, sessionName: name),
        listing.output.split(whereSeparator: \.isWhitespace)
          .first { $0.hasPrefix("pid=") }.flatMap { Int32($0.dropFirst(4)) }
      )
    }

    _ = await ensure()
    let shell = try #require(try await session().pid)
    let parent = await ZmxSessionLauncher.runCollectingOutput(
      URL(fileURLWithPath: "/bin/ps"), ["-o", "ppid=", "-p", "\(shell)"])
    let holder = try #require(
      Int32((parent?.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
    try #require(holder > 1)

    if isGone {
      kill(holder, SIGKILL)
      kill(shell, SIGKILL)
      for _ in 0..<200 where kill(holder, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
      #expect(try await session().liveness == .absent)
      _ = await ensure()
      let again = try await session()
      #expect(again.liveness == .live)
      #expect(again.pid != shell)
    } else {
      kill(holder, SIGSTOP)
      #expect(try await session().liveness == .unknown)
      kill(holder, SIGCONT)
      #expect(try await session().pid == shell)
    }
    _ = await ZmxSessionLauncher.killConfirmingDeath(
      sessionNamed: name, zmx: Self.zmx, environment: environment)
  }
}

private final class LostSessionRig {
  let directory: URL
  private let process = Process()
  var pid: Int32 { process.processIdentifier }
  var isAlive: Bool { kill(pid, 0) == 0 }
  var zmx: String { directory.appendingPathComponent("zmx").path }
  var starts: Int { read("starts").split(separator: "\n").count }
  var wasAliveAtStart: Bool? {
    read("starts").split(separator: "\n").first.map { $0 == "alive" }
  }
  var log: String { read(".graphcode/dials.log") }
  var environment: [String: String] {
    ["HOME": directory.path, "PATH": "\(directory.path):/usr/bin:/bin:/usr/sbin:/sbin"]
  }

  init(isDaemon: Bool = true, ignoresTerm: Bool = false) throws {
    directory = URL(fileURLWithPath: "/private/tmp/gc-lost-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("z"), withIntermediateDirectories: true)
    let ready = directory.appendingPathComponent("ready").path
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
      "-c", "\(ignoresTerm ? "trap '' TERM; " : "")echo > '\(ready)'; exec sleep 600",
    ]
    try process.run()
    for _ in 0..<10_000 where !FileManager.default.fileExists(atPath: ready) { usleep(1000) }
    try #require(FileManager.default.fileExists(atPath: ready))

    try write("", to: "extra")
    try write("n\(directory.path)/z\n", to: "lsof.out")
    try tool("lsof", "cat \"$d/lsof.out\"")
    try tool("python3", "exit 0")
    try tool("uname", "if [ -e \"$d/linux\" ]; then echo Linux; else exec /usr/bin/uname; fi")
    try tool("sleep", "exec /bin/sleep 0.01")
    let row =
      isDaemon
      ? "kill -0 \(pid) 2>/dev/null && echo '\(pid) 1 \(pid) ?? zmx /a b/zmx run \(LostSessionGuardTests.name) -d x'"
      : ":"
    try tool(
      "ps",
      """
      case "$*" in *lstart*) exec /bin/ps "$@";; esac
      [ -e "$d/ps.fails" ] && exit 1
      { echo '1 0 1 ?? init init'; \(row); cat "$d/extra"; } | if [ -e "$d/linux" ]; then
        case "$*" in *tdev*) sed -E 's/^([0-9]+ [0-9]+ [0-9]+) [^ ]+/\\1 -/';; *) sed 's/??/?/';; esac
      else cat; fi
      """)
    try tool(
      "zmx",
      """
      case "$1" in
        ls) echo x >>"$d/listings"; n=$(wc -l <"$d/listings")
            [ -e "$d/fails.from" ] && [ "$n" -ge "$(cat "$d/fails.from")" ] && exit 1
            [ -e "$d/from" ] && [ "$n" -ge "$(cat "$d/from")" ] && cat "$d/rows"; exit 0;;
        version) printf 'zmx\\t\\t0\\nsocket_dir\\t%s\\n' "$d/z";;
        get|kill) exit 1;;
        run) if kill -0 \(pid) 2>/dev/null; then echo alive; else echo gone; fi >>"$d/starts";;
      esac
      """)
  }

  deinit {
    end()
    try? FileManager.default.removeItem(at: directory)
  }

  func end() {
    kill(pid, SIGKILL)
    // `waitUntilExit` can wait forever after an `await` has changed the thread.
    for _ in 0..<10_000 where isAlive { usleep(1000) }
    #expect(!isAlive, "the process did not end within 10 s")
  }

  func list(_ rows: String, from round: Int) throws {
    try write(rows, to: "rows")
    try write("\(round)", to: "from")
  }

  func addProcess(_ row: String) throws { try write(row + "\n", to: "extra") }

  func write(_ text: String, to name: String) throws {
    let file = directory.appendingPathComponent(name)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: file, atomically: true, encoding: .utf8)
  }

  private func read(_ name: String) -> String {
    (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
  }

  private func tool(_ name: String, _ body: String) throws {
    try write("#!/bin/sh\nd='\(directory.path)'\n\(body)\n", to: name)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: directory.appendingPathComponent(name).path)
  }

  @discardableResult
  func run(_ script: String, shell: String = "/bin/sh", flags: [String] = []) throws -> (
    output: String, status: Int32
  ) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments =
      shell.hasSuffix("zsh") ? ["-f"] + flags + ["-c", script] : flags + ["-c", script]
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(bytes: data, encoding: .utf8) ?? "", process.terminationStatus)
  }
}
