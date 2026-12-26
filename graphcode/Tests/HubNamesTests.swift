import Foundation
import Testing

@testable import GraphcodeKit

/// What a host makes of the names the Mac gives its projects.
@Suite
struct HubNamesTests {
  private static let pair = ProjectNames.Pair(
    macName: "ssh://me@box.example/srv/link", hostName: "/srv/app")

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-hub-names-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
  }

  @Test
  func aPairKeepsItsSpellingOnTheWireAndOnDisk() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let command = DaemonCommand.nameProjects([
      .init(macName: "ssh://box.example/srv/app", hostName: "/srv/app")
    ])
    #expect(
      String(decoding: try encoder.encode(command), as: UTF8.self)
        == #"{"nameProjects":{"_0":[{"hostName":"/srv/app","macName":"ssh://box.example/srv/app"}]}}"#
    )
  }

  @Test
  func theMacsNameLeadsToTheProjectAlsoAfterARestart() throws {
    try withDirectory { directory in
      var names = HubNames(directory: directory)
      try names.replace(with: [Self.pair])

      for known in [names, HubNames(directory: directory)] {
        let translated = try known.translate(.openProject(path: "ssh://me@box.example/srv/link/"))
        #expect(translated == .openProject(path: "/srv/app"))
      }
    }
  }

  @Test
  func whatIsNotHereKeepsItsName() throws {
    try withDirectory { directory in
      var names = HubNames(directory: directory)
      try names.replace(with: [Self.pair])

      for path in ["ssh://me@box.example/srv/other", "/srv/app", "graphcode://global"] {
        let command = DaemonCommand.openProject(path: path)
        let translated = try names.translate(command)
        #expect(translated == command)
      }
    }
  }

  @Test(arguments: ["/", "relative", "/srv/../etc", "/srv/a\nb"])
  func oneBadNameRefusesThemAllAndKeepsTheLastGoodOnes(hostName: String) throws {
    try withDirectory { directory in
      var names = HubNames(directory: directory)
      try names.replace(with: [Self.pair])
      let bad = ProjectNames.Pair(macName: "ssh://box.example/srv/bad", hostName: hostName)

      #expect(throws: (any Error).self) { try names.replace(with: [Self.pair, bad]) }

      #expect(HubNames(directory: directory).names.pairs == [Self.pair])
    }
  }

  @Test
  func aProjectTakenBackIsNoLongerHere() throws {
    try withDirectory { directory in
      var names = HubNames(directory: directory)
      try names.replace(with: [Self.pair])
      try names.replace(with: [])

      let command = DaemonCommand.openProject(path: Self.pair.macName)
      let translated = try names.translate(command)
      #expect(translated == command)
    }
  }
}

/// The same over real ssh, from the Mac's list to a loop on the host.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HubNamesLinkTests: HostLinkTesting {
  private func names(_ rig: LoopbackSSH) -> [ProjectNames.Pair] {
    HubNames(directory: hostDirectory(rig)).names.pairs
  }

  private func hostDirectory(_ rig: LoopbackSSH) -> URL {
    URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
  }

  @Test
  func aLoopOnTheHostReachesItsProjectByTheMacsName() async throws {
    try await withLink { rig, link, seen in
      try Data().write(to: RemoteDaemons.hostMark(in: hostDirectory(rig)))
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      let mac = rig.location.projectPath
      try #require(
        await settles { names(rig) == [.init(macName: mac, hostName: rig.projectOnHost)] })

      let made = UUID()
      try await daemon.applyLocally(draft(made), in: mac)

      #expect(await settles { await seen.nodes(mac).contains(made) })
    }
  }

  @Test
  func aDaemonThatIsNoHostTakesNoNames() async throws {
    try await withLink { rig, link, _ in
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      await #expect(throws: HostLink.LinkError.self) { try await link.send(.nameProjects([])) }
      let files = try FileManager.default.contentsOfDirectory(atPath: hostDirectory(rig).path)
      #expect(!files.contains("hub-names.json"))
    }
  }
}
