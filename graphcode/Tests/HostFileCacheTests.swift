import Foundation
import Testing

@testable import GraphcodeKit

/// Stands in for ssh and curl. A download can be held until the test lets it go.
private final class FakeRunner: ProcessRunner, @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [String] = []
  private var scripts: [String] = []
  private var running = 0
  private var most = 0
  private var held: Set<String> = []
  private var broken: Set<String> = []
  private var slow = false
  private var machine = "aarch64"
  private var system = "Linux"
  private var sshExit: Int32 = 0

  static let archives = [
    "graphcode-linux-arm64.tar.gz": Data("for arm".utf8),
    "graphcode-linux-x86_64.tar.gz": Data("for intel".utf8),
  ]
  static let arm = "graphcode-linux-arm64.tar.gz"
  static let intel = "graphcode-linux-x86_64.tar.gz"

  var asked: Int { lock.withLock { requests.filter { $0 == "ssh" }.count } }
  var all: [String] { lock.withLock { requests } }
  /// What ssh was to run.
  var commands: [String] { lock.withLock { scripts } }
  var mostAtOnce: Int { lock.withLock { most } }
  func downloads(_ name: String) -> Int { lock.withLock { requests.filter { $0 == name }.count } }
  func host(_ system: String, _ machine: String, exit: Int32 = 0) {
    lock.withLock {
      self.system = system
      self.machine = machine
      sshExit = exit
    }
  }
  func hold(_ name: String) { lock.withLock { _ = held.insert(name) } }
  func letGo(_ name: String) { lock.withLock { _ = held.remove(name) } }
  func breakDown(_ name: String, _ isBroken: Bool = true) {
    lock.withLock { if isBroken { broken.insert(name) } else { broken.remove(name) } }
  }

  func isSlow(_ isSlow: Bool) { lock.withLock { slow = isSlow } }

  func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
    guard request.executable.lastPathComponent == "curl" else {
      return lock.withLock {
        requests.append("ssh")
        scripts.append(request.arguments.last ?? "")
        return ProcessResult(
          exitCode: sshExit,
          standardOutput: Data(
            "Welcome\ngc:system=\(system)\ngc:machine=\(machine)\ngc:done=yes\n".utf8),
          standardError: Data("ssh: connect to host secret-host: refused".utf8))
      }
    }
    let name = String(request.arguments.last?.split(separator: "/").last ?? "")
    let isArchive = Self.archives[name] != nil
    lock.withLock {
      requests.append(name)
      if isArchive {
        running += 1
        most = max(most, running)
      }
    }
    defer { if isArchive { lock.withLock { running -= 1 } } }
    while lock.withLock({ held.contains(name) }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    try Task.checkCancellation()
    if lock.withLock({ broken.contains(name) }) {
      return ProcessResult(
        exitCode: 5, standardOutput: Data(),
        standardError: Data("curl: (5) Could not resolve proxy: secret-proxy".utf8))
    }
    if isArchive, lock.withLock({ slow }) {
      return ProcessResult(
        exitCode: 28, standardOutput: Data("for".utf8),
        standardError: Data(
          "curl: (28) Operation timed out after 600001 milliseconds with 3 out of 7 bytes received"
            .utf8))
    }
    let sums = Self.archives.map { "\(GraphcodeSHA256.hex($1))  \($0)\n" }.joined()
    return ProcessResult(
      exitCode: 0, standardOutput: Self.archives[name] ?? Data(sums.utf8), standardError: Data())
  }
}

private final class Clock: @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date()
  var now: Date { lock.withLock { date } }
  func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

private final class Lines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  var all: [String] { lock.withLock { lines } }
  func add(_ fields: [(String, String)]) {
    let line = fields.map { "\($0)=\($1)" }.joined(separator: " ")
    lock.withLock { lines.append(line) }
  }
}

private struct World {
  let support: URL
  let runner = FakeRunner()
  let clock = Clock()
  let lines = Lines()
  let location = RemoteProjectLocation.parse(projectPath: "ssh://dev@secret-host/work")!

  init() throws {
    support = FileManager.default.temporaryDirectory
      .appendingPathComponent("host-files-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
  }

  var folder: URL { support.appendingPathComponent("linux-files", isDirectory: true) }
  var names: [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
  }

  func cache(
    _ version: String = "0.1.92", settling: Duration = .zero, free: Int64? = 5_000_000_000
  ) -> HostFileCache {
    HostFileCache(
      version: version, supportDirectory: support, runner: runner, settling: settling,
      now: { [clock] in clock.now }, freeBytes: { free }, log: { [lines] in lines.add($0) })
  }

  static func name(_ machine: String = "arm64", _ version: String = "0.1.92") -> String {
    let data = FakeRunner.archives["graphcode-linux-\(machine).tar.gz"]!
    return "graphcode-linux-\(machine)-\(version)-\(GraphcodeSHA256.hex(data)).tar.gz"
  }

  func put(_ name: String, _ text: String = "x", age: TimeInterval = 0) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(name)
    try Data(text.utf8).write(to: file)
    try FileManager.default.setAttributes(
      [.modificationDate: clock.now.addingTimeInterval(-age)], ofItemAtPath: file.path)
  }

  func has(_ name: String) -> Bool { names.contains(name) }
  func settles(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
  }
}

@Suite struct HostFileCacheTests {
  fileprivate func ramped(
    _ isOn: Bool = true, _ body: (World) async throws -> Void
  ) async throws {
    let world = try World()
    defer { try? FileManager.default.removeItem(at: world.support) }
    try await RemoteDaemons.$rampOverride.withValue(isOn) { try await body(world) }
  }

  // MARK: - When it begins

  @Test(arguments: [true, false])
  func aMachineThatCannotRunAProjectIsWrittenDownOnlyWithNodOn(isOn: Bool) async throws {
    try await ramped { world in
      world.runner.host("Darwin", "arm64")
      await NodRuntimeLocator.$rampHere.withValue(isOn) {
        await world.cache().prepare(for: world.location)
      }
      let host = DelegatedProjects.host(of: world.location)
      let reason = UnfitHosts.read(in: world.support).reasons[host]
      #expect((reason?.contains("Darwin") == true) == isOn)
      #expect(world.runner.commands.count == 1)
      #expect(world.runner.commands[0].contains("GNU_LIBC_VERSION") == isOn)
    }
  }

  private func registry(_ world: World, _ cache: HostFileCache) -> ProjectRegistry {
    ProjectRegistry(
      persistenceDirectory: world.support, ensureSession: nil, restoreRebootedSessions: nil,
      terminateSession: nil, restartSession: nil, evaluatePredicate: nil, checkPredicate: nil,
      deliverMessage: nil, awaitRenameWindow: nil, captureScript: nil, readUsage: nil,
      readGoalVerdict: nil, readActivity: nil, readSummary: nil, readSessionTitle: nil,
      readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil, sessionLiveness: nil,
      composeBoard: nil, startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil,
      onRemoteOpened: { cache.connected($0) })
  }

  private func open(_ path: String, _ registry: ProjectRegistry) async {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window)
    let answer = await registry.apply(.openProject(path: path), connectionID: window.id)
    #expect(answer?.succeeded == true, "\(answer?.error ?? "no answer")")
  }

  @Test
  func openingAProjectFetchesTheFilesOfItsHost() async throws {
    try await ramped { world in
      ProjectPersistence(baseDirectory: world.support)
        .saveOpenProjects([world.location.projectPath])
      let registry = registry(world, world.cache())
      await open(world.location.projectPath, registry)
      #expect(await world.settles { world.has(World.name()) })
      #expect(world.runner.all == ["ssh", "SHA256SUMS", FakeRunner.arm])
      #expect(world.lines.all.isEmpty)
    }
  }

  @Test
  func aProjectLoadedWhenTheDaemonStartsFetchesThemToo() async throws {
    try await ramped { world in
      ProjectPersistence(baseDirectory: world.support)
        .saveOpenProjects([world.location.projectPath])
      let registry = registry(world, world.cache())
      await registry.loadOpenSSHProjects(forward: { _ in })
      #expect(await world.settles { world.has(World.name()) })
    }
  }

  @Test
  func withoutTheRampThereIsNoCallNoFolderAndNoSsh() async throws {
    try await ramped(false) { world in
      let cache = world.cache()
      ProjectPersistence(baseDirectory: world.support)
        .saveOpenProjects([world.location.projectPath])
      let registry = registry(world, cache)
      await registry.loadOpenSSHProjects(forward: { _ in })
      await open(world.location.projectPath, registry)
      cache.connected(world.location)
      try await Task.sleep(for: .milliseconds(200))
      #expect(world.runner.all.isEmpty)
      #expect(!FileManager.default.fileExists(atPath: world.folder.path))

      // Updating a host works without the ramp, and as it did before.
      let archive = try await cache.archive(for: .arm64)
      #expect(archive.data == FakeRunner.archives[FakeRunner.arm])
      #expect(!FileManager.default.fileExists(atPath: world.folder.path))
    }
  }

  @Test
  func aConnectWithoutTheRampDoesNotUseUpTheHour() async throws {
    let world = try World()
    defer { try? FileManager.default.removeItem(at: world.support) }
    let cache = world.cache()
    RemoteDaemons.$rampOverride.withValue(false) { cache.connected(world.location) }
    try await Task.sleep(for: .milliseconds(200))
    RemoteDaemons.$rampOverride.withValue(true) { cache.connected(world.location) }
    #expect(await world.settles { world.has(World.name()) })
  }

  @Test
  func aRampThatGoesOffBeforeTheCallStopsIt() async throws {
    let world = try World()
    defer { try? FileManager.default.removeItem(at: world.support) }
    await RemoteDaemons.$rampOverride.withValue(false) {
      await world.cache().prepare(for: world.location)
    }
    #expect(world.runner.all.isEmpty)
  }

  @Test
  func aCodespaceOrABuildThatIsNoReleaseIsNeverAsked() async throws {
    try await ramped { world in
      let codespace = try #require(
        RemoteProjectLocation.parse(projectPath: "codespace://some-space/workspaces/app"))
      #expect(codespace.isCodespace)
      world.cache().connected(codespace)
      world.cache("unversioned").connected(world.location)
      try await Task.sleep(for: .milliseconds(200))
      #expect(world.runner.all.isEmpty)
      #expect(world.names.isEmpty)
    }
  }

  @Test(arguments: [("Darwin", "arm64"), ("Linux", "riscv64")])
  func anotherSystemOrProcessorIsAskedOnceAndGetsNothing(
    _ system: String, _ machine: String
  ) async throws {
    try await ramped { world in
      world.runner.host(system, machine)
      let cache = world.cache()
      await cache.prepare(for: world.location)
      world.clock.advance(100_000)
      await cache.prepare(for: world.location)
      #expect(world.runner.all == ["ssh"])
      #expect(world.names.isEmpty && world.lines.all.isEmpty)
    }
  }

  @Test
  func aHostIsAskedOnceForAllItsProjects() async throws {
    try await ramped { world in
      let cache = world.cache(settling: .milliseconds(100))
      for _ in 0..<5 { cache.connected(world.location) }
      #expect(await world.settles { world.has(World.name()) })
      await cache.prepare(for: world.location)
      #expect(world.runner.asked == 1)
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
    }
  }

  // MARK: - Failure

  @Test
  func aHostThatDoesNotAnswerIsAskedAgainAfterAnHour() async throws {
    try await ramped { world in
      world.runner.host("Linux", "aarch64", exit: 255)
      let cache = world.cache()
      await cache.prepare(for: world.location)
      world.clock.advance(3_500)
      await cache.prepare(for: world.location)
      #expect(world.runner.asked == 1)
      #expect(
        world.lines.all
          == ["version=0.1.92 processor=unknown reason=the host did not say what it is"])
      world.runner.host("Linux", "aarch64")
      world.clock.advance(200)
      await cache.prepare(for: world.location)
      #expect(world.runner.asked == 2)
      #expect(await world.settles { world.has(World.name()) })
    }
  }

  @Test
  func aFailedDownloadIsOneLineAndWaitsAnHourAlsoAfterARestart() async throws {
    try await ramped { world in
      world.runner.breakDown(FakeRunner.arm)
      await world.cache().prepare(for: world.location)
      #expect(await world.settles { !world.lines.all.isEmpty })
      for _ in 0..<3 { await world.cache().prepare(for: world.location) }
      try await Task.sleep(for: .milliseconds(100))
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
      #expect(world.lines.all == ["version=0.1.92 processor=arm64 reason=curl: (5)"])
      #expect(world.names == ["graphcode-linux-arm64-0.1.92.tried"])

      world.runner.breakDown(FakeRunner.arm, false)
      world.clock.advance(3_600)
      await world.cache().prepare(for: world.location)
      #expect(await world.settles { world.has(World.name()) })
    }
  }

  @Test
  func theHourAlsoHoldsWhenTheFolderCannotBeWritten() async throws {
    try await ramped { world in
      try Data().write(to: world.folder)
      let cache = world.cache()
      for _ in 0..<3 { await cache.prepare(for: world.location) }
      #expect(world.runner.all == ["ssh"])
      #expect(world.lines.all.count == 1)
      let line = try #require(world.lines.all.first)
      #expect(
        line.wholeMatch(of: /version=0.1.92 processor=arm64 reason=NS\w+ \d+/) != nil, "\(line)")
    }
  }

  @Test(arguments: [999_999_999, nil] as [Int64?])
  func withLittleSpaceOnlyAHandoverDownloadsAndNothingIsKept(_ free: Int64?) async throws {
    try await ramped { world in
      let cache = world.cache(free: free)
      await cache.prepare(for: world.location)
      #expect(world.runner.all == ["ssh"])
      #expect(world.lines.all.count == 1)
      let archive = try await cache.archive(for: .arm64)
      #expect(archive.data == FakeRunner.archives[FakeRunner.arm])
      #expect(!world.has(World.name()))
    }
  }

  // MARK: - The files

  @Test
  func aKeptFileNeedsNoNetworkAndIsTheSameArchive() async throws {
    try await ramped { world in
      let first = try await world.cache().archive(for: .arm64)
      let calls = world.runner.all.count
      let second = try await world.cache().archive(for: .arm64)
      #expect(first == second)
      #expect(world.runner.all.count == calls)
    }
  }

  @Test(arguments: ["for arX", "for", ""])
  func aDamagedOrHalfFileIsFetchedAgainAtEveryUse(_ text: String) async throws {
    try await ramped { world in
      let cache = world.cache()
      for round in 1...2 {
        try world.put(World.name(), text)
        let archive = try await cache.archive(for: .arm64)
        #expect(archive.data == FakeRunner.archives[FakeRunner.arm])
        #expect(world.runner.downloads(FakeRunner.arm) == round)
        let kept = try Data(contentsOf: world.folder.appendingPathComponent(World.name()))
        #expect(kept == FakeRunner.archives[FakeRunner.arm])
      }
    }
  }

  @Test
  func aDamagedFileIsDeletedAlsoWhenItCannotBeFetchedAgain() async throws {
    try await ramped { world in
      try world.put(World.name(), "damaged")
      world.runner.breakDown("SHA256SUMS")
      await #expect(
        throws: HostSetupError.filesUnavailable("curl: (5) Could not resolve proxy: secret-proxy")
      ) { try await world.cache().archive(for: .arm64) }
      #expect(world.names.isEmpty)
    }
  }

  @Test
  func onlyLeftoversOfThisCacheAreDeleted() async throws {
    try await ramped { world in
      let gone = try exitedProcess()
      let id = UUID().uuidString
      let me = ProcessInfo.processInfo.processIdentifier
      let stays = [
        "notes.txt", "graphcode-linux-arm64.tar.gz", "graphcode-linux-arm64-0.1.91.tar.gz",
        World.name("arm64", "0.1.91") + ".bak", World.name("x86_64"),
        "\(World.name()).\(me).\(id).partial",
      ]
      for name in stays { try world.put(name, age: 90_000) }
      let young = "\(World.name("x86_64")).\(gone).\(id).partial"
      try world.put(young, age: 60)
      let linked = World.name("x86_64", "0.1.90")
      try FileManager.default.createSymbolicLink(
        at: world.folder.appendingPathComponent(linked),
        withDestinationURL: world.folder.appendingPathComponent("notes.txt"))
      for name in [
        World.name("arm64", "0.1.91"), World.name("x86_64", "0.1.92-beta1"),
        "graphcode-linux-arm64-0.1.91.tried", "\(World.name()).\(gone).\(id).partial",
      ] { try world.put(name, age: 90_000) }

      _ = try await world.cache().archive(for: .arm64)
      #expect(world.names == (stays + [young, linked, World.name()]).sorted())
    }
  }

  private func exitedProcess() throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    process.waitUntilExit()
    return process.processIdentifier
  }

  @Test
  func twoDaemonsWithOneFolderDoNotHarmEachOther() async throws {
    try await ramped { world in
      async let one = world.cache().archive(for: .arm64)
      async let two = world.cache().archive(for: .arm64)
      let both = try await [one, two]
      #expect(both[0] == both[1])
      #expect(world.names == [World.name()])
      #expect(world.lines.all.isEmpty)
    }
  }
}

extension HostFileCacheTests {
  // MARK: - With a handover

  @Test
  func twoCallersAtOnceShareOneDownload() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      async let one = cache.archive(for: .arm64)
      async let two = cache.archive(for: .arm64)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      try await Task.sleep(for: .milliseconds(50))
      world.runner.letGo(FakeRunner.arm)
      let both = try await [one, two]
      #expect(both[0] == both[1])
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
    }
  }

  @Test
  func aHandoverJoinsTheEarlyDownload() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      async let archive = cache.archive(for: .arm64)
      try await Task.sleep(for: .milliseconds(50))
      world.runner.letGo(FakeRunner.arm)
      let data = try await archive.data
      #expect(data == FakeRunner.archives[FakeRunner.arm])
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
    }
  }

  @Test
  func whenTheJoinedDownloadFailsTheHandoverTriesItselfAndReportsItsError() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      world.runner.breakDown(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      let handover = Task { try await cache.archive(for: .arm64) }
      try await Task.sleep(for: .milliseconds(50))
      world.runner.letGo(FakeRunner.arm)
      await #expect(throws: HostSetupError.self) { try await handover.value }
      #expect(world.runner.downloads(FakeRunner.arm) == 2)
      #expect(world.lines.all.count == 1)
    }
  }

  @Test
  func aHandoverToAnotherProcessorStopsTheEarlyDownloadWhichComesBackLater() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      let archive = try await cache.archive(for: .x8664)
      #expect(archive.data == FakeRunner.archives[FakeRunner.intel])
      world.runner.letGo(FakeRunner.arm)
      #expect(await world.settles { world.has(World.name()) })
      #expect(world.has(World.name("x86_64")))
      #expect(world.runner.downloads(FakeRunner.arm) == 2)
      #expect(world.lines.all.isEmpty)
    }
  }

  @Test
  func aDownloadThatAHandoverWaitsForIsNotStoppedByAnother() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      async let first = cache.archive(for: .arm64)
      try await Task.sleep(for: .milliseconds(50))
      _ = try await cache.archive(for: .x8664)
      world.runner.letGo(FakeRunner.arm)
      let data = try await first.data
      #expect(data == FakeRunner.archives[FakeRunner.arm])
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
    }
  }

  @Test
  func earlyDownloadsRunOneAfterTheOther() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      world.runner.host("Linux", "x86_64")
      let other = try #require(RemoteProjectLocation.parse(projectPath: "ssh://dev@other/work"))
      await cache.prepare(for: other)
      try await Task.sleep(for: .milliseconds(50))
      #expect(world.runner.downloads(FakeRunner.intel) == 0)
      world.runner.letGo(FakeRunner.arm)
      #expect(await world.settles { world.has(World.name("x86_64")) })
      #expect(world.has(World.name()))
      #expect(world.runner.mostAtOnce == 1)
    }
  }

  @Test
  func aHandoverThatIsCalledOffStopsWaitingAtOnceAndTheDownloadGoesOn() async throws {
    try await ramped { world in
      let cache = world.cache()
      world.runner.hold(FakeRunner.arm)
      await cache.prepare(for: world.location)
      #expect(await world.settles { world.runner.downloads(FakeRunner.arm) == 1 })
      let handover = Task { try await cache.archive(for: .arm64) }
      try await Task.sleep(for: .milliseconds(50))
      handover.cancel()
      let limit = Task {
        try await Task.sleep(for: .seconds(2))
        world.runner.letGo(FakeRunner.arm)
      }
      defer { limit.cancel() }
      await #expect(throws: CancellationError.self) { try await handover.value }
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
      world.runner.letGo(FakeRunner.arm)
      #expect(await world.settles { world.has(World.name()) })
    }
  }

  @Test
  func aKeptFileIsNotFetchedAgainAfterAnHour() async throws {
    try await ramped { world in
      _ = try await world.cache().archive(for: .arm64)
      world.clock.advance(7_200)
      await world.cache().prepare(for: world.location)
      try await Task.sleep(for: .milliseconds(200))
      #expect(world.runner.asked == 1)
      #expect(world.runner.downloads(FakeRunner.arm) == 1)
    }
  }

  private func folder(_ world: World, _ readBack: @escaping @Sendable (URL) throws -> Data)
    -> HostFileFolder
  {
    HostFileFolder(url: world.folder, version: "0.1.92", readBack: readBack)
  }

  @Test
  func whatDoesNotReadBackAsWrittenIsNotKept() async throws {
    try await ramped { world in
      let archive = try await world.cache(free: 0).archive(for: .arm64)
      await #expect(throws: HostSetupError.filesDamaged(World.name())) {
        try await folder(world) { try Data(contentsOf: $0).dropLast() }.keep(archive, for: .arm64)
      }
      #expect(world.names.isEmpty)
    }
  }

  @Test
  func anotherDaemonThatIsFirstIsNoError() async throws {
    try await ramped { world in
      let archive = try await world.cache(free: 0).archive(for: .arm64)
      let file = world.folder.appendingPathComponent(World.name())
      try await folder(world) {
        try archive.data.write(to: file)
        return try Data(contentsOf: $0)
      }.keep(archive, for: .arm64)
      #expect(world.names == [World.name()])
    }
  }

  @Test
  func aLineThatIsTooSlowWaitsADayButNotForAHandover() async throws {
    try await ramped { world in
      world.runner.isSlow(true)
      await world.cache().prepare(for: world.location)
      #expect(await world.settles { !world.lines.all.isEmpty })
      #expect(
        world.lines.all == [
          "version=0.1.92 processor=arm64 reason=Couldn't get the Linux files: "
            + "the connection is too slow to download them in 10 minutes."
        ])
      world.clock.advance(86_000)
      await world.cache().prepare(for: world.location)
      try await Task.sleep(for: .milliseconds(200))
      #expect(world.runner.downloads(FakeRunner.arm) == 1)

      await #expect(throws: ReleaseHostFiles.tooSlow) {
        try await world.cache().archive(for: .arm64)
      }
      #expect(world.runner.downloads(FakeRunner.arm) == 2)

      world.runner.isSlow(false)
      world.clock.advance(400)
      await world.cache().prepare(for: world.location)
      #expect(await world.settles { world.has(World.name()) })
    }
  }

  @Test(arguments: [
    "curl: (28) Connection timed out after 20002 milliseconds",
    "curl: (28) Operation too slow. Less than 1000 bytes/sec transferred the last 30 seconds",
  ])
  func aConnectionThatNeverCameOrDiedIsNotASlowLine(_ words: String) async {
    let runner = HostAnswer(exit: 28, words: words)
    await #expect(throws: HostSetupError.filesUnavailable(words)) {
      try await ReleaseHostFiles(version: "0.1.92", runner: runner).contents(of: "SHA256SUMS")
    }
  }

  private struct HostAnswer: ProcessRunner {
    let exit: Int32
    let words: String
    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      ProcessResult(
        exitCode: exit, standardOutput: Data(), standardError: Data(words.utf8))
    }
  }

  @Test
  func settingUpAHostTakesTheKeptFile() async throws {
    try await ramped { world in
      _ = try await world.cache().archive(for: .arm64)
      let calls = world.runner.all.count
      let host = Host()
      let id = try await HostSetup(location: world.location, runner: host)
        .install(world.cache())
      let data = try #require(FakeRunner.archives[FakeRunner.arm])
      #expect(id == "0.1.92-\(GraphcodeSHA256.hex(data).prefix(8))")
      #expect(world.runner.all.count == calls)
    }
  }

  @Test
  func aConnectionThatDiedDoesNotHoldADownloadForLong() throws {
    let url = try #require(ReleaseHostFiles.url(of: FakeRunner.arm, version: "0.1.92"))
    let arguments = ReleaseHostFiles.arguments(for: url)
    let limit = try #require(arguments.firstIndex(of: "--speed-limit"))
    #expect(arguments[limit...].prefix(4) == ["--speed-limit", "1000", "--speed-time", "30"])
  }

  private struct Host: ProcessRunner {
    func run(_ request: ProcessRequest, timeout: Duration?) async throws -> ProcessResult {
      let answer =
        "gc:system=Linux\ngc:machine=aarch64\ngc:glibc=2.39\ngc:free_kb=9000000\n"
        + "gc:writable=yes\ngc:done=yes\n"
      return ProcessResult(
        exitCode: 0, standardOutput: Data(answer.utf8), standardError: Data())
    }
  }
}
