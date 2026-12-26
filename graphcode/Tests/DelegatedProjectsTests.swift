import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct DelegatedProjectsTests {
  private static let mac = "ssh://dev@build-box:22/srv/link"
  private static let codespace = "codespace://build-box/workspaces/app"
  private let directory: URL
  private let list: DelegatedProjects

  init() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    list = DelegatedProjects(directory: directory)
  }

  @Test
  func noFileMeansNothingIsDelegatedAndReadingCreatesNone() throws {
    #expect(try list.load().isEmpty)
    #expect(!list.hostOwnsSocket(try location(Self.mac)))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test
  func theHostsNameIsStoredBesideTheMacsAndSurvivesAReload() throws {
    try list.add(macName: Self.mac + "/")
    #expect(try list.load() == [DelegatedProject(macName: Self.mac)])
    #expect(try list.names(onHost: "ssh://dev@build-box:22") == ProjectNames([]))

    try list.recordHostName("/data/real", forMacName: Self.mac)

    let reloaded = DelegatedProjects(directory: directory)
    #expect(try reloaded.load() == [DelegatedProject(macName: Self.mac, hostName: "/data/real")])
    #expect(
      try reloaded.names(onHost: "ssh://dev@build-box:22").hostName(forMacName: Self.mac)
        == "/data/real")
  }

  @Test
  func aCodespaceAndAHostOfTheSameNameAreDifferentMachines() throws {
    try list.add(macName: Self.codespace)
    #expect(list.hostOwnsSocket(try location("codespace://build-box/workspaces/other")))
    #expect(!list.hostOwnsSocket(try location("ssh://build-box/workspaces/app")))
  }

  @Test
  func aHostOwnsItsSocketUntilItsLastProjectIsRemoved() throws {
    try list.add(macName: Self.mac)
    try list.add(macName: "ssh://dev@build-box:22/srv/second")
    try list.remove(macName: Self.mac)
    #expect(list.hostOwnsSocket(try location(Self.mac)))
    try list.remove(macName: "ssh://dev@build-box:22/srv/second")
    #expect(!list.hostOwnsSocket(try location(Self.mac)))
  }

  @Test
  func aHostCanStayConnectedWithoutAProject() throws {
    let host = try location(Self.mac)
    try list.add(macName: Self.mac)
    let before = try Data(contentsOf: list.fileURL)

    try list.setStaysConnected(true, host)
    try list.setStaysConnected(true, host)
    try list.remove(macName: Self.mac)

    #expect(try list.load().isEmpty)
    #expect(try list.hosts() == ["ssh://dev@build-box:22"])
    #expect(list.hostOwnsSocket(host))
    #expect(list.lists(host) == true)
    #expect(list.lists(try location(Self.codespace)) == false)
    try RemoteDaemons.$rampOverride.withValue(nil) {
      #expect(RemoteDaemons.isServing(directory: directory))
      try list.setStaysConnected(false, host)
      #expect(!RemoteDaemons.isServing(directory: directory))
    }
    #expect(!list.hostOwnsSocket(host))

    try list.add(macName: Self.mac)
    #expect(try Data(contentsOf: list.fileURL) == before)
  }

  /// The older forwarder's loop reads the file with `grep`.
  @Test
  func aForwarderAlreadyRunningSeesAHostThatStaysConnected() throws {
    let host = try location(Self.mac)
    let other = try location("ssh://dev@other/srv/app")
    try list.setStaysConnected(true, host)
    for (location, isTheirs) in [(host, true), (other, false)] {
      let check = Process()
      check.executableURL = URL(fileURLWithPath: "/bin/sh")
      check.arguments = ["-c", RemoteSocketForwarder.delegatedCheck(for: location, in: list)]
      let ended = DispatchSemaphore(value: 0)
      check.terminationHandler = { _ in ended.signal() }
      try check.run()
      try #require(ended.wait(timeout: .now() + 10) == .success)
      #expect((check.terminationStatus == 0) == isTheirs)
    }
  }

  @Test(arguments: [
    #"{"version":1,"projects":[],"stayConnected":["ssh://-oProxyCommand=x"]}"#,
    #"{"version":1,"projects":[],"stayConnected":["ssh://h/app"]}"#,
    "", "{", "[]", #"{"version":2,"projects":[]}"#,
    #"{"version":1,"projects":[{"host":"ssh://dev@other","macName":"ssh://dev@build-box:22/a"}]}"#,
    #"{"version":1,"projects":[{"host":"ssh://h","macName":"ssh://h/a","hostName":"a/../b"}]}"#,
    #"{"version":1,"projects":[{"host":"ssh://h","macName":"ssh://h/a"},{"host":"ssh://h","macName":"ssh://h/a"}]}"#,
  ])
  func aDamagedFileIsReportedAndLeftExactlyAsItWas(contents: String) throws {
    try Data(contents.utf8).write(to: list.fileURL)

    #expect(throws: DelegatedProjects.ListError.self) { try list.load() }
    #expect(throws: DelegatedProjects.ListError.self) { try list.add(macName: Self.mac) }
    #expect(throws: DelegatedProjects.ListError.self) { try list.remove(macName: Self.mac) }

    #expect(try Data(contentsOf: list.fileURL) == Data(contents.utf8))
    #expect(list.hostOwnsSocket(try location(Self.mac)))
  }

  @Test(arguments: ["/srv/app", "graphcode://global", "", "ssh://-oProxyCommand=x/a", "ssh://h/"])
  func onlyAProjectOnAnotherMachineCanBeDelegated(name: String) {
    #expect(throws: DelegatedProjects.ListError.invalidMacName(name)) {
      try list.add(macName: name)
    }
  }

  @Test(arguments: ["", "relative", "/", "/a\nb", "/a/../b", "/a//b", "ssh://h/a"])
  func aNameTheHostCouldNotHaveMeantIsRefused(name: String) throws {
    try list.add(macName: Self.mac)
    #expect(throws: DelegatedProjects.ListError.invalidHostName(name)) {
      try list.recordHostName(name, forMacName: Self.mac)
    }
    #expect(try list.load() == [DelegatedProject(macName: Self.mac)])
  }

  @Test
  func twoMacNamesCannotShareOneHostProject() throws {
    try list.add(macName: Self.mac)
    try list.add(macName: "ssh://dev@build-box:22/data/real")
    try list.add(macName: "ssh://dev@elsewhere/data/real")
    try list.recordHostName("/data/real", forMacName: Self.mac)
    #expect(throws: DelegatedProjects.ListError.conflict("/data/real")) {
      try list.recordHostName("/data/real", forMacName: "ssh://dev@build-box:22/data/real")
    }
    try list.recordHostName("/data/real", forMacName: "ssh://dev@elsewhere/data/real")
  }

  @Test
  func writersInOneProcessDoNotLoseEachOthersEntries() async throws {
    await withTaskGroup(of: Void.self) { group in
      for index in 0..<40 {
        group.addTask { [directory] in
          try? DelegatedProjects(directory: directory).add(macName: "ssh://h\(index)/a")
        }
      }
    }
    #expect(try list.load().count == 40)
  }

  private func location(_ path: String) throws -> RemoteProjectLocation {
    try #require(RemoteProjectLocation.parse(projectPath: path))
  }
}
