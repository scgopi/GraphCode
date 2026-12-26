import Foundation
import Testing

@testable import GraphcodeKit

private actor Client: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)
  private var isGone = false
  private(set) var frames: [Data] = []

  var events: [DaemonEvent] {
    frames.compactMap { data in
      (try? JSONDecoder().decode(DaemonEvent.self, from: data))
        ?? (try? JSONDecoder().decode(DaemonWireEnvelope.self, from: data))?.event
    }
  }

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {
    if isGone { throw FramedMessageIO.IOError.connectionClosed }
    frames.append(data)
  }
  func close() async throws {}
  func hangUp() { isGone = true }
}

@Suite
struct HostedProjectTests {
  private static let path = "ssh://box.example/srv/app"
  private let node = LoopNode(title: "Worker", loopType: .turnBased, checkDescription: "?")

  private func graph(revision: Int, title: String = "Worker") -> LoopGraph {
    var node = node
    node.title = title
    var graph = LoopGraph(project: ProjectRef(path: Self.path, name: "app"), nodes: [node])
    graph.revision = revision
    return graph
  }

  private func project(
    lastKnown: LoopGraph? = nil, saved: Counter = Counter(), failed: Counter = Counter()
  ) -> HostedProject {
    HostedProject(
      path: Self.path, lastKnown: lastKnown, replayStore: DaemonReplayStore(),
      save: { _ in saved.add() }, onConnectionFailure: { _ in failed.add() })
  }

  private func join(
    _ project: HostedProject, _ client: Client, mode: DaemonProtocolMode = .v1,
    capabilities: Set<String> = ["nodesChanged"]
  ) async -> LoopGraph? {
    await project.join(
      client.id, channel: DaemonConnectionChannel(connection: client, mode: mode),
      capabilities: capabilities)
  }

  private func revisions(_ client: Client) async -> [Int] {
    await client.events.compactMap {
      switch $0 {
      case .graphChanged(let graph): return graph.revision
      case .nodesChanged(_, let revision, _): return revision
      default: return nil
      }
    }
  }

  @Test
  func aClientSeesTheLastKnownGraphBeforeItsHostAnswers() async {
    let saved = Counter()
    let project = project(lastKnown: graph(revision: 90), saved: saved)
    let client = Client()

    #expect(await join(project, client)?.nodes.first?.title == "Worker")

    #expect(await client.events.count == 1)
    #expect(saved.value == 0)
  }

  @Test
  func aClientThatCameTooEarlyGetsTheGraphWhenItArrives() async {
    let project = project()
    let client = Client()
    #expect(await join(project, client) == nil)
    #expect(await client.events.isEmpty)

    await project.show(.graphChanged(graph(revision: 1)))

    #expect(await client.events.count == 1)
  }

  /// The host counts from the start again when its daemon restarts, and a client drops a
  /// change that is numbered below what it holds.
  @Test
  func theNumbersRiseThroughAHostsRestart() async {
    let project = project(lastKnown: graph(revision: 500))
    let client = Client()
    _ = await join(project, client)
    await project.show(.graphChanged(graph(revision: 40)))
    await project.show(.nodesChanged(projectPath: Self.path, revision: 41, nodes: [node]))
    await project.show(.graphChanged(graph(revision: 1)))
    await project.show(.nodesChanged(projectPath: Self.path, revision: 2, nodes: [node]))

    let seen = await revisions(client)
    #expect(seen.count == 5)
    #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 })
  }

  @Test
  func anOldChangeAndOneWithoutItsGraphAreNotShown() async {
    let project = project(lastKnown: graph(revision: 3))
    let client = Client()
    _ = await join(project, client)
    await project.show(.nodesChanged(projectPath: Self.path, revision: 9, nodes: [node]))
    #expect(await client.events.count == 1)

    await project.show(.graphChanged(graph(revision: 7)))
    await project.show(.nodesChanged(projectPath: Self.path, revision: 7, nodes: [node]))
    #expect(await client.events.count == 2)
  }

  @Test
  func aClientThatCannotReadAChangeGetsTheWholeGraph() async {
    let project = project()
    let old = Client()
    let new = Client()
    let second = Client()
    _ = await join(project, old, capabilities: [])
    _ = await join(project, new)
    _ = await join(project, second, mode: .v2(version: 2))
    await project.show(.graphChanged(graph(revision: 1)))
    var renamed = node
    renamed.title = "Renamed"

    await project.show(.nodesChanged(projectPath: Self.path, revision: 2, nodes: [renamed]))

    guard case .graphChanged(let whole) = await old.events.last else {
      Issue.record("a client without the capability was sent a change")
      return
    }
    #expect(whole.nodes.first?.title == "Renamed")
    for client in [new, second] {
      guard case .nodesChanged(Self.path, whole.revision, let nodes) = await client.events.last
      else {
        Issue.record("a client that reads changes was not sent one")
        continue
      }
      #expect(nodes.first?.title == "Renamed")
    }
  }

  @Test
  func oneClientThatHungUpDoesNotCostTheOthers() async {
    let failed = Counter()
    let project = project(failed: failed)
    let gone = Client()
    let here = Client()
    _ = await join(project, gone)
    _ = await join(project, here)
    await gone.hangUp()

    await project.show(.graphChanged(graph(revision: 1)))
    await project.show(.graphChanged(graph(revision: 2)))

    #expect(failed.value == 1)
    #expect(await here.events.count == 2)
  }

  /// A v1 client takes the next graph as the verdict on its command, so while one runs a
  /// change by someone else must not reach it, and one answer must not be two.
  @Test
  func aCommandIsAnsweredWithOneGraph() async {
    let project = project(lastKnown: graph(revision: 1))
    let (client, other) = (Client(), Client())
    _ = await join(project, client)
    _ = await join(project, other)

    await project.hold(client.id)
    await project.show(.graphChanged(graph(revision: 2, title: "Second")))
    #expect(await client.events.count == 1)
    #expect(await other.events.count == 2)

    _ = await project.answer(client.id, waitsForHost: "ssh://box.example")
    let events = await client.events
    #expect(events.count == 2)
    guard case .graphChanged(let answer)? = events.last else { return }
    #expect(answer.nodes.first?.title == "Second")
    #expect(answer.waitsForHost == "ssh://box.example")
    #expect(await project.current?.waitsForHost == nil)

    await project.show(.graphChanged(graph(revision: 3)))
    #expect(await client.events.count == 3)
  }

  /// Without the whole graph it would apply the next change to one that is too old.
  @Test(arguments: [true, false])
  func aClientThatMissedAChangeGetsTheWholeGraph(isMissed: Bool) async {
    let project = project()
    let client = Client()
    _ = await join(project, client)
    await project.show(.graphChanged(graph(revision: 1)))

    await project.hold(client.id)
    if isMissed {
      let changed = graph(revision: 1, title: "Changed").nodes.elements
      await project.show(.nodesChanged(projectPath: Self.path, revision: 2, nodes: changed))
    }
    await project.release(client.id)

    let events = await client.events
    #expect(events.count == (isMissed ? 2 : 1))
    guard isMissed, case .graphChanged(let whole)? = events.last else { return }
    #expect(whole.nodes.first?.title == "Changed")
  }

  @Test
  func aHostCannotSayThatAMessageWaits() async {
    let project = project()
    let client = Client()
    _ = await join(project, client)
    var sent = graph(revision: 1)
    sent.waitsForHost = "ssh://elsewhere"
    await project.show(.graphChanged(sent))
    guard case .graphChanged(let shown)? = await client.events.last else {
      Issue.record("nothing shown")
      return
    }
    #expect(shown.waitsForHost == nil)
  }
}
