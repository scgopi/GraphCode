import Foundation
import Testing

@testable import GraphcodeKit

/// What the outbox is told about each way a relayed command can end. `refused` deletes a
/// saved message, so only an answer that is final may become one.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostLinkRelayTests: HostLinkTesting {
  @Test
  func aResponseMeansApplied() async throws {
    let reply = try await relaying { .success(id: $0) }
    #expect(reply == .applied)
  }

  /// The command is done, whatever the answer says it was about.
  @Test
  func anAnswerAboutAnUnknownProjectStillMeansApplied() async throws {
    let graph = LoopGraph(project: ProjectRef(path: "/srv/unknown", name: "x"))
    let reply = try await relaying { .response(id: $0, event: .graphChanged(graph)) }
    #expect(reply == .applied)
  }

  @Test
  func onlyRelayRefusedIsFinal() async throws {
    let reply = try await relaying {
      .error(id: $0, code: "relayRefused", message: "the loop is gone")
    }
    #expect(reply == .refused("the loop is gone"))
  }

  @Test(arguments: ["requestFailed", "payloadTooLarge", "malformedEnvelope", "somethingNew"])
  func anyOtherErrorMeansLater(code: String) async throws {
    let reply = try await relaying { .error(id: $0, code: code, message: "busy") }
    #expect(isLater(reply))
  }

  @Test
  func noAnswerMeansUnreachable() async throws {
    let reply = try await relaying { _ in nil }
    #expect(reply == .unreachable)
  }

  /// A daemon with the feature off, which relays nothing.
  @Test
  func aDaemonThatDoesNotRelayYetMeansLater() async throws {
    try await withLink { rig, link, _ in
      let daemon = try HostDaemon(rig, isServing: false)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      let before = daemon.commands
      #expect(isLater(await link.relay(message("hi", to: rig.location.projectPath))))
      #expect(daemon.commands > before)
    }
  }

  @Test
  func whatIsNeverSentMeansLaterUnlessItNeverCouldBe() async throws {
    try await withLink { rig, link, _ in
      let project = rig.location.projectPath
      #expect(isLater(await link.relay(message("hi", to: project))))
      let daemon = try HostDaemon(rig)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      #expect(isLater(await link.relay(message("hi", to: "ssh://dev@elsewhere/srv/app"))))
      let huge = message(String(repeating: "x", count: 1_100_000), to: project)
      guard case .refused = await link.relay(huge) else {
        Issue.record("a message too large to ever send was kept")
        return
      }
    }
  }

  private func isLater(_ reply: RelayReply) -> Bool {
    if case .retryLater = reply { return true }
    return false
  }

  private func message(_ text: String, to project: String) -> RelayedCommand {
    RelayedCommand(
      origin: "mac", projectPath: project,
      command: .messageNode(UUID(), text: text, from: nil, followUp: nil))
  }

  /// A host that opens its project and then answers a relayed command with `answer`.
  private func relaying(
    _ answer: @escaping @Sendable (UUID) -> DaemonWireEnvelope?
  ) async throws -> RelayReply {
    var result: RelayReply?
    try await withLink { rig, link, _ in
      let path = rig.projectOnHost
      let daemon = try ScriptedDaemon(rig) { _, frame in
        guard let sent = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: frame) else {
          return []
        }
        let reply: DaemonWireEnvelope?
        switch (sent.requestID, sent.command) {
        case (nil, _): reply = .helloResponse(selectedVersion: 2, capabilities: ["relay.v1"])
        case (let id?, .openProject):
          reply = .response(
            id: id,
            event: .graphChanged(LoopGraph(project: ProjectRef(path: path, name: "app"))))
        case (let id?, .relayedCommand(let relayed)):
          reply = relayed.projectPath == path ? answer(id) : nil
        case (let id?, _): reply = .success(id: id)
        }
        return reply.flatMap { try? JSONEncoder().encode($0) }.map { [$0] } ?? []
      }
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      result = await link.relay(message("hi", to: rig.location.projectPath), limit: .seconds(2))
    }
    return try #require(result)
  }
}
