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
}
