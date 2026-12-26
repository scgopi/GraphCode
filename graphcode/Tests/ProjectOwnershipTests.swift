import Foundation
import Testing

@testable import GraphcodeKit

@Suite struct ProjectOwnershipTests {
  private let attempt = "0F0F0F0F-0000-4000-8000-000000000001"

  /// A home with `.graphcode/ownership` and a project folder, reached through a symlink.
  private struct Home {
    let root: URL
    let project: String
    let link: String
    var support: URL { root.appendingPathComponent(".graphcode") }

    init() throws {
      root = URL(fileURLWithPath: "/tmp/gc-own-\(UUID().uuidString.prefix(8))")
      let folder = root.appendingPathComponent("it's a \"project\"")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      link = root.appendingPathComponent("link").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder.path)
      project = try #require(ProjectOwnership.realPath(folder.path))
    }

    func write(_ text: String) throws {
      let directory = ProjectOwnership.directory(in: support)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try text.write(
        to: directory.appendingPathComponent(ProjectOwnership.fileName(forRealPath: project)),
        atomically: true, encoding: .utf8)
    }

    func record(_ owner: String, _ number: Int, by: String) throws {
      let path = project.replacingOccurrences(of: "\"", with: "\\\"")
      try write(
        #"{"by":"\#(by)","number":\#(number),"owner":"\#(owner)","path":"\#(path)"}"# + "\n")
    }

    /// What the check in a launch script answers in the shell hosts are launched through.
    func mayLaunch(lastSeen: Int?) throws -> Bool {
      let shell = Process()
      let output = Pipe()
      shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
      shell.arguments = [
        "-f", "-c",
        ProjectOwnership.macCheckFragment(remotePath: link, lastSeen: lastSeen) + "echo $gc_own",
      ]
      shell.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
      shell.standardOutput = output
      try shell.run()
      let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      return try #require(["0\n": false, "1\n": true][text])
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  @Test
  func aProjectThatWasNeverHandedOverIsFreeForBoth() throws {
    let home = try Home()
    defer { home.remove() }
    #expect(ProjectOwnership.hostVerdict(path: home.link, in: home.support) == .mine)
    #expect(try home.mayLaunch(lastSeen: 0))
    #expect(try home.mayLaunch(lastSeen: nil))
  }

  @Test
  func exactlyOneSideMayActOnEveryRecord() throws {
    let home = try Home()
    defer { home.remove() }
    for (owner, number) in [("host", 1), ("mac", 2), ("host", 3)] {
      try home.record(owner, number, by: attempt)
      let host = ProjectOwnership.hostVerdict(path: home.link, in: home.support)
      #expect(host.mayAct == (owner == "host"))
      #expect(try home.mayLaunch(lastSeen: number) == (owner == "mac"))
      let read = try ProjectOwnership.read(path: home.link, in: home.support)
      #expect(ProjectOwnership.macVerdict(read, lastSeen: number).mayAct == (owner == "mac"))
    }
  }

  @Test
  func aMacWithAnOldNumberMayNotAct() throws {
    let home = try Home()
    defer { home.remove() }
    try home.record("mac", 12, by: attempt)
    for old in [0, 1, 2, 11, 13] {
      #expect(try !home.mayLaunch(lastSeen: old))
      let read = try ProjectOwnership.read(path: home.link, in: home.support)
      #expect(ProjectOwnership.macVerdict(read, lastSeen: old) == .outdated(number: 12))
    }
    #expect(try !home.mayLaunch(lastSeen: nil))
    #expect(try home.mayLaunch(lastSeen: 12))
  }

  @Test
  func aDamagedRecordBelongsToNobody() throws {
    let home = try Home()
    defer { home.remove() }
    for text in ["", "garbage", #"{"number":1,"owner":"mac"}"#, #"{"by":"A","number":1,"owner":"#] {
      try home.write(text)
      #expect(!ProjectOwnership.hostVerdict(path: home.link, in: home.support).mayAct)
      #expect(try !home.mayLaunch(lastSeen: 1))
      #expect(try !home.mayLaunch(lastSeen: 0))
    }
  }

  @Test
  func aRecordThatDisappearedStopsTheMacThatKnewIt() throws {
    let home = try Home()
    defer { home.remove() }
    #expect(try !home.mayLaunch(lastSeen: 2))
    #expect(!ProjectOwnership.macVerdict(nil, lastSeen: 2).mayAct)
    try home.record("mac", 2, by: attempt)
    #expect(try home.mayLaunch(lastSeen: 2))
  }

  @Test
  func aRecordOfAnotherProjectDoesNotCount() throws {
    let home = try Home()
    defer { home.remove() }
    try home.write(#"{"by":"A","number":1,"owner":"host","path":"/somewhere/else"}"#)
    #expect(!ProjectOwnership.hostVerdict(path: home.link, in: home.support).mayAct)
  }

  @Test
  func theMacRemembersItsNumbersAndNeverRewritesADamagedFile() throws {
    let home = try Home()
    defer { home.remove() }
    let seen = SeenOwnership(directory: home.support)
    #expect(try seen.number(ofMacName: "ssh://dev@host/work") == 0)
    try seen.record(3, forMacName: "ssh://dev@host/work/")
    #expect(try seen.number(ofMacName: "ssh://dev@host/work") == 3)

    try seen.record(0, forMacName: "ssh://dev@host/work")
    #expect(try seen.number(ofMacName: "ssh://dev@host/work") == 0)

    try "damaged".write(to: seen.fileURL, atomically: true, encoding: .utf8)
    #expect(throws: SeenOwnership.SeenError.damaged) {
      try seen.record(4, forMacName: "ssh://dev@host/work")
    }
    #expect(try String(contentsOf: seen.fileURL, encoding: .utf8) == "damaged")
  }

  @Test
  func everyRemoteScriptThatStartsOrEndsASessionChecksFirst() throws {
    let location = try #require(RemoteProjectLocation.parse(projectPath: "ssh://dev@host/work"))
    let node = LoopNode(title: "Loop", loopType: .goalBased, goal: GoalSpec(summary: "x"))
    let ensure = try #require(
      ZmxSessionLauncher.remoteEnsureDialScript(forNode: node, at: location)?.script)
    let kill = try #require(
      ZmxSessionLauncher.remoteKillInvocation(forNode: node, at: location).last)
    for script in [ensure, kill] {
      let check = try #require(script.range(of: "gc_own="))
      let act = try #require(script.range(of: script == kill ? "rm -f" : "gc_reboot_ok="))
      #expect(check.lowerBound < act.lowerBound)
    }
  }

  @Test
  func anAnswerFromTheHostIsReadExactly() throws {
    func ownership(_ lines: String) throws -> ProjectOwnership? {
      try HostSetup.ownership(from: HostSetupAnswer(Data(lines.utf8)))
    }
    #expect(try ownership("gc:number=0\ngc:owner=none\ngc:path=/work\n") == nil)
    #expect(
      try ownership("gc:number=4\ngc:owner=host\ngc:path=/work\n")
        == ProjectOwnership(number: 4, owner: .host, path: "/work"))
    #expect(
      try ownership("gc:number=4\ngc:owner=host\ngc:path=/work\ngc:by=\(attempt)\n")
        == ProjectOwnership(
          number: 4, owner: .host, path: "/work", attempt: UUID(uuidString: attempt)))
    for by in ["", "somebody", "\(attempt)0"] {
      #expect(throws: HostSetupError.self) {
        try ownership("gc:number=4\ngc:owner=host\ngc:path=/work\ngc:by=\(by)\n")
      }
    }
    #expect(throws: HostSetupError.self) { try ownership("gc:number=4\ngc:owner=none\ngc:path=/w") }
    #expect(throws: HostSetupError.self) { try ownership("gc:owner=mac\ngc:path=/w") }
  }
}
