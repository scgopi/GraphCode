import Foundation
import GraphcodeKit

/// Asks each provider's own SDK which models there are and on which levels they think, and
/// merges that into `NodModelCatalog`. The last answers are cached, so pickers have them from
/// launch rather than after a network round trip.
enum NodModelDiscovery {
  private struct Listing: Decodable { var planLeft: [NodPlanLeft]? }

  static var cacheFile: URL { NodRuntimeLocator.copilotModelsFile }
  /// No answer in this time is no answer: a menu is waiting for it.
  static let limit: Duration = .seconds(20)

  static func models(from data: Data) -> [NodModel] { NodModelCatalog.listedModels(from: data) }

  static func plan(from data: Data) -> [NodPlanLeft] {
    (try? NodProtocol.makeDecoder().decode(Listing.self, from: data))?.planLeft ?? []
  }

  /// In the background; a failure leaves the cache as is.
  static func refresh() {
    Task.detached(priority: .utility) { await refreshCopilot() }
  }

  /// What is left of the person's Copilot plan, or `nil` when Copilot did not answer.
  @discardableResult
  static func refreshCopilot() async -> [NodPlanLeft]? {
    guard let data = await listing(of: .copilotSDK) else { return nil }
    let found = models(from: data)
    if !found.isEmpty {
      save(data, to: cacheFile)
      NodNewModels.remember(found)
      await MainActor.run {
        NodModelCatalog.discoveredCopilotModels = found
        NodModelCatalog.unavailableCopilotModels = NodModelCatalog.unavailableModels(from: data)
      }
    }
    return plan(from: data)
  }

  /// Claude Code ships with the runtime, so its models change only when that does.
  static func refreshClaude() async {
    guard let binary = NodRuntimeLocator.binaryURL() else { return }
    await refreshClaude(from: binary, into: NodRuntimeLocator.claudeModelsFile) {
      await listing(of: .claudeAgentSDK)
    }
  }

  static func refreshClaude(
    from binary: URL, into file: URL, ask: () async -> Data?
  ) async {
    let writer = file.appendingPathExtension("runtime")
    guard let runtime = stamp(of: binary),
      !FileManager.default.fileExists(atPath: file.path)
        || (try? String(contentsOf: writer, encoding: .utf8)) != runtime,
      let data = await ask()
    else { return }
    let found = models(from: data)
    guard !found.isEmpty else { return }
    save(data, to: file)
    save(Data(runtime.utf8), to: writer)
    await MainActor.run { NodModelCatalog.discoveredClaudeModels = found }
  }

  /// Which runtime wrote a list. Its age alone says nothing: an update can bring a runtime that
  /// was built before the list was written.
  private static func stamp(of binary: URL) -> String? {
    guard
      let attributes = try? FileManager.default.attributesOfItem(
        atPath: binary.resolvingSymlinksInPath().path),
      let size = attributes[.size] as? Int, let built = attributes[.modificationDate] as? Date
    else { return nil }
    return "\(size) \(built.timeIntervalSince1970)"
  }

  private static func listing(of engine: NodEngine) async -> Data? {
    guard let binary = NodRuntimeLocator.binaryURL() else { return nil }
    return await output(of: binary, ["--list-models", "--engine", engine.rawValue], limit: limit)
  }

  private static func save(_ data: Data, to file: URL) {
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }

  static func output(of executable: URL, _ arguments: [String], limit: Duration? = nil) async
    -> Data?
  {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    // Read while it runs: a long list fills the pipe, and the process would never end.
    let read = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
    let status: Int32? = await withCheckedContinuation { continuation in
      process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
      do {
        try process.run()
        guard let limit else { return }
        Task.detached {
          try? await Task.sleep(for: limit)
          if process.isRunning { process.terminate() }
        }
      } catch {
        process.terminationHandler = nil
        try? output.fileHandleForWriting.close()
        continuation.resume(returning: nil)
      }
    }
    let data = await read.value
    return status == 0 ? data : nil
  }
}
