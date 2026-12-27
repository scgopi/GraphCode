import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

/// The tunnel over real ssh, sshd and sockets on this Mac.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostTunnelTests: HostTunnelTesting {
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

  /// The ramp decides what may be handed over, not whether what was is still served.
  @Test(arguments: [true, false])
  func theListAndNotTheRampDecidesWhoIsDialed(ramp: Bool) async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await RemoteDaemons.$rampOverride.withValue(ramp) { await tunnel.start() }
      #expect(await settles { await isUp(tunnel) })
      await tunnel.stop()
      let dials = rig.sessions.count

      try rig.list.remove(macName: rig.location.projectPath)
      await RemoteDaemons.$rampOverride.withValue(ramp) { await tunnel.start() }
      try await Task.sleep(for: .seconds(1))
      #expect(rig.sessions.count == dials)
      #expect(await tunnel.state == .idle)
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
      try await Task.sleep(for: .seconds(1))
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
      let forwarder = try RemoteSocketForwarder(
        logHome: throwawayHome(rig.directory),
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
      let tunnel = HostTunnel(
        dial: rig.dial(hubID: hubID, ssh: try rig.impatientSSH()), list: rig.list,
        timing: Self.quick)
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

      await tunnel.replaceIfHung()

      #expect(kill(frozen, 0) != 0)
      try #require(await settles { await isUp(tunnel) })
      #expect(GreetingListener.greeting(at: rig.localSocket) == "host")
      await tunnel.stop()
    }
  }

  /// The host's daemon hangs or is gone, but others there still use `hub.sock`.
  @Test
  func aConnectionThatStillAnswersIsKept() async throws {
    try await withRig { rig in
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      try #require(await settles { await isUp(tunnel) })
      let client = rig.clients()
      for _ in 0..<3 { await tunnel.replaceIfHung() }
      #expect(rig.clients() == client)
      #expect(rig.sessions.count == 2)
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")
      await tunnel.stop()
      #expect(await settles { LoopbackSSH.inode(rig.hubSocket) == nil })
    }
  }

  @Test
  func anotherMacsSocketIsLeftAlone() async throws {
    try await withRig { rig in
      let other = try GreetingListener(path: rig.hubSocket, greeting: "other")
      defer { other.stop() }
      let owner = UUID()
      try "\(owner.uuidString) \(LoopbackSSH.inode(rig.hubSocket) ?? 0)\n".write(
        toFile: rig.home + "/.graphcode/hub.owner", atomically: true, encoding: .utf8)
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .hubTaken(by: owner)) })
      await tunnel.stop()
      #expect(GreetingListener.greeting(at: rig.hubSocket) == "other")
    }
  }

  @Test
  func onlyASocketThisMacMadeIsCleared() async throws {
    try await withRig { rig in
      try GreetingListener.leaveDeadSocket(at: rig.hubSocket)
      let owner = rig.home + "/.graphcode/hub.owner"
      // A record about an earlier socket names nobody for this one.
      try "\(UUID().uuidString) 1\n".write(toFile: owner, atomically: true, encoding: .utf8)
      let tunnel = HostTunnel(dial: rig.dial(hubID: hubID), list: rig.list, timing: Self.quick)
      await start(tunnel)
      #expect(await settles { await isDown(tunnel, .hubTaken(by: nil)) })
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

  // MARK: - Support

  private func withRig(_ body: (LoopbackSSH) async throws -> Void) async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let host = try GreetingListener(path: rig.hostSocket, greeting: "host")
    defer { host.stop() }
    let mac = try GreetingListener(path: rig.macSocket, greeting: "mac")
    defer { mac.stop() }
    try await body(rig)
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
