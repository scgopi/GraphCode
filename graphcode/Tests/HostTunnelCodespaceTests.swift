import Foundation
import Testing

@testable import GraphcodeKit

/// The tunnel's codespace dials against a fake `gh`, and what it accepts from a host.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct HostTunnelCodespaceTests: HostTunnelTesting {
  private let hubID = UUID()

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
    #expect(HostTunnelDial.preparation(from: "taken") == .taken(by: nil))
    let id = UUID()
    #expect(HostTunnelDial.preparation(from: "taken:\(id)") == .taken(by: id))
    #expect(HostTunnelDial.preparation(from: "taken:") == .taken(by: nil))
    #expect(HostTunnelDial.preparation(from: "taken:$(id) someone") == .taken(by: nil))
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
}
