import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

/// The link over real ssh to a real v2 daemon session on this Mac.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostLinkTests: HostLinkTesting {
  @Test
  func theHostsProjectAppearsUnderTheMacsName() async throws {
    try await withLink { rig, link, seen in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      let mac = rig.location.projectPath
      #expect(await settles { await seen.graph(mac) != nil })
      #expect(try rig.list.load().first?.hostName == rig.projectOnHost)

      let node = UUID()
      _ = try await link.send(create(node, in: mac))

      #expect(await settles { await seen.nodes(mac).contains(node) })
      #expect(await seen.paths == [mac])
    }
  }

  @Test
  func aCutLinkGoesOfflineAndComesBackWithTheWholeGraph() async throws {
    try await withLink { rig, link, seen in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })

      kill(try #require(rig.sessions.last), SIGKILL)
      #expect(await settles { await seen.offline == 1 })
      let missed = UUID()
      try await daemon.applyLocally(draft(missed), in: rig.projectOnHost)

      #expect(await settles { await link.state == .connected })
      #expect(await settles { await seen.nodes(rig.location.projectPath).contains(missed) })
    }
  }

  @Test
  func theHostsDaemonMayRestartWithoutANewTunnel() async throws {
    try await withLink { rig, link, _ in
      await start(link)
      #expect(await settles { await isOffline(link, "is not running") })
      let first = try HostDaemon(rig)
      #expect(await settles { await link.state == .connected })
      let dials = rig.sessions.count

      first.stop()
      #expect(await settles { await isOffline(link, "") })
      await #expect(throws: HostLink.LinkError.self) {
        try await link.send(.projectSnapshot(path: rig.location.projectPath, token: UUID()))
      }
      let second = try HostDaemon(rig)
      defer { second.stop() }

      #expect(await settles { await link.state == .connected })
      #expect(rig.sessions.count == dials)
    }
  }

  /// Checked on each connection: the host can be downgraded between two of them.
  @Test
  func nothingIsRelayedToADaemonThatDoesNotListIt() async throws {
    try await withLink { rig, link, _ in
      let able = try HostDaemon(rig)
      await start(link)
      try #require(await settles { await link.state == .connected })
      able.stop()
      let unable = try HostDaemon(rig, capabilities: nil)
      #expect(await settles { await isRefused(link, "cannot carry messages") })

      let relayed = DaemonCommand.relayedCommand(
        RelayedCommand(
          origin: "mac", projectPath: rig.location.projectPath, command: .refreshUsage))
      await #expect(throws: HostLink.LinkError.self) { try await link.send(relayed) }
      #expect(unable.commands == 0)

      unable.stop()
      let again = try HostDaemon(rig, capabilities: ["something.v9", "relay.v1"])
      defer { again.stop() }
      #expect(await settles { await link.state == .connected })
    }
  }

  @Test
  func aDaemonThatSpeaksOnlyV1IsRefused() async throws {
    try await withLink { rig, link, _ in
      let reply = try JSONEncoder().encode(DaemonEvent.errorOccurred("unknown command"))
      let old = try ScriptedDaemon(rig) { _, _ in [reply] }
      defer { old.stop() }
      await start(link)
      #expect(await settles { await isRefused(link, "too old") })
    }
  }

  /// It answers the hello and nothing after it.
  @Test
  func aDaemonThatStopsAnsweringIsNeverCalledConnected() async throws {
    try await withLink { rig, link, seen in
      let hello = try JSONEncoder().encode(
        DaemonWireEnvelope.helloResponse(selectedVersion: 2, capabilities: ["relay.v1"]))
      let hung = try ScriptedDaemon(rig) { index, _ in index == 0 ? [hello] : [] }
      defer { hung.stop() }
      await start(link)
      #expect(await settles { await isOffline(link, "did not answer in time") })
      #expect(await seen.connected == 0)
      // Loops there whose projects the Mac still owns go on using the same tunnel.
      let dials = rig.sessions.count
      let mac = try GreetingListener(path: rig.macSocket, greeting: "mac")
      defer { mac.stop() }
      for _ in 0..<3 {
        try await Task.sleep(for: .seconds(2))
        #expect(GreetingListener.greeting(at: rig.hubSocket) == "mac")
      }
      #expect(rig.sessions.count == dials)
    }
  }

  @Test
  func aBroadcastBeforeTheHelloIsReadPast() async throws {
    try await withLink { rig, link, _ in
      let early = try JSONEncoder().encode(
        DaemonWireEnvelope.event(sequence: 1, event: .quickChatsListed([])))
      let hello = try JSONEncoder().encode(
        DaemonWireEnvelope.helloResponse(selectedVersion: 2, capabilities: nil))
      let daemon = try ScriptedDaemon(rig) { index, _ in index == 0 ? [early, early, hello] : [] }
      defer { daemon.stop() }
      await start(link)
      #expect(await settles { await isRefused(link, "cannot carry messages") })
    }
  }

  @Test
  func aDaemonThatNeverSaysHelloIsGivenUp() async throws {
    try await withLink { rig, link, _ in
      let early = try JSONEncoder().encode(
        DaemonWireEnvelope.event(sequence: 1, event: .quickChatsListed([])))
      let daemon = try ScriptedDaemon(rig) { _, _ in Array(repeating: early, count: 500) }
      defer { daemon.stop() }
      await start(link)
      #expect(await settles { await isOffline(link, "is not running") })
    }
  }

  /// Its graph outgrows one message while connected. The other project must not notice.
  @Test
  func aGraphOverTheLimitIsThatProjectsProblemAlone() async throws {
    try await withLink { rig, link, seen in
      let large = "ssh://\(rig.location.host)\(rig.home)/large"
      try FileManager.default.createDirectory(
        atPath: rig.home + "/large", withIntermediateDirectories: true)
      try rig.list.add(macName: large)
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      #expect(await settles { await seen.graph(large) != nil })

      for _ in 0..<3 {
        let big = NodeDraft(
          title: "Big", loopType: .turnBased,
          firstInstruction: String(repeating: "x", count: 500_000))
        try await daemon.applyLocally(.createNode(big), in: "\(rig.home)/large")
      }

      #expect(await settles { await seen.refusedProjects == [large] })
      #expect(await link.state == .connected)
      #expect(await seen.offline == 0)
      let node = UUID()
      _ = try await link.send(create(node, in: rig.location.projectPath))
      #expect(await settles { await seen.nodes(rig.location.projectPath).contains(node) })
    }
  }

  @Test
  func anSSHThatHangsMidwayIsNoticedAndReplaced() async throws {
    try await withLink { rig, link, seen in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      let frozen = try #require(rig.clients().first)
      kill(frozen, SIGSTOP)

      let command = create(UUID(), in: rig.location.projectPath)
      await #expect {
        try await link.send(command, limit: .seconds(1))
      } throws: {
        if case HostLink.LinkError.timedOut = $0 { return true }
        return false
      }

      #expect(await settles { await seen.offline == 1 })
      #expect(await settles { await link.state == .connected })
      #expect(kill(frozen, 0) != 0)
    }
  }

  /// The tunnel still looks up, so nothing else would ever replace it.
  @Test
  func anSSHThatHangsBeforeTheHelloIsReplaced() async throws {
    try await withLink { rig, link, _ in
      await start(link)
      try #require(await settles { await isOffline(link, "is not running") })
      let frozen = try #require(rig.clients().first)
      kill(frozen, SIGSTOP)
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }

      #expect(await settles { await link.state == .connected })
      #expect(kill(frozen, 0) != 0)
    }
  }

  @Test
  func oneProjectTheHostWillNotOpenDoesNotCostTheOthers() async throws {
    try await withLink { rig, link, seen in
      let inside = rig.location.projectPath + "/inside"
      try FileManager.default.createDirectory(
        atPath: rig.projectOnHost + "/inside", withIntermediateDirectories: true)
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })

      try rig.list.add(macName: inside)
      await link.openNewProjects()

      #expect(await settles { await seen.refusedProjects == [inside] })
      #expect(await seen.graph(inside) == nil)
      #expect(await link.state == .connected)
      _ = try await link.send(create(UUID(), in: rig.location.projectPath))
    }
  }

  @Test
  func aProjectOfAnotherMachineIsNotSentHere() async throws {
    try await withLink { rig, link, _ in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      // The announcement, one open, and the names, which go out just after `.connected`.
      try #require(await settles { daemon.commands == 3 })
      let before = daemon.commands
      await #expect(throws: ProjectNames.TranslationError.notDelegated("/Users/someone/repo")) {
        try await link.send(.deleteProjectGraph(path: "/Users/someone/repo"))
      }
      #expect(daemon.commands == before)
    }
  }

  @Test(arguments: [true, false])
  func theListAndNotTheRampDecidesWhoIsLinked(ramp: Bool) async throws {
    try await withLink { rig, link, seen in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      try rig.list.remove(macName: rig.location.projectPath)
      await RemoteDaemons.$rampOverride.withValue(ramp) { await link.start() }
      try await Task.sleep(for: .seconds(1))
      #expect(rig.sessions.isEmpty)
      #expect(await !seen.hasUpdates)

      try rig.list.add(macName: rig.location.projectPath)
      await RemoteDaemons.$rampOverride.withValue(ramp) { await link.start() }
      #expect(await settles { await link.state == .connected })
    }
  }

  @Test
  func aHostAnotherMacHoldsIsExplained() async throws {
    try await withLink { rig, link, _ in
      let other = try GreetingListener(path: rig.hubSocket, greeting: "other")
      defer { other.stop() }
      await start(link)
      #expect(
        await settles { await isOffline(link, "another Mac, or another graphcode workspace") })
    }
  }
}
