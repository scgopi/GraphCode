import Foundation
import Testing

@testable import GraphcodeKit

/// Which ssh connection a dial rides. `%C` hashes OpenSSH's *resolved* `HostName`, so two
/// `~/.ssh/config` aliases that both say `HostName 127.0.0.1` and reach different machines
/// only through `ProxyCommand` shared one socket: the first alias's connection then
/// carried every dial meant for the other machine.
@Suite
struct SSHControlSocketTests {
  private func controlPath(_ location: RemoteProjectLocation) throws -> String {
    let invocation = location.sshInvocation(remoteCommand: "true")
    let option = try #require(invocation.first { $0.hasPrefix("ControlPath=") })
    return String(option.dropFirst("ControlPath=".count))
  }

  private func location(
    user: String = "dev", host: String, port: Int = 22, remotePath: String = "/home/dev/widget"
  ) -> RemoteProjectLocation {
    RemoteProjectLocation(user: user, host: host, port: port, remotePath: remotePath)
  }

  @Test
  func eachDestinationGraphcodeDialsGetsItsOwnConnection() throws {
    let panettone = try controlPath(location(host: "panettone_box"))

    #expect(try panettone != controlPath(location(host: "canele_box")))
    #expect(try panettone != controlPath(location(user: "ops", host: "panettone_box")))
    #expect(try panettone != controlPath(location(host: "panettone_box", port: 2222)))
    // Still one connection per host: another project on the same destination shares it.
    #expect(try panettone == controlPath(location(host: "panettone_box", remotePath: "/srv")))
  }

  @Test
  func theSocketNameFitsTheBudgetPercentCDid() throws {
    // `sun_path` is 104 bytes on Darwin; a name no longer than `%C`'s 40 hex characters
    // leaves that budget exactly as it was.
    let path = try controlPath(location(host: "panettone_box"))
    let directory = RemoteProjectLocation.controlSocketDirectory.path + "/"
    #expect(path.hasPrefix(directory))
    let name = path.dropFirst(directory.count)
    #expect(name.count == 40)
    #expect(name.allSatisfy { $0.isHexDigit && !$0.isUppercase })
  }

  @Test
  func editingTheSSHConfigMovesEveryDestinationToAFreshSocket() {
    // The alias stays the same when its `HostName` changes; the old master must not keep
    // answering for it.
    let before = RemoteProjectLocation.controlSocketPath(
      forDestination: "ssh://dev@box:22", configFingerprint: "0badc0de")
    let after = RemoteProjectLocation.controlSocketPath(
      forDestination: "ssh://dev@box:22", configFingerprint: "feedface")

    #expect(before != after)
    #expect(after.hasSuffix("/feedface" + after.suffix(32)))
    #expect(after.split(separator: "/").last?.count == 40)
  }

  @Test
  func theSweepRetiresOnlySocketsNamedUnderAnotherConfig() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("ssh-sweep-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let current = "feedface" + String(repeating: "a", count: 32)
    let olderConfig = "0badc0de" + String(repeating: "a", count: 32)
    let percentC = "0f9ca8167cca485a01401e6e23d88966cd7cc6aa"
    let midBind = current + ".Xy12ab34Cd56ef78"
    for name in [current, olderConfig, percentC, midBind, "README"] {
      FileManager.default.createFile(
        atPath: directory.appendingPathComponent(name).path, contents: nil)
    }

    let stale = RemoteProjectLocation.staleControlSockets(
      in: directory, configFingerprint: "feedface")

    #expect(stale.map { URL(fileURLWithPath: $0).lastPathComponent } == [olderConfig, percentC])
  }

  @Test
  func retiringAStaleSocketLeavesItsLiveSessionsRunning() {
    // The sweep fires on any byte edit to ~/.ssh/config, for every destination at once.
    // `-O exit` would cut every remote terminal still riding an old master; `-O stop`
    // (measured on OpenSSH 10.5p1) unlinks the socket so no new dial lands there, lets
    // the sessions on it finish, then exits — at once, if it was idle.
    let arguments = RemoteProjectLocation.staleControlMasterArguments(socket: "/s/0badc0de")

    #expect(arguments.contains("ControlPath=/s/0badc0de"))
    let request = arguments.firstIndex(of: "-O").map { arguments.dropFirst($0 + 1).first }
    #expect(request == .some("stop"))
  }
}
