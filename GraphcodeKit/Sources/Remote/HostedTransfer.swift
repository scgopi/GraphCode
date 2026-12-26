import Foundation

public enum HostedTransferError: Error, Equatable, LocalizedError {
  case ownerUnknown
  case hostNotReady(String)
  case memoryUnreadable(host: String, detail: String)
  case tooLarge(kilobytes: Int, host: String)
  case outcomeUnknown(host: String, detail: String)

  public var errorDescription: String? {
    switch self {
    case .ownerUnknown:
      return "GraphCode can't read which projects other machines run, so nothing was transferred."
    case .hostNotReady(let host):
      return "\(host) runs this project and hasn't been connected yet. Try again once it is."
    case .memoryUnreadable(let host, let detail):
      return
        "\(host)'s copy of its loops' memory can't be read, so they weren't exported: \(detail)"
    case .tooLarge(let kilobytes, let host):
      return "With these loops the project would be \(kilobytes) KB. A project that \(host) runs "
        + "takes at most \(HostedTransfer.importLimit / 1024) KB; import fewer loops."
    case .outcomeUnknown(let host, let detail):
      return "\(host) didn't confirm the import, which may still have happened. Look at the "
        + "project before you try again. (\(detail))"
    }
  }
}

/// Export and import for a project its host's own daemon runs.
///
/// That daemon keeps the loops' memory, filed under the project's path there, so the copy on
/// this Mac is from before the handover. And an import reaches it through this Mac's daemon,
/// which can lose the answer: only the loops showing up in the graph count as done.
public enum HostedTransfer {
  static let importLimit = 768 * 1024
  static let loopMemoryLimit = 1024 * 1024
  static let totalMemoryLimit = 16 * 1024 * 1024
  public static let confirmationSeconds: TimeInterval = 30
  private static let marker = "graphcode-memory:"

  /// `nil` for a project this machine runs. Throws until the project's name on the host is
  /// known, since nothing can be read or sent there before.
  public static func owner(
    ofProjectPath projectPath: String, list: DelegatedProjects = DelegatedProjects()
  ) throws -> DelegatedProject? {
    guard RemoteProjectLocation.parse(projectPath: projectPath) != nil else { return nil }
    let macName = ProjectRegistry.canonicalize(projectPath)
    let projects: [DelegatedProject]
    do {
      projects = try list.read()
    } catch {
      throw HostedTransferError.ownerUnknown
    }
    guard let project = projects.first(where: { $0.macName == macName }) else { return nil }
    guard project.hostName != nil else {
      throw HostedTransferError.hostNotReady(displayName(of: project))
    }
    return project
  }

  public static func displayName(of project: DelegatedProject) -> String {
    RemoteProjectLocation.parse(projectPath: project.macName)?.host ?? project.host
  }

  // MARK: - Memory

  private struct Entry: Decodable {
    var id: String
    var length: Int?
    var sha256: String?
    var data: Data?
  }

  static func memoryRequest(
    for nodeIDs: [UUID], of project: DelegatedProject
  ) throws -> ProcessRequest {
    guard let location = RemoteProjectLocation.parse(projectPath: project.macName),
      let hostName = project.hostName
    else { throw HostedTransferError.hostNotReady(displayName(of: project)) }
    let command = memoryCommand(for: nodeIDs, hostName: hostName)
    let argv = location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(command))
    return ProcessRequest(
      executable: URL(fileURLWithPath: argv[0]), arguments: Array(argv.dropFirst()),
      standardInput: Data())
  }

  static func memoryCommand(for nodeIDs: [UUID], hostName: String) -> String {
    let program = """
      import base64
      import hashlib
      import json
      import os
      import stat
      import sys

      each = int(sys.argv[1])
      left = int(sys.argv[2])
      for argument in sys.argv[3:]:
          folder = os.path.expanduser(argument)
          entry = {"id": os.path.basename(folder)}
          try:
              fd = os.open(
                  os.path.join(folder, "\(NodeMemory.logFileName)"),
                  os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
          except FileNotFoundError:
              fd = None
          if fd is not None:
              with os.fdopen(fd, "rb") as log:
                  if not stat.S_ISREG(os.fstat(fd).st_mode):
                      sys.exit("a loop's memory is not a file")
                  data = log.read(each + 1)
              left -= len(data)
              if len(data) > each or left < 0:
                  sys.exit("the loops' memory is too large to export")
              entry["length"] = len(data)
              entry["sha256"] = hashlib.sha256(data).hexdigest()
              entry["data"] = base64.b64encode(data).decode()
          print("\(marker)" + json.dumps(entry))
      """
    let folders = nodeIDs.map {
      RemoteGraphAccess.memoryDirectory(forProjectPath: hostName, nodeID: $0)
    }
    return
      (["python3", "-c", program, String(loopMemoryLimit), String(totalMemoryLimit)] + folders)
      .map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
  }

  /// Each loop's log on the host, by id. Throws rather than leave one out: a bundle without
  /// it would look like a loop that never learned anything.
  static func memory(
    for nodeIDs: [UUID], of project: DelegatedProject,
    runner: any ProcessRunner = FoundationProcessRunner(),
    timeout: Duration = .seconds(SessionTransplant.remoteExportDeadlineSeconds)
  ) async throws -> [String: [String]] {
    guard !nodeIDs.isEmpty else { return [:] }
    let request = try memoryRequest(for: nodeIDs, of: project)
    let host = displayName(of: project)
    RemoteProjectLocation.prepareControlSocketDirectory()
    let result: ProcessResult
    do {
      result = try await runner.run(request, timeout: timeout)
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw HostedTransferError.memoryUnreadable(host: host, detail: error.localizedDescription)
    }
    guard result.exitCode == 0 else {
      let detail = String(decoding: result.standardError, as: UTF8.self)
        .split(whereSeparator: \.isNewline).last.map(String.init)
      throw HostedTransferError.memoryUnreadable(
        host: host, detail: detail ?? "exit \(result.exitCode)")
    }
    guard let memory = verified(result.standardOutput, for: nodeIDs) else {
      throw HostedTransferError.memoryUnreadable(host: host, detail: "it arrived damaged")
    }
    return memory
  }

  /// A login shell may print lines of its own, so only marked ones are read.
  static func verified(_ output: Data, for nodeIDs: [UUID]) -> [String: [String]]? {
    let prefix = Data(marker.utf8)
    var missing = Set(nodeIDs.map(\.uuidString))
    var total = 0
    var memory: [String: [String]] = [:]
    for line in output.split(separator: UInt8(ascii: "\n")) where line.starts(with: prefix) {
      guard
        let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.dropFirst(prefix.count))),
        missing.remove(entry.id) != nil
      else { return nil }
      guard let data = entry.data else {
        guard entry.length == nil, entry.sha256 == nil else { return nil }
        continue
      }
      total += data.count
      guard data.count == entry.length, data.count <= loopMemoryLimit, total <= totalMemoryLimit,
        GraphcodeSHA256.hex(data) == entry.sha256
      else { return nil }
      let entries = String(decoding: data, as: UTF8.self)
        .split(whereSeparator: \.isNewline).map(String.init)
      if !entries.isEmpty { memory[entry.id] = entries }
    }
    return missing.isEmpty ? memory : nil
  }

  // MARK: - Import

  /// The project as this machine's daemon shows it now.
  static func graph(
    ofProjectPath projectPath: String, over client: DaemonSocketClient
  ) throws -> LoopGraph {
    try client.send(.openProject(path: projectPath))
    let answer = try client.waitForEvent {
      switch $0 {
      case .graphChanged, .errorOccurred: return true
      default: return false
      }
    }
    switch answer {
    case .graphChanged(let graph): return graph
    case .errorOccurred(let message): throw Refused(message: message)
    default: throw Refused(message: "graphcoded did not show the project")
    }
  }

  struct Refused: Error, Equatable, LocalizedError, CustomStringConvertible {
    let message: String
    var errorDescription: String? { message }
    var description: String { message }
  }

  public static func currentGraph(ofProjectPath projectPath: String) async throws -> LoopGraph {
    try await blocking {
      let client = try DaemonSocketClient()
      defer { client.closeConnection() }
      return try graph(ofProjectPath: projectPath, over: client)
    }
  }

  public static func deliver(
    _ request: GraphImportRequest, as command: GraphCommand, toProjectPath projectPath: String,
    host: String
  ) async throws {
    _ = try await blocking {
      let client = try DaemonSocketClient(timeout: confirmationSeconds)
      defer { client.closeConnection() }
      return try deliver(
        request, as: command, toProjectPath: projectPath, host: host, over: client)
    }
  }

  /// The client blocks, which a thread of the cooperative pool must not.
  private static func blocking<Value: Sendable>(
    _ work: @escaping @Sendable () throws -> Value
  ) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(
          with: Result(catching: work).mapError {
            $0 is DaemonSocketClient.ClientError
              ? Refused(message: "graphcoded did not answer.") : $0
          })
      }
    }
  }

  /// Before any conversation is installed on the host: once it is, a refusal comes too late.
  public static func checkSize(
    of request: GraphImportRequest, into graph: LoopGraph, host: String
  ) throws {
    let encoder = JSONEncoder()
    let size = try encoder.encode(request).count + encoder.encode(graph).count
    guard size <= importLimit else {
      throw HostedTransferError.tooLarge(kilobytes: (size + 1023) / 1024, host: host)
    }
  }

  static func holds(_ request: GraphImportRequest, _ graph: LoopGraph) -> Bool {
    request.snapshot.nodes.allSatisfy { graph.containsAtAnyDepth($0.id) }
  }

  /// Sends `command`, which carries `request`, and returns once its loops are in the graph.
  /// Safe to repeat after an unknown outcome: the request's ids are fresh, so a graph that
  /// has them already took it, and refuses it if it arrives late.
  @discardableResult
  public static func deliver(
    _ request: GraphImportRequest, as command: GraphCommand, toProjectPath projectPath: String,
    host: String, over client: DaemonSocketClient,
    within seconds: TimeInterval = confirmationSeconds
  ) throws -> LoopGraph {
    let opened = try graph(ofProjectPath: projectPath, over: client)
    guard !holds(request, opened) else { return opened }
    let deadline = Date().addingTimeInterval(seconds)
    func unknown(_ detail: String) -> HostedTransferError {
      .outcomeUnknown(host: host, detail: detail)
    }
    do {
      try client.send(.graphCommand(projectPath: projectPath, command: command))
      while Date() < deadline {
        switch try client.waitForEvent(matching: { _ in true }, limit: 1) {
        case .graphChanged(let graph) where holds(request, graph): return graph
        case .errorOccurred(let message): throw unknown(message)
        default: continue
        }
      }
    } catch let error as HostedTransferError {
      throw error
    } catch DaemonSocketClient.ClientError.timedOut {
      throw unknown("no answer")
    } catch {
      throw unknown("the connection to graphcoded broke")
    }
    throw unknown("no answer")
  }
}
