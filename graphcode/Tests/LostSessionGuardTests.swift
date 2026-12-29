import Foundation
import Testing

@testable import GraphcodeKit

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
  func nothingStartsBesideAnAgentThatOutlivesItsSession() throws {
    let rig = try LostSessionRig()
    let agent = try LostSessionRig()
    try rig.addProcess("\(agent.pid) \(rig.pid) ?? bash -bash")
    try ensure(rig)
    #expect(agent.isAlive)
    #expect(rig.starts == 0)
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
    "1 1 ttys001 zmx /a b/zmx attach \(name)",
    // Another loop, told about this one.
    "1 1 ?? zmx /a/zmx run graphcode-0 -d claude ask zmx run \(name) ",
    "1 1 ?? zmx /a/zmx run \(name)0 -d claude",
    "1 1 ?? sh /bin/sh -c zmx run \(name) -d",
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

  private func hostEnsure(_ rig: LostSessionRig, shell: String = "/bin/sh") throws {
    let built = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(
        forNode: node(), at: location(rig), settings: GraphcodeSettings()))
    try rig.run(built.script, shell: shell)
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

  // MARK: - In a pane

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

private final class LostSessionRig {
  let directory: URL
  private let process = Process()
  var pid: Int32 { process.processIdentifier }
  var isAlive: Bool { process.isRunning }
  var zmx: String { directory.appendingPathComponent("zmx").path }
  var starts: Int { read("starts").split(separator: "\n").count }
  var wasAliveAtStart: Bool? {
    read("starts").split(separator: "\n").first.map { $0 == "alive" }
  }
  var log: String { read(".graphcode/dials.log") }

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
    while !FileManager.default.fileExists(atPath: ready) { usleep(1000) }

    try write("", to: "extra")
    try write("n\(directory.path)/z\n", to: "lsof.out")
    try tool("lsof", "cat \"$d/lsof.out\"")
    try tool("python3", "exit 0")
    try tool("sleep", "exec /bin/sleep 0.01")
    let row =
      isDaemon
      ? "kill -0 \(pid) 2>/dev/null && echo '\(pid) 1 ?? zmx /a b/zmx run \(LostSessionGuardTests.name) -d x'"
      : ":"
    try tool(
      "ps", "[ -e \"$d/ps.fails\" ] && exit 1; echo '1 0 ?? init init'; \(row); cat \"$d/extra\"")
    try tool(
      "zmx",
      """
      case "$1" in
        ls) echo x >>"$d/listings"; n=$(wc -l <"$d/listings")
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
    process.waitUntilExit()
  }

  func list(_ rows: String, from round: Int) throws {
    try write(rows, to: "rows")
    try write("\(round)", to: "from")
  }

  func addProcess(_ row: String) throws { try write(row + "\n", to: "extra") }

  func write(_ text: String, to name: String) throws {
    try text.write(
      to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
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
  func run(_ script: String, shell: String = "/bin/sh") throws -> (output: String, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = shell.hasSuffix("zsh") ? ["-f", "-c", script] : ["-c", script]
    process.environment = [
      "HOME": directory.path, "PATH": "\(directory.path):/usr/bin:/bin:/usr/sbin:/sbin",
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(bytes: data, encoding: .utf8) ?? "", process.terminationStatus)
  }
}
