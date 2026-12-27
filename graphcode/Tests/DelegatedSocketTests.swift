import Foundation
import Testing

@testable import GraphcodeKit

#if !os(Windows)
  /// On a host whose own daemon owns `~/.graphcode/graphcoded.sock`, a claim would delete
  /// that daemon's socket whenever it is down for a moment, and bind over it.
  @Suite
  struct DelegatedSocketTests {
    private static let project = "ssh://dev@build-box:22/srv/first"
    private let directory: URL
    private let list: DelegatedProjects
    private let location: RemoteProjectLocation

    init() throws {
      directory = URL(
        fileURLWithPath: "/tmp/gcd-\(UUID().uuidString.prefix(8))", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      list = DelegatedProjects(directory: directory)
      location = try #require(RemoteProjectLocation.parse(projectPath: Self.project))
    }

    @Test
    func aForwarderLogsOnlyToTheHomeItWasGiven() async throws {
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })
      await forwarder.release(location)
      #expect(await settles { count("ended") == 1 })
      let log = directory.appendingPathComponent(".graphcode/dials.log")
      let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
      #expect(lines.count == 2)
      #expect(lines.first?.contains(" forward bind build-box ") == true)
      #expect(lines.last?.hasSuffix(" released") == true)
    }

    @Test
    func theRealHomeIsNoThrowawayHome() {
      let real = FileManager.default.homeDirectoryForCurrentUser
      for home in [real, real.appendingPathComponent("x/../.graphcode")] {
        #expect(throws: NotThrowaway.self) { try throwawayHome(home) }
      }
    }

    @Test
    func aDelegatedHostIsNeverClaimed() async throws {
      try list.add(macName: Self.project)
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      try await Task.sleep(for: .seconds(1))
      #expect(count("claims") == 0)
      #expect(count("binds") == 0)
      await forwarder.release(location)
    }

    @Test
    func aListThatCannotBeReadClaimsNothing() async throws {
      try Data("{".utf8).write(to: list.fileURL)
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      try await Task.sleep(for: .seconds(1))
      #expect(count("claims") == 0)
      await forwarder.release(location)
    }

    @Test
    func anotherHostKeepsItsForwarder() async throws {
      try list.add(macName: "ssh://dev@elsewhere/srv/first")
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })
      await forwarder.release(location)
    }

    /// The app's forwarder is another process than the daemon that hands the host over.
    @Test
    func aServingForwarderEndsWhenItsHostIsDelegated() async throws {
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })

      try list.add(macName: Self.project)

      #expect(await settles { self.count("ended") == 1 })
      let claims = count("claims")
      try await Task.sleep(for: .seconds(1))
      #expect(count("claims") == claims)
      #expect(count("binds") == 1)
      await forwarder.release(location)
    }

    /// It cannot tell any more whether the socket it serves is still its own to hold.
    @Test(arguments: ["{", "", #"{"projects":[],"version":2}"#, #"{"projects":[],"version":1"#])
    func aServingForwarderEndsWhenTheListIsDamaged(text: String) async throws {
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })

      try Data(text.utf8).write(to: list.fileURL)

      #expect(await settles { self.count("ended") == 1 })
      await forwarder.release(location)
    }

    /// Damage inside an entry, which only the full read notices.
    @Test
    func theNextEnsureEndsAForwarderTheListNoLongerAllows() async throws {
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })
      try Data(#"{"projects":[{"host":1}],"version":1}"#.utf8).write(to: list.fileURL)
      try await Task.sleep(for: .seconds(1))
      #expect(count("ended") == 0)

      await forwarder.ensureForwarding(to: location)

      #expect(await settles { self.count("ended") == 1 })
      try FileManager.default.removeItem(at: list.fileURL)
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 2 })
      await forwarder.release(location)
    }

    /// What the daemon writes for other hosts is not damage.
    @Test
    func aServingForwarderSurvivesAnotherHostsHandover() async throws {
      let forwarder = try forwarder()
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("binds") == 1 })
      try list.add(macName: "ssh://dev@elsewhere/srv/first")
      try list.recordHostName("/srv/first", forMacName: "ssh://dev@elsewhere/srv/first")
      try await Task.sleep(for: .seconds(1))
      #expect(count("ended") == 0)
      await forwarder.release(location)
    }

    @Test
    func aStandbyEndsWhenItsHostIsDelegated() async throws {
      let forwarder = try forwarder(claim: "live")
      await forwarder.ensureForwarding(to: location)
      #expect(await settles { count("claims") >= 2 })

      try list.add(macName: Self.project)
      try await Task.sleep(for: .seconds(1))
      let claims = count("claims")
      try await Task.sleep(for: .seconds(1))

      #expect(count("claims") == claims)
      await forwarder.release(location)
    }

    private func forwarder(claim: String = "free") throws -> RemoteSocketForwarder {
      let list = list
      let directory = directory
      return try RemoteSocketForwarder(
        logHome: throwawayHome(directory),
        script: { location in
          let forward =
            "trap 'echo x >> \(directory.path)/ended; exit' TERM; "
            + "echo x >> \(directory.path)/binds; while :; do sleep 1; done"
          return RemoteSocketForwarder.hurried
            + RemoteSocketForwarder.sshForwardScript(
              claim: "echo x >> \(directory.path)/claims; printf '\(claim):/remote'",
              check: "printf ino:5", forward: forward, host: "build-box", recheck: 1,
              delegated: RemoteSocketForwarder.delegatedCheck(for: location, in: list))
        },
        hostOwnsSocket: { list.hostOwnsSocket($0) })
    }

    private func count(_ name: String) -> Int {
      let text = try? String(
        contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
      return text?.split(separator: "\n").count ?? 0
    }

    private func settles(_ condition: () -> Bool) async -> Bool {
      for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
      }
      return false
    }
  }
#endif
