import Foundation
import Testing

@testable import GraphcodeKit

/// What a sender reads when its message is saved for a machine that cannot be reached.
@Suite
struct WaitingMessageTests: HostLinkTesting {
  private var graph: LoopGraph {
    var graph = LoopGraph(project: ProjectRef(path: "ssh://box.example/srv/app", name: "app"))
    graph.waitsForHost = "ssh://box.example"
    return graph
  }

  @Test
  func onlyAWaitingMessageHasItsOwnLine() {
    #expect(
      GraphcodeCommand.renderWaiting(graph)
        == "saved — waiting for ssh://box.example, it goes out when that machine can be reached")
    #expect(GraphcodeCommand.renderWaiting(graph.wireSnapshot()) == nil)
  }

  @Test
  func itIsReadBackAndABadValueCostsNothing() throws {
    let data = try JSONEncoder().encode(graph)
    #expect(
      try JSONDecoder().decode(LoopGraph.self, from: data).waitsForHost == "ssh://box.example")

    var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    fields["waitsForHost"] = ["from": "a newer version"]
    let odd = try JSONDecoder().decode(
      LoopGraph.self, from: JSONSerialization.data(withJSONObject: fields))
    #expect(odd.waitsForHost == nil)
    #expect(odd.project.path == graph.project.path)
  }

  @Test
  func aGraphThatDoesNotWaitIsSpelledAsBefore() throws {
    let text = String(decoding: try JSONEncoder().encode(graph.wireSnapshot()), as: UTF8.self)
    #expect(!text.contains("waitsForHost"))
  }

  @Test
  func aKeptGraphNeverWaits() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-waits-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let kept = HostedGraphs(directory: directory)
    kept.save(graph)
    #expect(kept.load(graph.project.path)?.waitsForHost == nil)
    kept.flush()
    #expect(HostedGraphs(directory: directory).load(graph.project.path)?.waitsForHost == nil)
  }

  /// On a host, a change by someone else comes through the client's own connection to the
  /// Mac, and the client would take it for the answer to its message.
  @Test(arguments: [true, false])
  func theAnswerComesBeforeAChangeThatWasHeldBack(isRefused: Bool) async throws {
    let socket = "/tmp/gc-held-\(UUID().uuidString.prefix(8)).sock"
    let path = graph.project.path
    var changed = LoopGraph(project: ProjectRef(path: path, name: "app"))
    changed.nodes = [LoopNode(title: "Other", loopType: .turnBased, checkDescription: "?")]
    let frames = try [DaemonEvent.graphChanged(changed), .recentProjectsListed([])].map {
      try JSONEncoder().encode($0)
    }
    let mac = try ScriptedDaemon(at: socket) { _, _ in frames }
    defer { mac.stop() }
    let read = Frames()
    let passage = HubPassage(
      socket: URL(fileURLWithPath: socket), deliver: { await read.add($0) }, onGraph: { _ in })

    await passage.hold(path)
    #expect(
      await passage.run(.listRecentProjects, limit: .seconds(5))
        == .answered(.accepted(waitsForHost: nil)))
    #expect(await settles { await read.names == ["list"] })
    await passage.release(isRefused ? .error("no") : .graph(waitsForHost: "the Mac")) {
      .unseen(path)
    }

    #expect(
      await read.names == (isRefused ? ["list", "error", "Other"] : ["list", "Other waits"]))
    await passage.close()
  }

  private actor Frames {
    private(set) var names: [String] = []

    func add(_ data: Data) {
      switch try? JSONDecoder().decode(DaemonEvent.self, from: data) {
      case .graphChanged(let graph):
        let title = graph.nodes.first?.title ?? "empty"
        names.append(graph.waitsForHost == nil ? title : title + " waits")
      case .errorOccurred: names.append("error")
      case .recentProjectsListed: names.append("list")
      default: names.append("?")
      }
    }
  }
}
