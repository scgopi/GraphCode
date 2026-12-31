import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

/// The Mac's registry with a project handed over to a host reached over real ssh.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct ProjectHubTests: ProjectHubTesting {
  private let waiting = LoopNode(title: "Kept", loopType: .turnBased, checkDescription: "?")
  private let unattended = LoopNode(title: "Runs", loopType: .goalBased, state: .running)

  @Test
  func aWindowShowsWhatTheHostHasAndTheMacStartsNothing() async throws {
    try await withMac(kept: unattended) { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)

      #expect(await settles { await window.nodes(mac.remote) == [made] })

      #expect(mac.launches.value == 0)
      let kept = ProjectPersistence(baseDirectory: mac.rig.directory).loadGraph(path: mac.remote)
      #expect(kept?.nodes.map(\.id) == [unattended.id])
    }
  }

  @Test
  func aHostThatIsDownShowsTheLastGraphAndHoldsNothingUp() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)
      #expect(await window.nodes(mac.remote) == [waiting.id])

      let folder = mac.rig.directory.appendingPathComponent("local", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let local = ProjectRegistry.canonicalize(folder.path)
      let started = ContinuousClock.now
      _ = await mac.open(local, window)
      let made = UUID()
      let answer = await mac.registry.apply(create(made, in: local), connectionID: window.id)
      #expect(answer?.succeeded == true)
      #expect(await window.nodes(local) == [made])
      #expect(ContinuousClock.now - started < .seconds(2))
    }
  }

  @Test
  func aProjectHandedOverWhileOpenGivesUpItsStore() async throws {
    try await withMac(handedOver: false, kept: waiting) { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      #expect(await window.nodes(mac.remote) == [waiting.id])

      try mac.rig.list.add(macName: mac.remote)
      await mac.registry.followHosts()

      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)
      #expect(await settles { await window.nodes(mac.remote) == [made] })
      let next = UUID()
      _ = await mac.registry.apply(create(next, in: mac.remote), connectionID: window.id)
      #expect(await settles { await window.nodes(mac.remote) == [made, next] })
      let kept = ProjectPersistence(baseDirectory: mac.rig.directory).loadGraph(path: mac.remote)
      #expect(kept?.nodes.map(\.id) == [waiting.id])
    }
  }

  private enum Runs: CaseIterable { case mac, host, nobodyCanTell }

  /// The store is still open when the list names the host, so nothing has settled it.
  @Test(arguments: Runs.allCases)
  private func aFailedSaveIsWrittenOnlyWhileTheMacRunsTheProject(_ runs: Runs) async throws {
    try await withMac(handedOver: false, kept: waiting) { mac in
      let window = await mac.window(restoring: true)
      #expect(await window.nodes(mac.remote) == [waiting.id])
      let projects = mac.rig.directory.appendingPathComponent("projects").path
      let files = FileManager.default
      try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: projects)
      defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: projects) }
      let made = UUID()
      _ = await mac.registry.apply(create(made, in: mac.remote), connectionID: window.id)
      #expect(await window.nodes(mac.remote) == [waiting.id, made])
      mac.registry.flushPersistence()
      let persistence = ProjectPersistence(baseDirectory: mac.rig.directory)
      func inFile() -> [UUID]? { persistence.loadGraph(path: mac.remote)?.nodes.map(\.id) }
      #expect(inFile() == [waiting.id], "the save did not fail")

      switch runs {
      case .mac: break
      case .host: try mac.rig.list.add(macName: mac.remote)
      case .nobodyCanTell: try Data("{".utf8).write(to: mac.rig.list.fileURL)
      }
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: projects)
      mac.registry.flushPersistence()
      #expect(inFile() == (runs == .mac ? [waiting.id, made] : [waiting.id]))

      try? files.removeItem(at: mac.rig.list.fileURL)
      mac.registry.flushPersistence()
      #expect(inFile() == (runs == .host ? [waiting.id] : [waiting.id, made]))
    }
  }

  @Test
  func aWindowIsToldHowTheHostIsAndWhatWaitsForIt() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await withMac(kept: waiting) { mac in
        let window = await mac.window(restoring: true)
        await mac.registry.handle(
          .announce(capabilities: [ClientCapability.hostsV1.rawValue]), connectionID: window.id)
        func last() async -> HostStatus? { await window.hosts.last?.first }

        #expect(
          await settles {
            if case .away = await last()?.state { return true } else { return false }
          })
        let away = try #require(await last())
        #expect(away.host == DelegatedProjects.host(of: mac.rig.location))
        #expect(away.project(mac.remote)?.asOf != nil)
        #expect(away.version == nil)

        await mac.registry.handle(
          .graphCommand(
            projectPath: mac.remote, command: .mailroomPost(text: "later", topic: nil, from: nil)),
          connectionID: window.id)
        #expect(await settles { await last()?.waitingMessages == 1 })

        let daemon = try HostDaemon(mac.rig, isServing: true)
        #expect(
          await settles {
            let now = await last()
            return now?.state == .connected && now?.waitingMessages == 0
              && now?.isLive(mac.remote) == true && now?.project(mac.remote)?.asOf == nil
          })
        #expect(await last()?.version == DaemonIdentity.version)
        let stopped = Date()
        daemon.stop()
        #expect(
          await settles {
            guard let asOf = await last()?.project(mac.remote)?.asOf else { return false }
            return asOf > stopped - 30
          })

        try mac.rig.list.remove(macName: mac.remote)
        await mac.registry.followHosts()
        #expect(await settles { await window.hosts.last == [] })
      }
    }
  }

  @Test
  func aWindowThatIsThereBeforeTheListWasReadIsNotToldThatThereAreNoHosts() async throws {
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await withMac(kept: waiting) { mac in
        let window = await mac.window(restoring: false)
        await mac.registry.handle(
          .announce(capabilities: [ClientCapability.hostsV1.rawValue]), connectionID: window.id)
        #expect(await settles { await !window.hosts.isEmpty })
        let first = try #require(await window.hosts.first)
        #expect(first.contains { $0.project(mac.remote) != nil })
      }
    }
  }

  /// During a handover, and after the last project went back, loops on the host still reach
  /// the Mac's projects.
  @Test
  func aHostStaysConnectedWhileNoProjectIsItsOwn() async throws {
    try await withMac(handedOver: false, kept: waiting) { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let location = mac.rig.location
      let isUp = { FileManager.default.fileExists(atPath: mac.rig.hubSocket) }
      let window = await mac.window(restoring: true)

      try mac.rig.list.setStaysConnected(true, location)
      await mac.registry.followHosts()
      #expect(await settles(isUp))
      #expect(await window.nodes(mac.remote) == [waiting.id])
      let client = mac.rig.clients()
      #expect(client.count == 1)

      try mac.rig.list.add(macName: mac.remote)
      await mac.registry.followHosts()
      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)
      #expect(await settles { await window.nodes(mac.remote) == [made] })

      try mac.rig.list.remove(macName: mac.remote)
      await mac.registry.followHosts()
      try await Task.sleep(for: .seconds(3))
      #expect(mac.rig.clients() == client)
      #expect(isUp())
      #expect(await settles { await window.nodes(mac.remote) == [waiting.id] })

      try mac.rig.list.setStaysConnected(false, location)
      await mac.registry.followHosts()
      #expect(await settles { mac.rig.clients().isEmpty && !isUp() })
    }
  }

  @Test
  func aProjectTakenOffTheListIsTheMacsAgainWithoutARestart() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)

      try mac.rig.list.remove(macName: mac.remote)
      await mac.registry.followHosts()

      let made = UUID()
      #expect(
        await settles {
          await mac.registry.apply(create(made, in: mac.remote), connectionID: window.id)?
            .succeeded == true
        })
      #expect(await settles { await window.nodes(mac.remote) == [waiting.id, made] })
      #expect(await settles { mac.rig.clients().isEmpty })
    }
  }

  @Test
  func aListNobodyCanReadOpensNoRemoteProject() async throws {
    try await withMac(kept: unattended) { mac in
      try Data("{".utf8).write(to: mac.rig.list.fileURL)
      let window = await mac.window(restoring: true)

      #expect(await window.nodes(mac.remote).isEmpty)
      #expect(await window.errors.count == 1)
      #expect(await mac.open(mac.remote, window)?.error?.contains("remote-delegated.json") == true)
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func deletingLoopsOfAHostThatIsAwayIsRefusedAndClosingTheProjectKeepsIt() async throws {
    try await withMac(kept: waiting) { mac in
      let window = await mac.window(restoring: true)

      let deleted = await mac.registry.apply(
        .deleteProjectGraph(path: mac.remote), connectionID: window.id)
      #expect(deleted?.error?.hasPrefix("not done, ") == true)
      let persistence = ProjectPersistence(baseDirectory: mac.rig.directory)
      #expect(persistence.loadOpenProjects() == [mac.remote])
      #expect(persistence.loadGraph(path: mac.remote) != nil)

      _ = await mac.registry.apply(.closeProject(path: mac.remote), connectionID: window.id)
      #expect(persistence.loadOpenProjects().isEmpty)
      let listed = try mac.rig.list.load()
      #expect(listed.map(\.macName) == [mac.remote])
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func afterARestartTheHostsLastGraphIsShown() async throws {
    try await withMac(kept: waiting) { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      let window = await mac.window(restoring: true)
      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac.rig.projectOnHost)
      try #require(await settles { await window.nodes(mac.remote) == [made] })
      daemon.stop()
      mac.registry.flushPersistence()

      #expect(
        HostedGraphs(directory: mac.rig.directory).load(mac.remote)?.nodes.map(\.id) == [made])
    }
  }

  @Test
  func nothingHandedOverLeavesNoFileBehind() async throws {
    try await withMac(handedOver: false) { mac in
      try FileManager.default.removeItem(at: mac.rig.list.fileURL)
      let window = await mac.window(restoring: true)
      _ = await mac.open(mac.remote, window)
      await mac.registry.recoverSessions()
      mac.registry.flushPersistence()

      let files = try FileManager.default.contentsOfDirectory(atPath: mac.rig.directory.path)
      #expect(!files.contains("hosted"))
      #expect(!files.contains("hub-id"))
      #expect(!files.contains(DelegatedProjects.fileName))
    }
  }
}
