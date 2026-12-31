import Foundation
import GraphcodeKit

/// The git on this Mac.
enum LocalGit {
  struct Refusal: Error, Equatable, LocalizedError {
    var words: String
    var errorDescription: String? { words }
  }

  /// `GIT_OPTIONAL_LOCKS=0` keeps this read from taking the index lock while the agent
  /// commits in the same folder.
  static func run(_ arguments: [String], in directory: String, input: String? = nil) async throws
    -> String
  {
    try await read("/usr/bin/git", GitLook.plain(arguments, in: directory), input: input)
  }

  /// For `status` and `diff`, which can start more than `run` holds back.
  static func look(_ arguments: [String], in directory: String) async throws -> String {
    try await read("/bin/sh", GitLook.arguments(arguments, in: directory), input: nil)
  }

  private static func read(_ program: String, _ arguments: [String], input: String?) async throws
    -> String
  {
    do {
      return try await start(
        program, arguments,
        environment: GitLook.environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { $1 }, input: input)
    } catch let refusal as Refusal {
      throw SideDiffClient.Failure.git(refusal.words)
    }
  }

  /// For what a person asked for. Nobody is there to answer a prompt for a password, so git
  /// fails instead of waiting for one.
  static func change(
    _ arguments: [String], in directory: String, input: String? = nil, inEnglish: Bool = false
  ) async throws -> String {
    try await start(
      "/usr/bin/git", ["-C", directory] + arguments,
      environment: inEnglish ? quietly.merging(["LC_ALL": "C"]) { $1 } : quietly, input: input)
  }

  static func gitHub(_ arguments: [String], in directory: String, input: String? = nil)
    async throws -> String
  {
    guard GhLocator.isInstalled else {
      throw Refusal(words: "The GitHub command line tool, gh, is not installed.")
    }
    return try await start(
      GhLocator.executablePath, arguments, environment: quietly, directory: directory, input: input
    )
  }

  static func nod(_ program: String, _ arguments: [String], input: String) async throws -> String {
    try await start(program, arguments, environment: [:], input: input)
  }

  /// What another of the system's own tools prints, or nothing when it fails.
  static func read(_ program: String, _ arguments: [String]) async -> String? {
    try? await start(program, arguments, environment: [:])
  }

  private static var quietly: [String: String] {
    var added = [
      "GIT_TERMINAL_PROMPT": "0", "GIT_EDITOR": "true", "GH_PROMPT_DISABLED": "1",
      "NO_COLOR": "1",
    ]
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    // The app starts without the folders where a commit hook finds its tools.
    added["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + path
    if ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"] == nil {
      added["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
    }
    // Never in the test host: this Mac's own Git settings name its keychain and its hooks.
    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
      added["GIT_CONFIG_GLOBAL"] = "/dev/null"
    }
    return added
  }

  private static func start(
    _ program: String, _ arguments: [String], environment: [String: String],
    directory: String? = nil, input: String? = nil
  ) async throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    let output = Pipe()
    let errors = Pipe()
    if let input {
      let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("graphcode-git-\(UUID().uuidString)")
      try Data(input.utf8).write(to: file, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: file) }
      process.standardInput = try FileHandle(forReadingFrom: file)
    } else {
      process.standardInput = FileHandle.nullDevice
    }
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
      let words = message.allSatisfy(\.isWhitespace) ? text : message
      throw Refusal(words: words.trimmingCharacters(in: .whitespacesAndNewlines))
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
