import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

protocol HostedTransferTesting {}

extension HostedTransferTesting {
  var macName: String { "ssh://dev@build-box/home/dev/link" }

  func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("htt-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
  }

  // OpenCode carries no conversation, so nothing here dials the made-up host.
  func node(_ title: String) -> LoopNode {
    LoopNode(
      title: title, loopType: .goalBased, goal: GoalSpec(summary: "g"), backend: .openCode)
  }

  func graph(_ nodes: [LoopNode], path: String? = nil) -> LoopGraph {
    LoopGraph(
      project: ProjectRef(path: path ?? macName, name: "link"),
      nodes: IdentifiedArray(uniqueElements: nodes))
  }
}

/// Importing into a project its host's own daemon runs: done only when the loops are in the
/// project's graph.
@Suite
struct HostedImportTests: HostedTransferTesting {
  private func bundle(
    in directory: URL, memory: [String: [String]] = [:]
  ) throws -> (zip: URL, loops: Int) {
    let nodes = [node("One"), node("Two")]
    let bundle = GraphExportBundle(
      manifest: ExportManifest(
        createdBy: nil,
        contents: ExportContents(
          nodeIDs: nodes.map(\.id.uuidString), includesChildren: true, isFullGraph: true,
          sourceProject: "/srv/source", includesMemory: true)),
      graphSnapshot: graph(nodes, path: "/srv/source"),
      memoryByNodeID: memory.isEmpty ? [:] : [nodes[0].id.uuidString: memory.values.first ?? []],
      sessionsByNodeID: [:])
    let zip = directory.appendingPathComponent("b.zip")
    #expect(bundle.writeToZip(at: zip.path) != nil)
    return (zip, nodes.count)
  }

  private func work(
    _ zip: URL, sent: LockIsolated<[DaemonCommand]>, hosted: ProjectFeature.HostedImport
  ) -> TransferJob.Work {
    ProjectFeature.importWork(
      chosen: zip, projectPath: macName, place: "ssh://build-box", parentID: nil,
      compositeID: nil,
      client: OrchestratorClient(
        connect: { AsyncStream { $0.finish() } },
        send: { command in sent.withValue { $0.append(command) } }),
      hosted: hosted)
  }

  @Test
  func anUnconfirmedImportIsNotDoneAndRetrySendsTheSameLoops() async throws {
    try await withDirectory { directory in
      let (zip, _) = try bundle(in: directory)
      let sent = LockIsolated<[DaemonCommand]>([])
      let delivered = LockIsolated<[GraphImportRequest]>([])
      let lost = HostedTransferError.outcomeUnknown(host: "build-box", detail: "no answer")
      let empty = graph([])
      let work = work(
        zip, sent: sent,
        hosted: .init(
          host: { _ in "build-box" }, graph: { _ in empty },
          deliver: { request, _, _, _ in
            let attempts = delivered.withValue {
              $0.append(request)
              return $0.count
            }
            if attempts == 1 { throw lost }
          }))

      await #expect(throws: lost) { _ = try await work { _ in } }
      #expect(lost.localizedDescription.contains("may still have happened"))
      let outcome = try await work { _ in }

      #expect(sent.value.isEmpty)
      #expect(delivered.value.count == 2)
      #expect(delivered.value.first == delivered.value.last)
      guard case .landed(let landed) = outcome else {
        Issue.record("expected a landed import, got \(outcome)")
        return
      }
      #expect(landed.nodeIDs == delivered.value.first?.snapshot.nodes.map(\.id))
    }
  }

  @Test
  func aBundleTooLargeForTheHostIsRefusedBeforeAnythingIsSent() async throws {
    try await withDirectory { directory in
      let line = String(repeating: "x", count: 1023)
      let (zip, _) = try bundle(
        in: directory, memory: ["any": Array(repeating: line, count: 800)])
      let sent = LockIsolated<[DaemonCommand]>([])
      let steps = LockIsolated<[TransferEvent]>([])
      let empty = graph([])
      let work = work(
        zip, sent: sent,
        hosted: .init(
          host: { _ in "build-box" }, graph: { _ in empty },
          deliver: { _, _, _, _ in Issue.record("sent") }))

      let failure = await #expect(throws: HostedTransferError.self) {
        _ = try await work { event in steps.withValue { $0.append(event) } }
      }
      guard case .tooLarge(let kilobytes, "build-box") = failure else {
        Issue.record("unexpected \(String(describing: failure))")
        return
      }
      #expect(kilobytes > 768)
      #expect(failure?.localizedDescription.contains("at most 768 KB") == true)
      #expect(steps.value == [.step(.unpacking), .counted(loops: 2)])
      #expect(sent.value.isEmpty)
    }
  }

  @Test
  func aProjectTheMacRunsIsImportedAsBefore() async throws {
    try await withDirectory { directory in
      let (zip, loops) = try bundle(in: directory)
      let sent = LockIsolated<[DaemonCommand]>([])
      let work = work(
        zip, sent: sent,
        hosted: .init(
          host: { _ in nil },
          graph: { _ in
            Issue.record("asked for the graph")
            throw CancellationError()
          },
          deliver: { _, _, _, _ in Issue.record("delivered") }))
      guard case .landed(let landed) = try await work({ _ in }) else {
        Issue.record("not landed")
        return
      }
      #expect(landed.nodeIDs.count == loops)
      #expect(sent.value.count == 1)
    }
  }

  // MARK: - The daemon's answer

  private func request() throws -> GraphImportRequest {
    try #require(
      GraphImportPlanner.reIdentified(GraphImportRequest(snapshot: graph([node("One")])))
    ).request
  }

  /// Plays graphcoded: the opened graph, then `after` once the import has arrived.
  private func deliver(
    _ request: GraphImportRequest, opened: LoopGraph, after: [DaemonEvent], closes: Bool = false,
    within seconds: TimeInterval = 5
  ) async throws -> [DaemonCommand] {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let far = fds[1]
    let client = DaemonSocketClient(fileDescriptor: fds[0], timeout: seconds)
    defer { client.closeConnection() }
    let received = LockIsolated<[DaemonCommand]>([])
    let daemon = Thread {
      defer { close(far) }
      func read() throws {
        let command = try JSONDecoder().decode(
          DaemonCommand.self, from: FramedMessageIO.readFrame(from: far))
        received.withValue { $0.append(command) }
      }
      func write(_ event: DaemonEvent) throws {
        try FramedMessageIO.writeFrame(JSONEncoder().encode(event), to: far)
      }
      do {
        try read()
        try write(.graphChanged(opened))
        try read()
        for event in after { try write(event) }
        if !closes { try read() }
      } catch {}
    }
    daemon.start()
    try HostedTransfer.deliver(
      request, as: .importNodes(request), toProjectPath: macName, host: "build-box", over: client,
      within: seconds)
    return received.value
  }

  @Test
  func onlyTheLoopsInTheGraphCountAsDone() async throws {
    let request = try request()
    let before = graph([node("Old")])
    var after = before
    for node in request.snapshot.nodes { after.nodes.append(node) }

    let sent = try await deliver(
      request, opened: before, after: [.graphChanged(before), .graphChanged(after)])
    #expect(sent.count == 2)

    // A retry after a lost answer finds them there and sends nothing.
    let again = try await deliver(request, opened: after, after: [])
    #expect(again == [.openProject(path: macName)])
  }

  @Test
  func aRefusalSilenceOrABrokenConnectionIsNeverDone() async throws {
    let request = try request()
    let before = graph([])
    func outcome(_ detail: String) -> HostedTransferError {
      .outcomeUnknown(host: "build-box", detail: detail)
    }
    await #expect(throws: outcome("build-box is offline")) {
      try await deliver(
        request, opened: before, after: [.errorOccurred("build-box is offline")])
    }
    await #expect(throws: outcome("no answer")) {
      try await deliver(
        request, opened: before, after: [.graphChanged(before)], within: 0.5)
    }
    await #expect(throws: outcome("the connection to graphcoded broke")) {
      try await deliver(request, opened: before, after: [], closes: true)
    }
  }
}
