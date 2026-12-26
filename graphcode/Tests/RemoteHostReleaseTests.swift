import Foundation
import Testing

@testable import GraphcodeKit

/// Issue #1017: a remote host stayed bound to the first workspace that used it, because
/// removing its project left the forwarder running and the liveness sweep would have
/// restarted it anyway.
@Suite
struct RemoteHostReleaseTests {
  private static let first = "ssh://dev@build-box:22/srv/first"
  private static let second = "ssh://dev@build-box:22/srv/second"

  @Test
  func removingTheLastProjectOnAHostReleasesIt() async {
    let hosts = HostLog()
    let (registry, connection) = await makeRegistry(hosts)
    await registry.handle(.openProject(path: Self.first), connectionID: connection)
    await registry.handle(.openProject(path: Self.second), connectionID: connection)

    await registry.handle(.forgetProject(path: Self.first), connectionID: connection)
    #expect(await hosts.released.isEmpty)

    await registry.handle(.forgetProject(path: Self.second), connectionID: connection)
    #expect(await hosts.released == ["dev@build-box:22"])
  }

  @Test
  func deletingAProjectsLoopsReleasesItsHost() async {
    let hosts = HostLog()
    let (registry, connection) = await makeRegistry(hosts)
    await registry.handle(.openProject(path: Self.first), connectionID: connection)

    await registry.handle(.deleteProjectGraph(path: Self.first), connectionID: connection)

    #expect(await hosts.released == ["dev@build-box:22"])
  }

  @Test
  func closingAProjectKeepsItsHost() async {
    let hosts = HostLog()
    let (registry, connection) = await makeRegistry(hosts)
    await registry.handle(.openProject(path: Self.first), connectionID: connection)

    await registry.handle(.closeProject(path: Self.first), connectionID: connection)

    #expect(await hosts.released.isEmpty)
  }

  @Test
  func theSweepLeavesARemovedProjectAloneUntilItIsOpenedAgain() async throws {
    let hosts = HostLog()
    let ensured = EnsureCount()
    let (registry, connection) = await makeRegistry(hosts, ensured: ensured)
    await registry.handle(.openProject(path: Self.first), connectionID: connection)
    let created = await registry.apply(
      .graphCommand(
        projectPath: Self.first,
        command: .createNode(
          NodeDraft(title: "Nightly", loopType: .timeBased, triggerPrompt: "Work"))),
      connectionID: connection)
    try #require(created?.error == nil)
    let beforeSweep = ensured.value
    await registry.sweepRemoteSessions()
    #expect(ensured.value == beforeSweep + 1)

    await registry.handle(.forgetProject(path: Self.first), connectionID: connection)
    let afterRemoval = ensured.value
    await registry.sweepRemoteSessions()
    #expect(ensured.value == afterRemoval)

    await registry.handle(.openProject(path: Self.first), connectionID: connection)
    #expect(ensured.value == afterRemoval + 1)
    #expect(await hosts.admitted == ["dev@build-box:22", "dev@build-box:22"])
  }

  #if !os(Windows)
    @Test
    func aReleasedForwarderStopsItsSSHAndStaysStopped() async throws {
      let marker = "sleep 33\(Int.random(in: 1000...9999))"
      let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
      let forwarder = try RemoteSocketForwarder(logHome: throwawayHome(home)) { _ in
        RemoteSocketForwarder.sshForwardScript(
          claim: "printf 'free:/remote'", check: "printf ino:5", forward: marker,
          host: "build-box")
      }
      let location = try #require(RemoteProjectLocation.parse(projectPath: Self.first))

      await forwarder.ensureForwarding(to: location)
      #expect(try await settles(marker, running: true))

      await forwarder.release(location)
      #expect(try await settles(marker, running: false))

      // An ensure that was already in flight when the project was removed.
      await forwarder.ensureForwarding(to: location)
      try await Task.sleep(for: .seconds(3))
      #expect(try !isRunning(marker))

      await forwarder.admit(location)
      await forwarder.ensureForwarding(to: location)
      #expect(try await settles(marker, running: true))
      await forwarder.release(location)
      #expect(try await settles(marker, running: false))
    }

    private func settles(_ marker: String, running: Bool) async throws -> Bool {
      for _ in 0..<40 {
        if try isRunning(marker) == running { return true }
        try await Task.sleep(for: .milliseconds(250))
      }
      return false
    }

    /// Whether the stand-in `ssh` itself runs — anchored, since the supervising shell's own
    /// command line contains the marker too.
    private func isRunning(_ marker: String) throws -> Bool {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
      process.arguments = ["-f", "^\(marker)$"]
      process.standardOutput = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus == 0
    }
  #endif

  private func makeRegistry(
    _ hosts: HostLog, ensured: EnsureCount = EnsureCount()
  ) async -> (ProjectRegistry, UUID) {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    let registry = ProjectRegistry(
      persistenceDirectory: directory,
      ensureSession: { _, _ in ensured.increment() },
      restoreRebootedSessions: nil, terminateSession: nil, readPresence: nil,
      persistsSynchronously: true,
      enumerateQuickChatSessions: { [] },
      releaseRemoteHost: { await hosts.release($0) },
      admitRemoteHost: { await hosts.admit($0) })
    let connection = SilentConnection()
    await registry.addConnection(id: connection.id, connection: connection)
    // Asking for the open set is what marks a client as the app, which alone may add a
    // remote project.
    await registry.handle(.restoreOpenProjects, connectionID: connection.id)
    return (registry, connection.id)
  }
}

private actor HostLog {
  private(set) var released: [String] = []
  private(set) var admitted: [String] = []
  func release(_ location: RemoteProjectLocation) { released.append(location.authority) }
  func admit(_ location: RemoteProjectLocation) { admitted.append(location.authority) }
}

private final class EnsureCount: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}

/// A client that accepts every event and sends nothing.
private struct SilentConnection: DaemonConnection {
  let id = UUID()
  let endpoint = DaemonEndpoint.unixSocket(URL(fileURLWithPath: "/dev/null"))
  func receiveFrame() async throws -> Data { Data() }
  func sendFrame(_ data: Data) async throws {}
  func close() async throws {}
}
