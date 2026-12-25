import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

/// The tunnel over real ssh, sshd and sockets on this Mac.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostTunnelTests {
  private static let quick = HostTunnel.Timing(
    firstWait: .milliseconds(200), longestWait: .seconds(1), steadyAfter: .seconds(30),
    sshLimit: .seconds(20), codespaceLimit: .seconds(20))
  private let hubID = UUID()

  @Test
  func eachDaemonIsReachedFromTheOtherSide() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      #expect(GreetingListener.greeting(at: rig.localSocket) == "host")
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")

      await tunnel.stop()

      #expect(rig.clients().isEmpty)
      #expect(await settles { LoopbackSSH.inode(rig.hubSocket) == nil })
      #expect(LoopbackSSH.inode(rig.hostSocket) != nil)
      #expect(await tunnel.state == .idle)
    }
  }

  @Test
  func withTheRampOffNothingIsDialed() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await RemoteDaemons.$rampOverride.withValue(false) { await tunnel.start() }
      try await Task.sleep(for: .seconds(1))
      #expect(rig.sessions.isEmpty)
      #expect(await tunnel.state == .idle)
      #expect(!FileManager.default.fileExists(atPath: rig.directory.path + "/t"))
    }
  }

  @Test
  func aHostOutsideTheListIsNotDialed() async throws {
    try await withRig { rig in
      try rig.list.remove(macName: rig.location.projectPath)
      try rig.list.add(macName: "ssh://dev@elsewhere/srv/app")
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try await Task.sleep(for: .seconds(1))
      #expect(rig.sessions.isEmpty)
      #expect(await tunnel.state == .idle)
    }
  }

  @Test
  func aHostThatLeavesTheListIsLetGo() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })

      try rig.list.remove(macName: rig.location.projectPath)

      #expect(await settles(5) { await tunnel.state == .idle })
      #expect(rig.clients().isEmpty)
    }
  }

  /// A connection that is up keeps going; a new one needs the list.
  @Test
  func aDamagedListStopsNewDialsOnly() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      let intact = try Data(contentsOf: rig.list.fileURL)
      try Data("{".utf8).write(to: rig.list.fileURL)
      try await Task.sleep(for: .seconds(2))
      #expect(await isUp(tunnel))
      let dials = rig.sessions.count

      kill(try #require(rig.sessions.last), SIGKILL)

      #expect(await settles { await isDown(tunnel, .listUnreadable) })
      #expect(rig.sessions.count == dials)
      try intact.write(to: rig.list.fileURL)
      #expect(await settles { await isUp(tunnel) })
      await tunnel.stop()
    }
  }

  /// The old forwarder's socket on the host leads back to this Mac's own daemon.
  @Test
  func nothingIsDialedWhileAForwarderStillServesTheHost() async throws {
    try await withRig { rig in
      let forwarder = RemoteSocketForwarder(
        script: { location in
          RemoteSocketForwarder.sshForwardScript(
            claim: "printf free:/remote", check: "printf ino:5",
            forward: "while :; do sleep 1; done",
            host: RemoteSocketForwarder.logHost(location.authority), recheck: 1)
        }, hostOwnsSocket: { _ in false })
      await forwarder.ensureForwarding(to: rig.location)
      try await Task.sleep(for: .seconds(1))
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .forwarderRunning) })
      try await Task.sleep(for: .seconds(2))
      #expect(rig.sessions.isEmpty)

      await forwarder.release(rig.location)

      #expect(await settles { await isUp(tunnel) })
      await tunnel.stop()
    }
  }

  @Test
  func aCutLinkIsReportedAndRestored() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      let seen = Seen(tunnel)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      let first = LoopbackSSH.inode(rig.hubSocket)

      kill(try #require(rig.sessions.last), SIGKILL)

      #expect(await settles { await seen.downs == 1 })
      try #require(await settles { await isUp(tunnel) })
      #expect(LoopbackSSH.inode(rig.hubSocket) != first)
      #expect(GreetingListener.greeting(at: rig.localSocket) == "host")
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")
      #expect(rig.clients().count == 1)
      await tunnel.stop()
    }
  }

  /// The network goes without a word: the host's sshd still holds `hub.sock`, and still
  /// answers on it, when the Mac dials again.
  @Test
  func aLinkThatGoesSilentIsReplacedWhileTheHostStillHoldsTheOldOne() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      let first = LoopbackSSH.inode(rig.hubSocket)
      let silent = try #require(rig.sessions.last)

      kill(silent, SIGSTOP)

      #expect(await settles(30) { await !isUp(tunnel) })
      try #require(await settles { await isUp(tunnel) })
      let second = LoopbackSSH.inode(rig.hubSocket)
      #expect(second != first)
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")

      // The old connection ends at last, and must not take the new one's socket with it.
      kill(silent, SIGKILL)
      try await Task.sleep(for: .seconds(1))
      #expect(LoopbackSSH.inode(rig.hubSocket) == second)
      await tunnel.stop()
    }
  }

  @Test
  func aDialThatHangsIsGivenUpAndLeavesNothingRunning() async throws {
    try await withRig { rig in
      let marker = "sleep 41\(Int.random(in: 1000...9999))"
      let hung = rig.directory.path + "/hung"
      // Ignores TERM, as a hung gh or ProxyCommand may.
      try LoopbackSSH.script(hung, "trap '' TERM; \(marker) & wait")
      var timing = Self.quick
      timing.sshLimit = .seconds(1)
      let tunnel = HostTunnel(
        dial: rig.dial(hubID: hubID, ssh: hung), list: rig.list, timing: timing)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .timedOut) })

      await tunnel.stop()

      #expect(await settles(3) { LoopbackSSH.processes(matching: "^\(marker)$").isEmpty })
    }
  }

  @Test
  func anSSHThatStopsRespondingIsKilledAndReplaced() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      let frozen = try #require(rig.clients().first)
      kill(frozen, SIGSTOP)

      await tunnel.reconnect()

      #expect(kill(frozen, 0) != 0)
      try #require(await settles { await isUp(tunnel) })
      #expect(GreetingListener.greeting(at: rig.localSocket) == "host")
      await tunnel.stop()
    }
  }

  @Test
  func anotherMacsSocketIsLeftAlone() async throws {
    try await withRig { rig in
      let other = try GreetingListener(path: rig.hubSocket, greeting: "other")
      defer { other.stop() }
      try "\(UUID().uuidString) \(LoopbackSSH.inode(rig.hubSocket) ?? 0)\n".write(
        toFile: rig.home + "/.graphcode/hub.owner", atomically: true, encoding: .utf8)
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .hubTaken) })
      await tunnel.stop()
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "other")
    }
  }

  @Test
  func onlyASocketThisMacMadeIsCleared() async throws {
    try await withRig { rig in
      try GreetingListener.leaveDeadSocket(at: rig.hubSocket)
      let owner = rig.home + "/.graphcode/hub.owner"
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .hubTaken) })
      #expect(LoopbackSSH.inode(rig.hubSocket) != nil)

      // As after the host itself restarted, taking the last connection with it.
      try "\(hubID.uuidString) \(LoopbackSSH.inode(rig.hubSocket) ?? 0)\n".write(
        toFile: owner, atomically: true, encoding: .utf8)
      #expect(await settles { await isUp(tunnel) })
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")
      await tunnel.stop()
    }
  }

  @Test
  func anUnreachableHostSaysWhyAndSinceWhen() async throws {
    try await withRig { rig in
      let refused = rig.directory.path + "/refused"
      try LoopbackSSH.script(refused, "echo 'Permission denied (publickey).' >&2; exit 255")
      let tunnel = HostTunnel(
        dial: rig.dial(hubID: hubID, ssh: refused), list: rig.list, timing: Self.quick)
      let seen = Seen(tunnel)
      await start(tunnel)
      #expect(
        await settles {
          await isDown(tunnel, .unreachable("Permission denied (publickey)."))
        })
      try await Task.sleep(for: .seconds(2))
      // Later failures of the same outage are not news, and do not move its start.
      #expect(await seen.downs == 1)
      await tunnel.stop()
    }
  }

  /// `python3` stands in for the daemon, so that it can be killed.
  @Test(arguments: [false, true])
  func aKilledDaemonLeavesNoSSHBehind(frozen: Bool) async throws {
    try await withRig { rig in
      let dial = rig.dial(hubID: hubID)
      let invocation = try #require(dial.forwardInvocation(home: rig.home))
      try FileManager.default.createDirectory(
        atPath: rig.directory.path + "/t", withIntermediateDirectories: true)
      let daemon = Process()
      daemon.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
      daemon.arguments =
        [
          "-c",
          "import subprocess,sys;"
            + "subprocess.Popen(sys.argv[1:],stdin=subprocess.PIPE,start_new_session=True).wait()",
          "/bin/sh", "-c", SupervisedDial.script, "graphcode-tunnel",
        ] + invocation
      daemon.standardOutput = FileHandle.nullDevice
      daemon.standardError = FileHandle.nullDevice
      try daemon.run()
      try #require(await settles { LoopbackSSH.inode(rig.hubSocket) != nil })
      let client = try #require(rig.clients().first)
      if frozen { kill(client, SIGSTOP) }

      kill(daemon.processIdentifier, SIGKILL)

      #expect(await settles(8) { rig.clients().isEmpty })
      #expect(
        await settles(3) {
          LoopbackSSH.processes(matching: "graphcode-tunnel .*\(rig.directory.path)").isEmpty
        })
      #expect(await settles { LoopbackSSH.inode(rig.hubSocket) == nil })
    }
  }

  // MARK: - Codespaces

  @Test
  func aStoppedCodespaceIsNotDialed() async throws {
    try await withFakeGh(state: "Shutdown") { directory, dial in
      let tunnel = HostTunnel(
        dial: dial, list: try codespaceList(directory), timing: Self.quick,
        breaker: breaker(directory),
        isCodespaceRunning: { _ in false })
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .codespaceStopped) })
      try await Task.sleep(for: .seconds(1))
      await tunnel.stop()
      #expect(calls(directory).isEmpty)
    }
  }

  /// It stopped after the check and before the dial. `gh codespace ssh` would start it.
  @Test
  func aCodespaceThatStopsJustBeforeTheDialIsNotStarted() async throws {
    try await withFakeGh(state: "Shutdown") { directory, dial in
      let tunnel = HostTunnel(
        dial: dial, list: try codespaceList(directory), timing: Self.quick,
        breaker: breaker(directory),
        isCodespaceRunning: { _ in true })
      await start(tunnel)
      #expect(await settles { calls(directory).count >= 2 })
      await tunnel.stop()
      #expect(calls(directory).allSatisfy { $0.hasPrefix("api ") })
    }
  }

  @Test
  func aCodespaceThatIsDownIsDialedAtTheBreakersPace() async throws {
    try await withFakeGh(state: "Available") { directory, dial in
      let tunnel = HostTunnel(
        dial: dial, list: try codespaceList(directory), timing: Self.quick,
        breaker: CodespaceDialBreaker(
          schedule: CodespaceDialSchedule(
            freeRetryWindow: 1, holdUntil: 600, pauseAfter: 900, slowRetryInterval: 600),
          markerDirectory: directory),
        isCodespaceRunning: { _ in true })
      await start(tunnel)
      #expect(await settles { calls(directory).contains { $0.hasPrefix("codespace ssh -c") } })
      try await Task.sleep(for: .seconds(3))
      let dials = calls(directory).count
      try await Task.sleep(for: .seconds(3))
      #expect(calls(directory).count == dials)
      await tunnel.stop()
    }
  }

  @Test
  func aCodespaceDialCarriesTheForwardsPastGhToSSH() throws {
    let location = try #require(
      RemoteProjectLocation.parse(projectPath: "codespace://fluffy-space/workspaces/app"))
    let dial = HostTunnelDial(
      location: location, hubID: hubID, localSocket: "/m/l.sock", daemonSocket: "/m/d.sock",
      gh: "/opt/gh")
    let invocation = try #require(dial.forwardInvocation(home: "/home/dev"))
    #expect(invocation.first == "/bin/sh")
    let gh = try #require(invocation.lastIndex(of: "/opt/gh"))
    #expect(
      Array(invocation[gh...].prefix(6))
        == ["/opt/gh", "codespace", "ssh", "-c", "fluffy-space", "--"])
    #expect(invocation.contains("/m/l.sock:/home/dev/.graphcode/graphcoded.sock"))
    #expect(invocation.contains("/home/dev/.graphcode/hub.sock:/m/d.sock"))
  }

  // MARK: - What a host may say

  @Test
  func aHomeThatCannotBeAForwardIsRefused() {
    #expect(HostTunnelDial.preparation(from: "free:/home/dev") == .free(home: "/home/dev"))
    #expect(HostTunnelDial.preparation(from: "taken") == .taken)
    for home in ["", "/", "dev", "/home/a:b", "/home/${X}", "/home/a\u{7}", "/home/a\\b"] {
      #expect(HostTunnelDial.preparation(from: "free:" + home) == nil)
    }
    #expect(HostTunnelDial.preparation(from: "hello") == nil)
  }

  @Test
  func theHubIDSurvivesARestart() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    #expect(try HostTunnel.hubID(in: directory) == HostTunnel.hubID(in: directory))
  }

  // MARK: - Support

  private func start(_ tunnel: HostTunnel) async {
    await RemoteDaemons.$rampOverride.withValue(true) { await tunnel.start() }
  }

  private func isUp(_ tunnel: HostTunnel) async -> Bool {
    if case .up = await tunnel.state { return true }
    return false
  }

  private func isDown(_ tunnel: HostTunnel, _ problem: HostTunnel.Problem) async -> Bool {
    if case .down(_, problem) = await tunnel.state { return true }
    return false
  }

  private func settles(
    _ seconds: Int = 15, _ condition: () async throws -> Bool
  ) async rethrows -> Bool {
    for _ in 0..<(seconds * 10) {
      if try await condition() { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  private func withRig(_ body: (LoopbackSSH) async throws -> Void) async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let host = try GreetingListener(path: rig.hostSocket, greeting: "host")
    defer { host.stop() }
    let mac = try GreetingListener(path: rig.macSocket, greeting: "mac")
    defer { mac.stop() }
    try await body(rig)
  }

  private func breaker(_ directory: URL) -> CodespaceDialBreaker {
    CodespaceDialBreaker(markerDirectory: directory)
  }

  private func codespaceList(_ directory: URL) throws -> DelegatedProjects {
    let list = DelegatedProjects(directory: directory)
    try list.add(macName: "codespace://fluffy-space/workspaces/app")
    return list
  }

  private func calls(_ directory: URL) -> [String] {
    let log = directory.appendingPathComponent("calls")
    return ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
      .split(separator: "\n").map(String.init)
  }

  /// A `gh` that records what it was asked, answers the state, and never connects.
  private func withFakeGh(
    state: String, _ body: (URL, HostTunnelDial) async throws -> Void
  ) async throws {
    let directory = URL(
      fileURLWithPath: "/tmp/gct-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let gh = directory.path + "/gh"
    try LoopbackSSH.script(
      gh,
      """
      echo "$1 $2 $3" >> \(directory.path)/calls
      [ "$1" = api ] && { echo \(state); exit 0; }
      exit 1
      """)
    let location = try #require(
      RemoteProjectLocation.parse(projectPath: "codespace://fluffy-space/workspaces/app"))
    try await body(
      directory,
      HostTunnelDial(
        location: location, hubID: hubID, localSocket: directory.path + "/t/l.sock",
        daemonSocket: directory.path + "/mac.sock", gh: gh))
  }

  private actor Seen {
    private(set) var downs = 0

    init(_ tunnel: HostTunnel) {
      Task { [weak self] in
        for await state in tunnel.states {
          if case .down = state { await self?.sawDown() }
        }
      }
    }

    private func sawDown() { downs += 1 }
  }
}
