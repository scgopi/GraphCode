import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct RelayedCommandTests {
  private func relayed(
    origin: String = "mac", hops: Int = 0, projectPath: String = "/srv/app",
    command: GraphCommand = .mailroomPost(text: "hi", topic: nil, from: nil)
  ) -> RelayedCommand {
    RelayedCommand(origin: origin, hops: hops, projectPath: projectPath, command: command)
  }

  @Test
  func aRelayedCommandSurvivesTheWireWithItsID() throws {
    let command = DaemonCommand.relayedCommand(
      relayed(command: .messageNode(UUID(), text: "hello", from: UUID(), followUp: true)))
    let decoded = try JSONDecoder().decode(
      DaemonCommand.self, from: JSONEncoder().encode(command))
    #expect(decoded == command)
    #expect(ClientCapability.relayV1.rawValue == "relay.v1")
  }

  @Test
  func forwardingKeepsTheIDAndOriginAndStopsAfterTwoHops() throws {
    let first = relayed()
    let second = try first.forwarded(toProjectPath: "/b")
    let third = try second.forwarded(toProjectPath: "/c")
    #expect(third.id == first.id)
    #expect(third.origin == first.origin)
    #expect(third.hops == 2)
    #expect(third.projectPath == "/c")
    #expect(throws: RelayedCommand.ValidationError.tooManyHops(3)) {
      try third.forwarded(toProjectPath: "/d")
    }
  }

  @Test
  func fieldsFromAnotherMachineAreChecked() {
    #expect(throws: RelayedCommand.ValidationError.invalidOrigin) {
      try relayed(origin: "").validated()
    }
    #expect(throws: RelayedCommand.ValidationError.invalidOrigin) {
      try relayed(origin: "mac\nother").validated()
    }
    #expect(throws: RelayedCommand.ValidationError.invalidOrigin) {
      try relayed(origin: String(repeating: "a", count: 256)).validated()
    }
    #expect(throws: RelayedCommand.ValidationError.invalidHops(-1)) {
      try relayed(hops: -1).validated()
    }
    #expect(throws: RelayedCommand.ValidationError.tooManyHops(3)) {
      try relayed(hops: 3).validated()
    }
    #expect(throws: RelayedCommand.ValidationError.invalidProjectPath) {
      try relayed(projectPath: "").validated()
    }
    #expect(throws: RelayedCommand.ValidationError.invalidProjectPath) {
      try relayed(projectPath: "/a\0b").validated()
    }
  }

  @Test
  func onlyMessagesAndPostsMayBeSaved() {
    let node = UUID()
    let message = GraphCommand.messageNode(node, text: "x", from: nil, followUp: nil)
    #expect(message.maySaveForLater)
    #expect(GraphCommand.broadcastMessage(text: "x", from: nil).maySaveForLater)
    #expect(GraphCommand.mailroomPost(text: "x", topic: nil, from: nil).maySaveForLater)
    #expect(GraphCommand.subGraphCommand(nodeID: node, command: message).maySaveForLater)
    #expect(!GraphCommand.deleteNode(node).maySaveForLater)
    #expect(!GraphCommand.subGraphCommand(nodeID: node, command: .stopNode(node)).maySaveForLater)
    #expect(!GraphCommand.mailroomWatch(on: true, topic: nil, from: nil).maySaveForLater)
  }
}
