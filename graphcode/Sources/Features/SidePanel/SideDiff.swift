import Dependencies
import Foundation

/// One file of a change, as `git diff` prints it.
struct SideDiffFile: Equatable, Identifiable, Sendable {
  enum Status: Equatable, Sendable {
    case added, deleted, modified
    case renamed(from: String)
  }

  struct Line: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable { case context, added, removed }

    var id: Int
    var kind: Kind
    var old: Int?
    var new: Int?
    var text: String
  }

  struct Hunk: Equatable, Identifiable, Sendable {
    var header: String
    var lines: [Line]

    /// Lines are numbered through the whole file, so the first one is unique.
    var id: Int { lines.first?.id ?? -1 }
  }

  var path: String
  var status: Status = .modified
  var isBinary = false
  var hunks: [Hunk] = []

  var id: String { path }
  var added: Int { count(.added) }
  var removed: Int { count(.removed) }

  private func count(_ kind: Line.Kind) -> Int {
    hunks.reduce(0) { $0 + $1.lines.count { $0.kind == kind } }
  }
}

/// Reads unified diffs. A hunk ends when its header's line counts are used up, since a removed
/// line can itself look like a file header (`--- `).
enum SideDiffParser {
  static func files(from diff: String) -> [SideDiffFile] {
    var files: [SideDiffFile] = []
    var file: SideDiffFile?
    var oldLeft = 0
    var newLeft = 0
    var old = 0
    var new = 0
    var nextLine = 0

    for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = raw.hasSuffix("\r") ? raw.dropLast() : raw
      if oldLeft > 0 || newLeft > 0, var current = file, !current.hunks.isEmpty {
        guard let marker = line.first else { continue }
        let text = String(line.dropFirst())
        var parsed = SideDiffFile.Line(id: nextLine, kind: .context, text: text)
        switch marker {
        case "+":
          parsed.kind = .added
          parsed.new = new
        case "-":
          parsed.kind = .removed
          parsed.old = old
        case "\\":
          continue
        default:
          parsed.old = old
          parsed.new = new
        }
        if parsed.old != nil {
          old += 1
          oldLeft -= 1
        }
        if parsed.new != nil {
          new += 1
          newLeft -= 1
        }
        nextLine += 1
        current.hunks[current.hunks.count - 1].lines.append(parsed)
        file = current
        continue
      }
      if line.hasPrefix("diff --git ") {
        if let file { files.append(file) }
        file = SideDiffFile(path: fallbackPath(line))
        nextLine = 0
      } else if line.hasPrefix("@@ "), let range = hunkRange(line) {
        (old, oldLeft) = (range.old.start, range.old.count)
        (new, newLeft) = (range.new.start, range.new.count)
        file?.hunks.append(.init(header: String(line), lines: []))
      } else {
        apply(header: line, to: &file)
      }
    }
    if let file { files.append(file) }
    return files
  }

  private static func apply(header line: Substring, to file: inout SideDiffFile?) {
    if line.hasPrefix("new file mode") {
      file?.status = .added
    } else if line.hasPrefix("deleted file mode") {
      file?.status = .deleted
    } else if line.hasPrefix("rename from ") {
      file?.status = .renamed(from: unquoted(line.dropFirst(12)))
    } else if line.hasPrefix("rename to ") {
      file?.path = unquoted(line.dropFirst(10))
    } else if line.hasPrefix("+++ "), let path = path(in: line, prefix: "b/") {
      file?.path = path
    } else if line.hasPrefix("--- "), file?.status == .deleted,
      let path = path(in: line, prefix: "a/")
    {
      file?.path = path
    } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
      file?.isBinary = true
    }
  }

  private static func path(in line: Substring, prefix: String) -> String? {
    let name = unquoted(line.dropFirst(4))
    return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : nil
  }

  /// Git ends a name holding spaces with a tab, and quotes one holding a quote or a tab.
  private static func unquoted(_ name: Substring) -> String {
    var name = name
    if name.last == "\t" { name = name.dropLast() }
    guard name.count > 1, name.first == "\"", name.last == "\"" else { return String(name) }
    return name.dropFirst().dropLast()
      .replacingOccurrences(of: "\\\"", with: "\"")
      .replacingOccurrences(of: "\\t", with: "\t")
      .replacingOccurrences(of: "\\\\", with: "\\")
  }

  /// `diff --git a/x b/x`: the only name a mode change or an empty or binary file has.
  private static func fallbackPath(_ line: Substring) -> String {
    let names = line.dropFirst("diff --git ".count)
    guard let split = names.range(of: " b/", options: .backwards) else { return String(names) }
    return String(names[split.upperBound...]).trimmingCharacters(in: ["\""])
  }

  private struct Span {
    var start: Int
    var count: Int

    init?(_ text: Substring) {
      let numbers = text.dropFirst().split(separator: ",").compactMap { Int($0) }
      guard let first = numbers.first else { return nil }
      start = first
      count = numbers.count > 1 ? numbers[1] : 1
    }
  }

  private static func hunkRange(_ line: Substring) -> (old: Span, new: Span)? {
    let parts = line.split(separator: " ")
    guard parts.count > 2, let old = Span(parts[1]), let new = Span(parts[2]) else { return nil }
    return (old, new)
  }
}

/// What a loop's folder holds that its base does not.
struct SideDiffClient: Sendable {
  enum Base: String, CaseIterable, Equatable, Sendable {
    /// Not committed yet, new files included.
    case uncommitted = "Uncommitted"
    /// Everything since the branch left the default branch.
    case branch = "Whole branch"
  }

  enum Failure: Error, Equatable, LocalizedError {
    case notARepository
    case noDefaultBranch
    case git(String)

    var errorDescription: String? {
      switch self {
      case .notARepository: return "This folder is not a git repository."
      case .noDefaultBranch: return "This repository has no main or master branch to compare with."
      case .git(let message): return message
      }
    }
  }

  var load: @Sendable (_ directory: String, _ base: Base) async throws -> [SideDiffFile]
}

extension SideDiffClient: DependencyKey {
  static let untrackedFileLimit = 200
  static let untrackedByteLimit = 256 * 1024
  private static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  static let liveValue = SideDiffClient { directory, base in
    guard let root = try? await git(["rev-parse", "--show-toplevel"], in: directory) else {
      throw Failure.notARepository
    }
    let top = root.trimmingCharacters(in: .newlines)
    let start = try await startPoint(base, in: top)
    let diff = try await git(
      [
        "-c", "core.quotepath=off", "diff", "--no-ext-diff", "--no-textconv", "--no-color",
        "--src-prefix=a/", "--dst-prefix=b/", "-M", start, "--",
      ], in: top)
    let names = try await git(["ls-files", "--others", "--exclude-standard", "-z"], in: top)
    let untracked = names.split(separator: "\0").prefix(untrackedFileLimit).map {
      newFile(String($0), in: top)
    }
    return (SideDiffParser.files(from: diff) + untracked)
      .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
  }

  static let testValue = SideDiffClient { _, _ in [] }

  private static func startPoint(_ base: Base, in directory: String) async throws -> String {
    guard (try? await git(["rev-parse", "--verify", "-q", "HEAD"], in: directory)) != nil else {
      return emptyTree
    }
    guard base == .branch else { return "HEAD" }
    for name in ["origin/HEAD", "origin/main", "origin/master", "main", "master"] {
      if let found = try? await git(["merge-base", "HEAD", name], in: directory) {
        return found.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    throw Failure.noDefaultBranch
  }

  static func newFile(_ path: String, in directory: String) -> SideDiffFile {
    var file = SideDiffFile(path: path, status: .added)
    let url = URL(fileURLWithPath: directory).appendingPathComponent(path)
    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values?.isRegularFile == true, (values?.fileSize ?? .max) <= untrackedByteLimit,
      let data = try? Data(contentsOf: url), !data.contains(0),
      let text = String(data: data, encoding: .utf8)
    else {
      file.isBinary = true
      return file
    }
    var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    if lines.last?.isEmpty == true { lines.removeLast() }
    guard !lines.isEmpty else { return file }
    file.hunks = [
      .init(
        header: "@@ -0,0 +1,\(lines.count) @@",
        lines: lines.enumerated().map { index, line in
          .init(id: index, kind: .added, new: index + 1, text: String(line))
        })
    ]
    return file
  }

  /// `GIT_OPTIONAL_LOCKS=0` keeps this read from taking the index lock while the agent
  /// commits in the same folder.
  private static func git(_ arguments: [String], in directory: String) async throws -> String {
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
      throw Failure.git(message.trimmingCharacters(in: .whitespacesAndNewlines))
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

extension DependencyValues {
  var sideDiffClient: SideDiffClient {
    get { self[SideDiffClient.self] }
    set { self[SideDiffClient.self] = newValue }
  }
}
