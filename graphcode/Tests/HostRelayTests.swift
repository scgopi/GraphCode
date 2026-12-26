import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

private actor Refusals {
  private(set) var reasons: [String] = []
  func add(_ reason: String) { reasons.append(reason) }
}

/// A saved message from the Mac's outbox to a host's own registry, over real ssh to this Mac.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostRelayTests: HostLinkTesting {
  @Test
  func aMessageStaysSavedUntilTheHostTakesItAndIsAppliedOnce() async throws {
    try await withLink { rig, link, _ in
      let daemon = try HostDaemon(rig, isServing: true)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      let outbox = try RelayOutbox(
        host: "host", directory: URL(fileURLWithPath: rig.home).appendingPathComponent("outbox"))
      let refusals = Refusals()
      func drain() async {
        await outbox.drain(
          send: { await link.relay($0) }, onRefused: { _, reason in await refusals.add(reason) })
      }
      func save(_ command: GraphCommand) async throws -> RelayedCommand {
        let relayed = RelayedCommand(
          origin: "mac", projectPath: rig.location.projectPath, command: command)
        try await outbox.save(relayed)
        return relayed
      }

      let hostFolder = URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
      let blocked = hostFolder.appendingPathComponent("relay")
      try Data("no ledger can be made here".utf8).write(to: blocked)
      let post = try await save(.mailroomPost(text: "patient", topic: nil, from: nil))
      await drain()
      #expect(await outbox.waiting.map(\.id) == [post.id])
      #expect(await refusals.reasons.isEmpty)

      try FileManager.default.removeItem(at: blocked)
      await drain()
      #expect(await outbox.waiting.isEmpty)
      #expect(await link.relay(post) == .applied)

      _ = try await save(.messageNode(UUID(), text: "nobody", from: nil, followUp: false))
      await drain()
      #expect(await outbox.waiting.isEmpty)
      #expect(await refusals.reasons.count == 1)

      daemon.registry.flushPersistence()
      let saved = ProjectPersistence(baseDirectory: hostFolder).loadGraph(path: rig.projectOnHost)
      #expect(saved?.mailroom.map(\.body) == ["patient"])
    }
  }
}
