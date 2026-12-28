import Foundation

/// The git on this Mac, asked questions that change nothing.
enum LocalGit {
  /// `GIT_OPTIONAL_LOCKS=0` keeps this read from taking the index lock while the agent
  /// commits in the same folder.
  static func run(_ arguments: [String], in directory: String) async throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", directory] + arguments
    process.environment = ProcessInfo.processInfo.environment.merging(
      ["GIT_OPTIONAL_LOCKS": "0"]) { $1 }
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors
    let (exits, exited) = AsyncStream<Int32>.makeStream()
    process.terminationHandler = {
      exited.yield($0.terminationStatus)
      exited.finish()
    }
    try process.run()
    // Both pipes are emptied while git runs: a full one would stop it from ever ending.
    async let printed = read(output)
    async let complaint = read(errors)
    let (text, message) = await (printed, complaint)
    var status: Int32 = -1
    for await exit in exits { status = exit }
    guard status == 0 else {
      throw SideDiffClient.Failure.git(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return text
  }

  private static func read(_ pipe: Pipe) async -> String {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        continuation.resume(returning: String(decoding: data, as: UTF8.self))
      }
    }
  }
}
