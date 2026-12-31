import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// A client that falls behind while many loops change gets the newest snapshot, and stays.
@Suite
struct WaitingSnapshotTests {
  private func makePair() throws -> (daemon: Int32, client: Int32) {
    var pair: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    // High up, as other suites count on the number of a descriptor they closed.
    let daemon = fcntl(pair[0], F_DUPFD, 600)
    close(pair[0])
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(pair[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    return (daemon, pair[1])
  }

  private func connection(_ descriptor: Int32, isNegotiated: Bool) -> any DaemonConnection {
    isNegotiated
      ? BufferedUnixSocketConnection(fileDescriptor: descriptor)
      : UnixSocketConnection(fileDescriptor: descriptor, bufferedWrites: true)
  }

  /// About 340 KB as JSON, as 300 real loops have: 12 of them fill a client's queue.
  private func bigGraph(_ path: String) -> LoopGraph {
    let nodes = (0..<300).map {
      LoopNode(title: "Loop \($0)", firstInstruction: String(repeating: "Look. ", count: 170))
    }
    return LoopGraph(
      project: ProjectRef(path: path, name: path), nodes: IdentifiedArray(uniqueElements: nodes))
  }

  private func events(from client: Int32, until isLast: (DaemonEvent) -> Bool) throws
    -> [DaemonEvent]
  {
    var events: [DaemonEvent] = []
    while events.last.map(isLast) != true {
      events.append(
        try JSONDecoder().decode(DaemonEvent.self, from: FramedMessageIO.readFrame(from: client)))
    }
    return events
  }

  private func titles(_ events: [DaemonEvent], in graph: LoopGraph) -> [String] {
    events.compactMap {
      guard case .graphChanged(let seen) = $0, seen.id == graph.id else { return nil }
      return seen.nodes.first?.title
    }
  }

  @Test(arguments: [false, true])
  func aClientBehindByManyChangesStaysAndGetsTheNewest(isNegotiated: Bool) async throws {
    let (daemon, client) = try makePair()
    defer { close(client) }
    let graph = bigGraph("/tmp/a")
    let store = GraphStore(graph: graph)
    let connection = connection(daemon, isNegotiated: isNegotiated)
    await store.addConnection(id: connection.id, connection: connection)
    for turn in 1...40 {
      await store.handle(.renameNode(graph.nodes[0].id, title: "Turn \(turn)"))
    }
    let seen = titles(
      try events(from: client) {
        guard case .graphChanged(let seen) = $0 else { return false }
        return seen.nodes.first?.title == "Turn 40"
      }, in: graph)
    #expect(seen.last == "Turn 40")
    #expect(seen.count < 10)
    try await connection.close()
  }

  @Test(arguments: [false, true])
  func errorsAndOtherProjectsBetweenSnapshotsAllArrive(isNegotiated: Bool) async throws {
    let (daemon, client) = try makePair()
    defer { close(client) }
    let (first, second) = (bigGraph("/tmp/a"), bigGraph("/tmp/b"))
    let stores = (GraphStore(graph: first), GraphStore(graph: second))
    let connection = connection(daemon, isNegotiated: isNegotiated)
    await stores.0.addConnection(id: connection.id, connection: connection)
    await stores.1.addConnection(id: connection.id, connection: connection)
    await stores.1.handle(.renameNode(second.nodes[0].id, title: "The other project"))
    for turn in 1...8 {
      await stores.0.handle(.renameNode(first.nodes[0].id, title: "Turn \(turn)"))
      try await connection.sendFrame(
        JSONEncoder().encode(DaemonEvent.errorOccurred("refused \(turn)")))
    }
    let got = try events(from: client) { $0 == .errorOccurred("refused 8") }
    let errors = got.compactMap { event -> String? in
      guard case .errorOccurred(let message) = event else { return nil }
      return message
    }
    #expect(errors == (1...8).map { "refused \($0)" })
    #expect(titles(got, in: first).last == "Turn 8")
    #expect(titles(got, in: second).last == "The other project")
    // An answer never comes before the graph it speaks of, whatever changed behind it.
    for (index, event) in got.enumerated() {
      guard case .errorOccurred(let message) = event else { continue }
      let turn = message.split(separator: " ").last.map(String.init) ?? ""
      #expect(titles(Array(got[..<index]), in: first).last == "Turn \(turn)")
    }
    try await connection.close()
  }
}
