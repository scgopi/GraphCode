import Foundation
import Testing

@testable import GraphcodeKit

/// How GraphCode Nod gets to a host, up to the setup script, which is a stand-in here.
/// `Tools/linux/tests/host-setup.test.sh` runs the real one.
@Suite struct HostNodTests {
  private struct Runner: ProcessRunner {
    let calls = Calls()
    var refusing = ""

    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      let step =
        (request.arguments.last ?? "").components(separatedBy: " graphcode-host-setup ").last ?? ""
      calls.add(step.replacingOccurrences(of: "'", with: ""), request.standardInput ?? Data())
      if !refusing.isEmpty, step.hasPrefix("'\(refusing)'") {
        return .init(
          exitCode: 1, standardOutput: Data("gc:error=nod-disk-full\n".utf8), standardError: Data())
      }
      let lines = """
        gc:system=Linux
        gc:machine=aarch64
        gc:glibc=2.39
        gc:free_kb=9000000
        gc:writable=yes
        gc:marked=yes
        gc:healthy=0.1.91-aaaaaaaa
        gc:done=yes

        """
      return .init(exitCode: 0, standardOutput: Data(lines.utf8), standardError: Data())
    }
  }

  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [(step: String, input: Data)] = []
    func add(_ step: String, _ input: Data) { lock.withLock { made.append((step, input)) } }
    var all: [(step: String, input: Data)] { lock.withLock { made } }
    var names: [String] { all.map { String($0.step.prefix { $0 != " " }) } }
  }

  private struct Files: HostFiles {
    let version = "0.1.92"
    var hasNod = true
    var nodSum = GraphcodeSHA256.hex(Data("nod".utf8))
    let asked = Calls()

    func contents(of name: String) async throws -> Data {
      asked.add(name, Data())
      switch name {
      case "graphcode-linux-arm64.tar.gz": return Data("archive".utf8)
      case "SHA256SUMS":
        return Data(
          "\(GraphcodeSHA256.hex(Data("archive".utf8)))  graphcode-linux-arm64.tar.gz\n".utf8)
      case "SHA256SUMS-nod" where hasNod:
        return Data("\(nodSum)  graphcode-nod-linux-arm64.tar.gz\n".utf8)
      case "graphcode-nod-linux-arm64.tar.gz" where hasNod: return Data("nod".utf8)
      default: throw HostSetupError.filesUnavailable("release \(version) has no \(name)")
      }
    }
  }

  private let location = RemoteProjectLocation.parse(projectPath: "ssh://dev@box/work")!

  private func withList(_ body: (URL, DelegatedProjects) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("host-nod-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let list = DelegatedProjects(directory: folder)
    try list.add(macName: "ssh://dev@box/work")
    try await body(folder, list)
  }

  @Test func anUpdateBringsNodBeforeTheNewVersionStarts() async throws {
    try await withList { _, list in
      let runner = Runner()
      try await NodRuntimeLocator.$rampHere.withValue(true) {
        _ = try await HostSetup(location: location, runner: runner)
          .update(to: Files(), listed: list)
      }
      #expect(runner.calls.names == ["check", "receive", "check", "receive-nod", "start"])
      let sent = try #require(runner.calls.all.first { $0.step.hasPrefix("receive-nod") })
      let id = "0.1.92-\(GraphcodeSHA256.hex(Data("archive".utf8)).prefix(8))"
      #expect(sent.step == "receive-nod \(id) 3 \(GraphcodeSHA256.hex(Data("nod".utf8))) update")
      #expect(sent.input == Data("nod".utf8))
    }
  }

  @Test func withNodOffAnUpdateIsWhatItWas() async throws {
    try await withList { _, list in
      let runner = Runner()
      let files = Files()
      try await NodRuntimeLocator.$rampHere.withValue(false) {
        let setup = HostSetup(location: location, runner: runner)
        _ = try await setup.update(to: files, listed: list)
        #expect(try await setup.addNod(from: files, to: "0.1.92-aaaaaaaa", listed: list) == false)
      }
      #expect(runner.calls.names == ["check", "receive", "start"])
      #expect(files.asked.names == ["SHA256SUMS", "graphcode-linux-arm64.tar.gz"])
    }
  }

  @Test func anUpdateGoesOnWithoutNodsFiles() async throws {
    try await withList { _, list in
      for (files, refusing) in [
        (Files(hasNod: false), ""), (Files(nodSum: String(repeating: "0", count: 64)), ""),
        (Files(), "receive-nod"),
      ] {
        let runner = Runner(refusing: refusing)
        try await NodRuntimeLocator.$rampHere.withValue(true) {
          _ = try await HostSetup(location: location, runner: runner)
            .update(to: files, listed: list)
        }
        #expect(runner.calls.names.last == "start")
        #expect(runner.calls.names.contains("receive-nod") == !refusing.isEmpty)
      }
    }
  }

  // MARK: - Trying again

  private actor Attempts {
    private var answers: [HostNodSupplier.Attempt]
    private(set) var made = 0
    init(_ answers: [HostNodSupplier.Attempt]) { self.answers = answers }
    func next() -> HostNodSupplier.Attempt {
      made += 1
      return answers.isEmpty ? .ended(nil) : answers.removeFirst()
    }
  }

  private func supplier(_ folder: URL, _ attempts: Attempts) -> HostNodSupplier {
    HostNodSupplier(
      version: "0.1.92", directory: folder,
      timing: .init(
        look: .milliseconds(20), firstPause: .milliseconds(300), longestPause: .milliseconds(300)),
      attempt: { _ in await attempts.next() })
  }

  private func settles(_ isDone: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
      if await isDone() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  @Test func aFailureIsWrittenDownAndTriedAgain() async throws {
    try await withList { folder, _ in
      try await NodRuntimeLocator.$rampHere.withValue(true) {
        let host = DelegatedProjects.host(of: location)
        let attempts = Attempts([
          .waits, .ended(HostSetupError.failed(.init(code: "nod-disk-full"))),
        ])
        let supplier = supplier(folder, attempts)
        await supplier.answered(host, version: "0.1.92")
        #expect(
          await settles {
            HostNodNotes.read(in: folder).hosts[host]?.problem?.contains("disk space") == true
          })
        #expect(
          await settles {
            HostNodNotes.read(in: folder).hosts[host] == .init(version: "0.1.92", problem: nil)
          })
        #expect(await attempts.made == 3)
        await supplier.answered(host, version: "0.1.92")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await attempts.made == 3)
      }
    }
  }

  @Test func noHostIsAskedWhileNodIsOffOrForAnotherVersion() async throws {
    try await withList { folder, _ in
      let host = DelegatedProjects.host(of: location)
      let attempts = Attempts([])
      let supplier = supplier(folder, attempts)
      await NodRuntimeLocator.$rampHere.withValue(false) {
        await supplier.answered(host, version: "0.1.92")
      }
      try await NodRuntimeLocator.$rampHere.withValue(true) {
        await supplier.answered(host, version: "0.1.91")
        await supplier.look()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await attempts.made == 0)
        await supplier.answered(host, version: "0.1.92")
        #expect(await settles { await attempts.made == 1 })
      }
    }
  }

  @Test func aHostRunsTheNodBesideItsDaemon() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("host-nod-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let nod = folder.appendingPathComponent("current/nod", isDirectory: true)
    try FileManager.default.createDirectory(at: nod, withIntermediateDirectories: true)
    #expect(NodRuntimeLocator.binaryOnHost(in: folder) == nil)
    let file = nod.appendingPathComponent("graphcode-nod")
    try Data().write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    #expect(NodRuntimeLocator.binaryOnHost(in: folder)?.path == file.path)

    // Its daemon compares the chats with this one, and not with what a Mac's app installs.
    try Data().write(to: RemoteDaemons.hostMark(in: folder))
    NodRuntimeLocator.$rampHere.withValue(true) {
      #expect(NodRuntimeLocator.daemonBinaryURL(in: folder)?.path == file.path)
    }
  }
}
