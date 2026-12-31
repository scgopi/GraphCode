import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// A host that is updated by itself, from its greeting over real ssh to what the app is told.
/// Only the setup script is a stand-in.
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: LoopbackSSH.isAvailable))
struct HostUpdateWholeTests: ProjectHubTesting {
  private struct Files: HostFiles {
    let version = "0.1.92"
    private static let archive = Data("archive".utf8)

    func contents(of name: String) async throws -> Data {
      name == "SHA256SUMS"
        ? Data("\(GraphcodeSHA256.hex(Self.archive))  graphcode-linux-arm64.tar.gz\n".utf8)
        : Self.archive
    }
  }

  private static let old = "0.1.91-0badc0de"

  private struct World {
    let mac: Mac
    let host: HostMachine
    let window: Window
    var starts: Int { host.steps.filter { $0 == "start" }.count }
    var updates: [HostStatus.Update?] {
      get async { await window.hosts.compactMap(\.first).map(\.update) }
    }

    var state: HostStatus.State? {
      get async { await window.hosts.last?.first?.state }
    }

    /// The Mac's daemon starts its part of this, also for a second time.
    @discardableResult
    func begin() async -> HandoverDirector {
      let made = Made()
      await mac.registry.connectHandover { report in
        let director = HandoverDirector(
          registry: mac.registry, supportDirectory: mac.rig.directory, files: Files(),
          runner: host, workspaces: HostWorkspaces(besides: mac.rig.directory, among: []),
          retry: .milliseconds(200), pause: { _ in }, isReleased: true,
          updateTiming: .init(
            settling: .milliseconds(50), look: .milliseconds(50), firstPause: .milliseconds(100)),
          nodTiming: .init(look: .milliseconds(100)),
          report: report)
        made.director = director
        return director
      }
      return made.director!
    }
  }

  private final class Made: @unchecked Sendable {
    var director: HandoverDirector?
  }

  private func withWorld(
    capabilities: [String] = ["relay.v1"], version: String? = "0.1.91",
    _ body: (World) async throws -> Void
  ) async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withMac { mac in
        let rig = mac.rig
        let host = HostMachine(rig) { try HostDaemon(rig, isServing: true) }
        host.put("healthy", Self.old)
        host.put("marked", "yes")
        let before = try HostDaemon(rig, capabilities: capabilities, software: version)
        host.runs(before)
        defer { host.daemon?.stop() }
        let window = await mac.window()
        await mac.registry.handle(
          .announce(capabilities: [
            ClientCapability.handoverV1.rawValue, ClientCapability.hostsV1.rawValue,
          ]), connectionID: window.id)
        try await body(World(mac: mac, host: host, window: window))
      }
    }
  }

  private func isUpdated(_ world: World) async -> Bool {
    await settles { world.host.healthy?.hasPrefix("0.1.92-") == true }
  }

  /// A function of its own: beside the closures of `#expect` in one test, Swift 6.4 gave this
  /// one the code of another.
  private func lookUntilChecked(_ world: World) async {
    _ = await settles {
      await world.mac.registry.followHosts()
      return world.host.steps.contains("check")
    }
  }

  @Test(arguments: [["relay.v1"], []])
  func aConnectedAndARefusedHostAreUpdatedAndTheAppSeesIt(capabilities: [String]) async throws {
    try await withWorld(capabilities: capabilities) { world in
      world.host.hold("start")
      let director = await world.begin()
      #expect(await settles { world.host.steps.contains("start") })
      #expect(await settles { await world.updates.last == .init(version: "0.1.92") })
      await #expect(throws: HandoverDirector.Refusal.self) {
        try await director.takeBack(world.mac.remote)
      }
      world.host.letOn()
      #expect(await isUpdated(world))
      #expect(await settles { await world.updates.last == .some(nil) })
      #expect(world.starts == 1)
    }
  }

  @Test func nodTurnedOnLaterReachesAHostThatIsConnected() async throws {
    try await withWorld(version: "0.1.92") { world in
      world.host.put("healthy", "0.1.92-0badc0de")
      await world.begin()
      #expect(await settles { await world.state == .connected })
      await world.mac.registry.followHosts()
      try await Task.sleep(for: .milliseconds(300))
      #expect(!world.host.steps.contains("check"))
      let host = DelegatedProjects.host(of: world.mac.rig.location)
      #expect(HostNodNotes.read(in: world.mac.rig.directory).hosts[host] == nil)
      let directory = world.mac.rig.directory
      let problem = { HostNodNotes.read(in: directory).hosts[host]?.problem }
      let isTold = await settles {
        await NodRuntimeLocator.$rampHere.withValue(true) {
          await world.mac.registry.followHosts()
        }
        return problem() != nil
      }
      let state = await world.state
      #expect(isTold, "\(String(describing: state)), steps \(world.host.steps)")
      #expect(
        problem()?.contains("SHA256SUMS-nod does not list") == true, "steps \(world.host.steps)")
      #expect(!world.host.steps.contains("start"))
    }
  }

  @Test func nodTurnedOffAndOnAgainWhileAHostGetsItStillReachesThatHost() async throws {
    let isOn = LockIsolated(true)
    let ramp: @Sendable () -> Bool = { isOn.value }
    try await NodRuntimeLocator.$switchHere.withValue(ramp) {
      try await withWorld(version: "0.1.92") { world in
        world.host.put("healthy", "0.1.92-0badc0de")
        world.host.hold("status")
        await world.begin()
        #expect(await settles { world.host.steps.contains("status") })
        // The host is asked before its link counts as connected.
        #expect(await settles { await world.state == .connected })
        let before = await world.window.hosts.count
        isOn.setValue(false)
        world.host.letOn()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!world.host.steps.contains("check"))
        isOn.setValue(true)
        await lookUntilChecked(world)
        #expect(world.host.steps.contains("check"), "steps \(world.host.steps)")
        let since = await world.window.hosts.dropFirst(before).compactMap(\.first).map(\.state)
        #expect(since.allSatisfy { $0 == .connected }, "a new connection would bring them too")
      }
    }
  }

  @Test func aVersionThatGoesBackIsShownAndNotTriedAgainExceptByHand() async throws {
    try await withWorld { world in
      world.host.refuse("start", "went-back")
      let first = await world.begin()
      #expect(
        await settles { await world.updates.last??.failure?.contains("did not start") == true })
      let director = await world.begin()
      await first.hostWentAway(DelegatedProjects.host(of: world.mac.rig.location))
      try await Task.sleep(for: .seconds(1))
      #expect(world.starts == 1)
      #expect(world.host.healthy == Self.old)
      try await director.updateHost(world.mac.remote)
      #expect(world.host.healthy?.hasPrefix("0.1.92-") == true)
      #expect(await settles { await world.updates.last == .some(nil) })
    }
  }

  @Test func itWaitsUntilAHandoverOnTheHostIsOver() async throws {
    try await withWorld { world in
      let records = HandoverRecords(directory: world.mac.rig.directory)
      let other = DelegatedProjects.host(of: world.mac.rig.location) + "/srv/other"
      let director = await world.begin()
      try records.save(HandoverRecord(direction: .toHost, macName: other))
      try await Task.sleep(for: .seconds(1))
      #expect(!world.host.steps.contains("start"))
      _ = director
      try records.remove(other)
      #expect(await isUpdated(world))
    }
  }

  /// The script of the daemon that died goes on, and has the lock.
  @Test func aNewDaemonStartsNothingBesideAnUpdateThatStillRuns() async throws {
    try await withWorld { world in
      world.host.refuse("receive", "busy", "busy")
      await world.begin()
      #expect(await settles { world.host.steps.filter { $0 == "receive" }.count == 2 })
      world.host.put("healthy", "0.1.92-0badc0de")
      try await Task.sleep(for: .seconds(1))
      #expect(world.starts == 0)
      #expect(world.host.steps.last == "status")
      #expect(await settles { await world.updates.last == .some(nil) })
    }
  }

  @Test func anotherMacsNewerVersionIsNeverReplaced() async throws {
    try await withWorld { world in
      world.host.hold("start")
      await world.begin()
      #expect(await settles { world.host.steps.contains("start") })
      world.host.put("healthy", "0.1.93-0badc0de")
      world.host.letOn()
      #expect(await settles { world.host.steps.last == "status" })
      try await Task.sleep(for: .seconds(1))
      #expect(world.host.healthy == "0.1.93-0badc0de")
      #expect(world.starts == 1)
    }
  }

  @Test func aHostThatWasThereBeforeTheServiceIsUpdatedToo() async throws {
    try await withWorld { world in
      #expect(await settles { await world.state == .connected })
      await world.begin()
      #expect(await isUpdated(world))
    }
  }

  @Test func aHostThatWentAwayIsNotTried() async throws {
    try await withWorld { world in
      let settings = world.mac.rig.directory.appendingPathComponent("settings.json")
      GraphcodeSettingsStore.save(.init(keepsLinuxHostsUpToDate: false), to: settings)
      #expect(await settles { await world.state == .connected })
      await world.begin()
      world.host.daemon?.stop()
      #expect(
        await settles {
          guard case .away = await world.state else { return false }
          return true
        })
      GraphcodeSettingsStore.save(.init(keepsLinuxHostsUpToDate: true), to: settings)
      try await Task.sleep(for: .seconds(1))
      #expect(world.host.steps.isEmpty)
    }
  }

  @Test func aLostConnectionIsTriedAgain() async throws {
    try await withWorld { world in
      world.host.setOffline(true)
      await world.begin()
      try await Task.sleep(for: .milliseconds(500))
      #expect(world.host.healthy == Self.old)
      world.host.setOffline(false)
      #expect(await isUpdated(world))
      #expect(await world.updates.compactMap(\.?.failure).isEmpty)
    }
  }
}
