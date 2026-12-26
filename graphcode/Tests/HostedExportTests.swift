import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// Exporting a project its host's own daemon runs: the loops' memory comes from that host.
@Suite
struct HostedExportTests: HostedTransferTesting {
  private let hostName = "/data/widget"

  private struct Host: ProcessRunner {
    var answer: @Sendable (ProcessRequest) throws -> ProcessResult
    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      try answer(request)
    }
  }

  private func handedOver(in directory: URL) throws -> DelegatedProjects {
    let list = DelegatedProjects(directory: directory)
    try list.add(macName: macName)
    try list.recordHostName(hostName, forMacName: macName)
    return list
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
}
