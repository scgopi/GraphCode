import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Export and import for a project its host's own daemon runs: the memory comes from that
/// host, and an import is done only when its loops are in the graph.
@Suite
struct HostedTransferTests {
  private let macName = "ssh://dev@build-box/home/dev/link"
  private let hostName = "/data/widget"

  private struct Host: ProcessRunner {
    var answer: @Sendable (ProcessRequest) throws -> ProcessResult
    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      try answer(request)
    }
  }

  private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("htt-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
  }

  private func handedOver(in directory: URL) throws -> DelegatedProjects {
    let list = DelegatedProjects(directory: directory)
    try list.add(macName: macName)
    try list.recordHostName(hostName, forMacName: macName)
    return list
  }

  // OpenCode carries no conversation, so nothing here dials the made-up host.
  private func node(_ title: String) -> LoopNode {
    LoopNode(
      title: title, loopType: .goalBased, goal: GoalSpec(summary: "g"), backend: .openCode)
  }

  private func graph(_ nodes: [LoopNode], path: String? = nil) -> LoopGraph {
    LoopGraph(
      project: ProjectRef(path: path ?? macName, name: "link"),
      nodes: IdentifiedArray(uniqueElements: nodes))
  }

  /// Runs what the host would run, with `home` as its home folder.
  private func run(_ command: String, home: URL) throws -> ProcessResult {
    let process = Process()
    let output = Pipe()
    let error = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    process.standardOutput = output
    process.standardError = error
    try process.run()
    let written = output.fileHandleForReading.readDataToEndOfFile()
    let complaint = error.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ProcessResult(
      exitCode: process.terminationStatus, standardOutput: written, standardError: complaint)
  }

  private func writeLog(_ data: Data, of nodeID: UUID, home: URL) throws {
    let folder = home.appendingPathComponent(
      String(
        RemoteGraphAccess.memoryDirectory(forProjectPath: hostName, nodeID: nodeID).dropFirst(2)))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try data.write(to: folder.appendingPathComponent(NodeMemory.logFileName))
  }

  // MARK: - Export

  @Test
  func anExportCarriesTheMemoryTheHostHas() async throws {
    try await withDirectory { directory in
      let list = try handedOver(in: directory)
      let nodes = [node("Remembers"), node("New")]
      try writeLog(Data("learned on the host\nand more\n".utf8), of: nodes[0].id, home: directory)
      let answer = try run(
        "echo 'welcome to build-box'; "
          + HostedTransfer.memoryCommand(for: nodes.map(\.id), hostName: hostName),
        home: directory)
      let asked = LockIsolated<[String]>([])
      let host = Host { request in
        asked.setValue(request.arguments)
        return answer
      }
      let persistence = ProjectPersistence(baseDirectory: directory)
      let graph = graph(nodes)

      let some = try await persistence.createExportBundle(
        for: nodes.map(\.id), from: graph, projectPath: macName, progress: { _ in }, list: list,
        runner: host)
      let all = try await persistence.createFullGraphExportBundle(
        for: graph, projectPath: macName, progress: { _ in }, list: list, runner: host)

      let expected = [nodes[0].id.uuidString: ["learned on the host", "and more"]]
      #expect(some?.memoryByNodeID == expected)
      #expect(all.memoryByNodeID == expected)
      #expect(asked.value.last?.contains(SessionBriefing.slug(for: hostName)) == true)
    }
  }

  @Test
  func anExportIsRefusedWhenTheHostsMemoryCannotBeRead() async throws {
    try await withDirectory { directory in
      let list = try handedOver(in: directory)
      let nodes = [node("A")]
      let export = { (answer: ProcessResult) in
        try await ProjectPersistence(baseDirectory: directory).createExportBundle(
          for: nodes.map(\.id), from: graph(nodes), projectPath: macName, progress: { _ in },
          list: list, runner: Host { _ in answer })
      }
      await #expect(
        throws: HostedTransferError.memoryUnreadable(
          host: "build-box", detail: "ssh: connect to host build-box: No route")
      ) {
        _ = try await export(
          ProcessResult(
            exitCode: 255, standardOutput: Data(),
            standardError: Data("ssh: connect to host build-box: No route\n".utf8)))
      }
      await #expect(
        throws: HostedTransferError.memoryUnreadable(
          host: "build-box", detail: "it arrived damaged")
      ) {
        _ = try await export(
          ProcessResult(exitCode: 0, standardOutput: Data(), standardError: Data()))
      }
    }
  }

  @Test
  func aProjectTheMacRunsNeverAsksTheHostForMemory() async throws {
    try await withDirectory { directory in
      let nodes = [node("A")]
      let bundle = try await ProjectPersistence(baseDirectory: directory).createExportBundle(
        for: nodes.map(\.id), from: graph(nodes), projectPath: macName, progress: { _ in },
        list: DelegatedProjects(directory: directory),
        runner: Host { _ in
          Issue.record("asked the host")
          throw ProcessRunnerError.cancelled
        })
      #expect(bundle?.graphSnapshot.nodes.count == 1)
    }
  }

  @Test
  func theHostSendsNoLinkAndNothingTooLarge() async throws {
    try await withDirectory { home in
      let id = UUID()
      let command = HostedTransfer.memoryCommand(for: [id], hostName: hostName)
      try writeLog(Data(count: HostedTransfer.loopMemoryLimit), of: id, home: home)
      let fits = try run(command, home: home)
      #expect(fits.exitCode == 0)
      #expect(HostedTransfer.verified(fits.standardOutput, for: [id]) != nil)

      try writeLog(Data(count: HostedTransfer.loopMemoryLimit + 1), of: id, home: home)
      let large = try run(command, home: home)
      #expect(large.exitCode != 0)
      #expect(String(decoding: large.standardError, as: UTF8.self).contains("too large to export"))

      let secret = home.appendingPathComponent("secret")
      try Data("secret".utf8).write(to: secret)
      let log = home.appendingPathComponent(
        String(RemoteGraphAccess.memoryDirectory(forProjectPath: hostName, nodeID: id).dropFirst(2))
      ).appendingPathComponent(NodeMemory.logFileName)
      try FileManager.default.removeItem(at: log)
      try FileManager.default.createSymbolicLink(at: log, withDestinationURL: secret)
      let link = try run(command, home: home)
      #expect(link.exitCode != 0)
      #expect(link.standardOutput.isEmpty)
    }
  }

  @Test
  func anAnswerThatDoesNotAddUpIsNotUsed() {
    let id = UUID()
    let good = GraphcodeSHA256.hex(Data("a".utf8))
    func line(_ id: String, length: Int = 1, sha256: String) -> String {
      #"graphcode-memory:{"id":"\#(id)","length":\#(length),"sha256":"\#(sha256)","data":"YQ=="}"#
        + "\n"
    }
    func verified(_ text: String) -> [String: [String]]? {
      HostedTransfer.verified(Data(text.utf8), for: [id])
    }
    let right = line(id.uuidString, sha256: good)
    #expect(verified(right) == [id.uuidString: ["a"]])
    #expect(verified(#"graphcode-memory:{"id":"\#(id.uuidString)"}"#) == [:])
    #expect(verified(right + right) == nil)
    #expect(verified(right + line(UUID().uuidString, sha256: good)) == nil)
    #expect(verified(line("../\(id.uuidString)", sha256: good)) == nil)
    #expect(verified(line(id.uuidString, length: 2, sha256: good)) == nil)
    #expect(verified(line(id.uuidString, sha256: String(repeating: "0", count: 64))) == nil)
    #expect(verified(#"graphcode-memory:{"id":"\#(id.uuidString)","length":1}"#) == nil)
  }

  @Test
  func theOwnerIsNamedOrRefusedInWords() async throws {
    try await withDirectory { directory in
      let list = DelegatedProjects(directory: directory)
      #expect(try HostedTransfer.owner(ofProjectPath: macName, list: list) == nil)
      try list.add(macName: macName)
      #expect(throws: HostedTransferError.hostNotReady("build-box")) {
        try HostedTransfer.owner(ofProjectPath: macName, list: list)
      }
      try list.recordHostName(hostName, forMacName: macName)
      #expect(try HostedTransfer.owner(ofProjectPath: macName, list: list)?.hostName == hostName)
      try Data("{".utf8).write(to: list.fileURL)
      #expect(throws: HostedTransferError.ownerUnknown) {
        try HostedTransfer.owner(ofProjectPath: macName, list: list)
      }
      #expect(try HostedTransfer.owner(ofProjectPath: "/Users/dev/w", list: list) == nil)
    }
  }

  // MARK: - Import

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
