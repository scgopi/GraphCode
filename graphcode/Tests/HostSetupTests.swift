import Foundation
import Testing

@testable import GraphcodeKit

private struct HostRunner: ProcessRunner {
  let calls = LockedBox<[ProcessRequest]>([])
  let reply: @Sendable (_ step: String, ProcessRequest) throws -> ProcessResult

  func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
    calls.withValue { $0.append(request) }
    let command = request.arguments.last ?? ""
    let step = command.components(separatedBy: " graphcode-host-setup ").last ?? ""
    return try reply(step, request)
  }
}

private final class LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value
  init(_ value: Value) { stored = value }
  var value: Value { lock.withLock { stored } }
  func withValue(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private struct Files: HostFiles {
  var version = "0.1.92"
  var contents: [String: Data]

  init(_ data: Data = Data("archive".utf8), sum: String? = nil) {
    let name = "graphcode-linux-arm64.tar.gz"
    contents = [
      name: data, "SHA256SUMS": Data("\(sum ?? GraphcodeSHA256.hex(data))  \(name)\n".utf8),
    ]
  }

  func contents(of name: String) async throws -> Data {
    guard let data = contents[name] else { throw HostSetupError.filesUnavailable(name) }
    return data
  }
}

private func answered(_ lines: String, exit: Int32 = 0, error: String = "") -> ProcessResult {
  ProcessResult(
    exitCode: exit, standardOutput: Data(lines.utf8), standardError: Data(error.utf8))
}

private let goodHost = """
  Welcome to the machine
  gc:system=Linux
  gc:machine=aarch64
  gc:glibc=2.39
  gc:missing=
  gc:zmx=/usr/local/bin/zmx
  gc:zmx_works=yes
  gc:sessions=3
  gc:free_kb=9000000
  gc:writable=yes
  gc:systemd=yes
  gc:done=yes
  """

@Suite struct HostSetupTests {
  private let location = RemoteProjectLocation.parse(projectPath: "ssh://dev@host/work")!

  private func refusal(replacing line: String, with other: String) -> HostRefusal? {
    let text = goodHost.replacingOccurrences(of: line, with: other)
    #expect(text != goodHost)
    return HostCheck(HostSetupAnswer(Data(text.utf8))).refusal
  }

  @Test
  func aSupportedHostIsAccepted() {
    let check = HostCheck(HostSetupAnswer(Data(goodHost.utf8)))
    #expect(check.refusal == nil)
    #expect(check.machine == .arm64)
    #expect(check.sessionCount == 3)
  }

  @Test
  func everyUnsupportedHostIsRefusedWithItsReason() {
    #expect(refusal(replacing: "system=Linux", with: "system=Darwin") == .notLinux("Darwin"))
    #expect(refusal(replacing: "aarch64", with: "riscv64") == .unsupportedMachine("riscv64"))
    #expect(refusal(replacing: "glibc=2.39", with: "glibc=") == .glibcMissing)
    #expect(refusal(replacing: "2.39", with: "2.31") == .glibcTooOld("2.31"))
    #expect(refusal(replacing: "2.39", with: "nonsense") == .glibcTooOld("nonsense"))
    #expect(
      refusal(replacing: "missing=", with: "missing=zsh flock") == .missingTools(["zsh", "flock"]))
    #expect(refusal(replacing: "writable=yes", with: "writable=no") == .homeNotWritable)
    #expect(
      refusal(replacing: "9000000", with: "204800") == .diskFull(neededMB: 1000, freeMB: 200))
    #expect(refusal(replacing: "works=yes", with: "works=no") == .zmxBroken("/usr/local/bin/zmx"))
    #expect(
      refusal(replacing: "gc:done", with: "gc:foreign_daemon=12\ngc:done")
        == .foreignDaemon(pid: "12"))
    #expect(
      refusal(replacing: "gc:done", with: "gc:foreign_unit=yes\ngc:done") == .foreignService)
  }

  @Test
  func anEmptyAnswerIsNeverASupportedHost() {
    #expect(HostCheck(HostSetupAnswer(Data())).refusal == .notLinux("unknown"))
  }

  @Test
  func onlyPlainMarkedLinesOfAnAnswerCount() {
    let long = String(repeating: "x", count: 5000)
    let answer = HostSetupAnswer(
      Data("error=no\ngc:Bad Key=1\ngc:detail=a\u{1B}[31mb\u{7}\ngc:zmx=\(long)\ngc:done\n".utf8))
    #expect(answer.values.count == 2)
    #expect(answer["detail"] == "a[31mb")
    #expect(answer["zmx"]?.count == HostSetupAnswer.longestValue)
  }

  @Test
  func installingSendsTheCheckedArchiveAfterTheCheck() async throws {
    let runner = HostRunner { step, _ in
      answered(step.hasPrefix("'check'") ? goodHost : "gc:received=new\ngc:done=yes\n")
    }
    let id = try await RemoteDaemons.$rampOverride.withValue(true) {
      try await HostSetup(location: location, runner: runner).install(Files())
    }
    let sum = GraphcodeSHA256.hex(Data("archive".utf8))
    #expect(id == "0.1.92-\(sum.prefix(8))")
    #expect(runner.calls.value.count == 2)
    #expect(runner.calls.value.last?.standardInput == Data("archive".utf8))
    #expect(
      runner.calls.value.last?.arguments.last?.hasSuffix("'receive' '\(id)' '7' '\(sum)'") == true)
  }

  @Test
  func aRefusedHostOrADamagedArchiveIsSentNothing() async throws {
    let old = HostRunner { _, _ in
      answered(goodHost.replacingOccurrences(of: "2.39", with: "2.31"))
    }
    let good = HostRunner { _, _ in answered(goodHost) }
    await RemoteDaemons.$rampOverride.withValue(true) {
      await #expect(throws: HostSetupError.refused(.glibcTooOld("2.31"))) {
        try await HostSetup(location: location, runner: old).install(Files())
      }
      await #expect(throws: HostSetupError.filesDamaged("graphcode-linux-arm64.tar.gz")) {
        try await HostSetup(location: location, runner: good)
          .install(Files(sum: String(repeating: "0", count: 64)))
      }
    }
    #expect(old.calls.value.count == 1)
    #expect(good.calls.value.count == 1)
  }

  @Test
  func withoutTheRampOnlyRepairAndRemovalReachTheHost() async throws {
    let runner = HostRunner { _, _ in answered("gc:done=yes\n") }
    let setup = HostSetup(location: location, runner: runner)
    try await RemoteDaemons.$rampOverride.withValue(false) {
      await #expect(throws: HostSetupError.notEnabled) { try await setup.check() }
      await #expect(throws: HostSetupError.notEnabled) { try await setup.install(Files()) }
      await #expect(throws: HostSetupError.notEnabled) { try await setup.start("0.1.92-aa") }
      #expect(runner.calls.value.isEmpty)
      _ = try await setup.status()
      try await setup.restart()
      try await setup.remove()
    }
    #expect(runner.calls.value.count == 3)
  }

  /// The Mac's list with the machine of `location` in it, or with another one.
  private func delegated(
    to macName: String = "ssh://dev@host/work", _ body: (DelegatedProjects) async throws -> Void
  ) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("host-update-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let list = DelegatedProjects(directory: folder)
    try list.add(macName: macName)
    try await body(list)
  }

  @Test(arguments: [false, true])
  func aHostThatRunsOurDaemonIsUpdatedWithAndWithoutTheRamp(_ isRampedOn: Bool) async throws {
    let runner = HostRunner { step, _ in
      answered(
        step.hasPrefix("'check'")
          ? goodHost + "\ngc:marked=yes\ngc:healthy=0.1.91-aa\n"
          : "gc:running=new\ngc:done=yes\n")
    }
    let sum = GraphcodeSHA256.hex(Data("archive".utf8))
    let id = "0.1.92-\(sum.prefix(8))"
    try await delegated { list in
      let answer = try await RemoteDaemons.$rampOverride.withValue(isRampedOn) {
        try await HostSetup(location: location, runner: runner).update(
          to: Files(), listed: list, replacing: "0.1.91-aa")
      }
      #expect(answer["running"] == "new")
    }
    let steps = runner.calls.value.compactMap {
      $0.arguments.last?.components(separatedBy: " graphcode-host-setup ").last
    }
    #expect(
      steps == [
        "'check'", "'receive' '\(id)' '7' '\(sum)' 'update'",
        "'start' '\(id)' 'update' '0.1.91-aa'",
      ])
  }

  @Test(arguments: ["", "\ngc:healthy=0.1.91-aa\ngc:marked=no", "\ngc:marked=yes\ngc:healthy="])
  func anUpdateSendsNothingToAHostWithoutOurDaemon(_ status: String) async throws {
    let runner = HostRunner { _, _ in answered(goodHost + status + "\n") }
    try await delegated { list in
      _ = await RemoteDaemons.$rampOverride.withValue(false) {
        await #expect(throws: HostSetupError.nothingToUpdate) {
          try await HostSetup(location: location, runner: runner).update(to: Files(), listed: list)
        }
      }
    }
    #expect(runner.calls.value.count == 1)
    #expect(runner.calls.value.first?.arguments.last?.hasSuffix("'check'") == true)
  }

  @Test
  func anUpdateOfAHostThatIsNotInTheListNeverReachesIt() async throws {
    let runner = HostRunner { _, _ in answered(goodHost) }
    let setup = HostSetup(location: location, runner: runner)
    for isRampedOn in [false, true] {
      try await delegated(to: "ssh://dev@another/work") { list in
        await RemoteDaemons.$rampOverride.withValue(isRampedOn) {
          await #expect(throws: HostSetupError.notListed) {
            try await setup.update(to: Files(), listed: list)
          }
          try? Data("damaged".utf8).write(to: list.fileURL)
          await #expect(throws: HostSetupError.notListed) {
            try await setup.update(to: Files(), listed: list)
          }
        }
      }
    }
    #expect(runner.calls.value.isEmpty)
  }

  @Test
  func anUpdateStopsWhenTheHostLeavesTheListMeanwhile() async throws {
    try await delegated { list in
      let runner = HostRunner { _, _ in
        try list.remove(macName: "ssh://dev@host/work")
        return answered(goodHost + "\ngc:marked=yes\ngc:healthy=0.1.91-aa\n")
      }
      await #expect(throws: HostSetupError.notListed) {
        try await HostSetup(location: location, runner: runner).update(to: Files(), listed: list)
      }
      #expect(runner.calls.value.count == 1)
    }
  }

  @Test
  func withoutTheRampOnlyTheNumberOfTheSameOwnerCanChange() async throws {
    let attempt = UUID()
    let runner = HostRunner { step, _ in
      // As the real script does for a project of the Mac with number 3.
      switch step {
      case "'raise' '/work' 'mac' '3' '\(attempt.uuidString)'",
        "'own' '/work' 'mac' '3' '\(attempt.uuidString)'":
        return answered(
          "gc:number=4\ngc:owner=mac\ngc:path=/work\ngc:by=\(attempt.uuidString)\ngc:done=yes\n")
      default:
        return answered(
          "gc:number=3\ngc:owner=mac\ngc:path=/work\ngc:error=owner-changed\n", exit: 1)
      }
    }
    let setup = HostSetup(location: location, runner: runner)
    try await RemoteDaemons.$rampOverride.withValue(false) {
      await #expect(throws: HostSetupError.notEnabled) {
        try await setup.setOwner(.host, expecting: 3, attempt: attempt)
      }
      #expect(runner.calls.value.isEmpty)
      await #expect(throws: HostSetupError.self) {
        try await setup.raiseNumber(of: .host, expecting: 3, attempt: attempt)
      }
      #expect(
        runner.calls.value.last?.arguments.last?.hasSuffix(
          "'raise' '/work' 'host' '3' '\(attempt.uuidString)'") == true)
      let raised = try await setup.raiseNumber(of: .mac, expecting: 3, attempt: attempt)
      #expect(raised.owner == .mac)
      #expect(raised.number == 4)
      #expect(raised.attempt == attempt)
      let taken = try await setup.setOwner(.mac, expecting: 3, attempt: attempt)
      #expect(taken == raised)
    }
  }

  @Test
  func aCodespaceIsNeverDialed() async throws {
    let runner = HostRunner { _, _ in answered(goodHost) }
    let codespace = try #require(
      RemoteProjectLocation.parse(projectPath: "codespace://name/workspaces/repo"))
    await RemoteDaemons.$rampOverride.withValue(true) {
      await #expect(throws: HostSetupError.codespace) {
        try await HostSetup(location: codespace, runner: runner).check()
      }
    }
    #expect(runner.calls.value.isEmpty)
  }

  @Test
  func aFailedStepKeepsWhatTheHostSaid() throws {
    #expect(throws: HostSetupError.unreachable("ssh: no route")) {
      try HostSetup.answer(from: answered("", exit: 255, error: "x\nssh: no route\n"))
    }
    // Exit 0 without the last line: the connection ended before the script did.
    #expect(throws: HostSetupError.self) {
      try HostSetup.answer(from: answered("gc:system=Linux\n"))
    }
    do {
      _ = try HostSetup.answer(
        from: answered("gc:sessions=4\ngc:error=went-back\ngc:detail=no\n", exit: 1))
      Issue.record("a failed step must throw")
    } catch HostSetupError.failed(let failure) {
      #expect(failure.code == "went-back")
      #expect(failure.answer?["sessions"] == "4")
      #expect(failure.explanation.contains("back on the one before"))
    }
  }

  @Test
  func releaseAddressesFollowTheTagsAndRefuseOtherVersions() {
    let name = "SHA256SUMS"
    let base = "https://github.com/scgopi/GraphCode/releases/download"
    #expect(
      ReleaseHostFiles.url(of: name, version: "0.1.92")?.absoluteString
        == "\(base)/v0.1.92/\(name)")
    #expect(
      ReleaseHostFiles.url(of: name, version: "0.1.92-beta1")?.absoluteString
        == "\(base)/0.1.92-beta1/\(name)")
    #expect(ReleaseHostFiles.url(of: name, version: "unversioned") == nil)
    #expect(ReleaseHostFiles.url(of: name, version: "1/../../x") == nil)
  }

  /// The tests run inside the app, which has its version from the same place as `graphcoded`.
  @Test
  func thisBuildTakesTheLinuxFilesFromItsOwnRelease() throws {
    let version = try #require(
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    #expect(DaemonIdentity.version == version)
    let files = try #require(HandoverDirector.ownFiles(environment: [:]) as? HostFileCache)
    #expect(files.version == version)
    let tag = version.contains("-") ? version : "v\(version)"
    #expect(
      ReleaseHostFiles.url(of: "SHA256SUMS", version: files.version)?.absoluteString
        == "https://github.com/scgopi/GraphCode/releases/download/\(tag)/SHA256SUMS")
  }

  @Test
  func aReleaseWithoutTheFilesSaysSo() async {
    let runner = HostRunner { _, request in
      #expect(request.arguments.first == "-q")
      #expect(request.arguments.contains("=https"))
      return answered("", exit: 22, error: "curl: (22) 404")
    }
    await #expect(
      throws: HostSetupError.filesUnavailable("release 0.1.92 has no SHA256SUMS")
    ) {
      try await ReleaseHostFiles(version: "0.1.92", runner: runner).contents(of: "SHA256SUMS")
    }
  }

  @Test
  func theScriptIsValidShell() throws {
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = ["-n", "-c", HostSetupScript.source]
    try shell.run()
    shell.waitUntilExit()
    #expect(shell.terminationStatus == 0)
    #expect(HostSetupScript.command(["start", "a'b"]).hasSuffix("'start' 'a'\\''b'"))
  }
}
