import Foundation
import Testing

@testable import GraphcodeKit

/// The host's passage to a Mac that is written out here, so that other people's changes come
/// exactly between a command and its answer.
@Suite(.timeLimit(.minutes(1)))
struct PassageReplyTests {
  private func mac(
    _ answers: @escaping @Sendable (DaemonCommand, UUID) -> [DaemonEvent]
  ) throws -> (daemon: ScriptedDaemon, socket: String) {
    let socket = "/tmp/gcpr-\(UUID().uuidString.prefix(8)).sock"
    let daemon = try ScriptedDaemon(at: socket) { _, data in
      guard let command = try? JSONDecoder().decode(DaemonCommand.self, from: data),
        let id = CommandFrame.replyID(in: data)
      else { return [] }
      return answers(command, id).compactMap { try? JSONEncoder().encode($0) }
    }
    return (daemon, socket)
  }

  private actor Heard {
    private(set) var events: [DaemonEvent] = []
    func add(_ data: Data) {
      if let event = try? JSONDecoder().decode(DaemonEvent.self, from: data) {
        events.append(event)
      }
    }
  }

  private static let path = "/tmp/on-the-mac"
  private static let graph = DaemonEvent.graphChanged(
    LoopGraph(project: ProjectRef(path: path, name: "on-the-mac")))
  private let edit = DaemonCommand.graphCommand(
    projectPath: path, command: .renameNode(UUID(), title: "x"))

  private func run(
    _ mac: (daemon: ScriptedDaemon, socket: String), _ commands: [DaemonCommand],
    limit: Duration = .seconds(10)
  ) async -> ([HubPassage.Outcome], [DaemonEvent]) {
    defer { mac.daemon.stop() }
    let heard = Heard()
    let passage = HubPassage(
      socket: URL(fileURLWithPath: mac.socket), deliver: { await heard.add($0) }, onGraph: { _ in })
    var outcomes: [HubPassage.Outcome] = []
    for command in commands { outcomes.append(await passage.run(command, limit: limit)) }
    await passage.close()
    return (outcomes, await heard.events)
  }

  @Test
  func somebodysChangeIsNotTakenForTheAnswer() async throws {
    let mac = try self.mac { command, id in
      guard case .graphCommand = command else {
        return [
          .reply(id: id, .received), Self.graph, .reply(id: id, .accepted(waitsForHost: nil)),
        ]
      }
      return [
        Self.graph, .errorOccurred("somebody's"), .reply(id: UUID(), .accepted(waitsForHost: nil)),
        .errorOccurred("yours"), .reply(id: id, .refused("yours")),
      ]
    }
    let (outcomes, heard) = await run(mac, [.openProject(path: Self.path), edit])
    #expect(
      outcomes == [.answered(.accepted(waitsForHost: nil)), .answered(.refused("yours"))])
    // The Mac's replies are for the passage, and the client's own daemon gives the client one.
    #expect(
      heard == [Self.graph, Self.graph, .errorOccurred("somebody's"), .errorOccurred("yours")])
  }

  @Test
  func aMacThatDoesNotReplyIsReadAsBefore() async throws {
    let mac = try self.mac { command, _ in
      if case .graphCommand = command { [.errorOccurred("no")] } else { [Self.graph] }
    }
    let (outcomes, heard) = await run(mac, [.openProject(path: Self.path), edit])
    #expect(outcomes == [.answered(.accepted(waitsForHost: nil)), .answered(.refused("no"))])
    #expect(heard == [Self.graph, .errorOccurred("no")])
  }

  /// The Mac went back to an older version while the host's daemon went on.
  @Test
  func whatTheMacBeforeItCouldDoIsNotExpectedOfTheNextOne() async throws {
    let newer = try self.mac { _, id in
      [.reply(id: id, .received), Self.graph, .reply(id: id, .accepted(waitsForHost: nil))]
    }
    let heard = Heard()
    let passage = HubPassage(
      socket: URL(fileURLWithPath: newer.socket), deliver: { await heard.add($0) },
      onGraph: { _ in })
    let accepted = HubPassage.Outcome.answered(.accepted(waitsForHost: nil))
    #expect(
      await passage.run(.openProject(path: Self.path), limit: .seconds(10)) == accepted)
    newer.daemon.stop()
    let older = try ScriptedDaemon(at: newer.socket) { _, _ in
      [Self.graph].compactMap { try? JSONEncoder().encode($0) }
    }
    defer { older.stop() }
    var outcome = HubPassage.Outcome.notSent
    for _ in 0..<50 where outcome != accepted {
      outcome = await passage.run(edit, limit: .seconds(1))
    }
    #expect(outcome == accepted)
    await passage.close()
  }

  @Test
  func aMacThatNeverSaysItIsNotAnswered() async throws {
    let mac = try self.mac { command, id in
      if case .graphCommand = command { return [Self.graph] }
      return [.reply(id: id, .received), Self.graph, .reply(id: id, .accepted(waitsForHost: nil))]
    }
    let (outcomes, _) = await run(
      mac, [.openProject(path: Self.path), edit], limit: .milliseconds(500))
    #expect(outcomes == [.answered(.accepted(waitsForHost: nil)), .unanswered])
  }
}
