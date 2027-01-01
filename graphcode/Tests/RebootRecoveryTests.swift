import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// What a reboot of this Mac ends, `graphcoded` brings back — with no app attached.
@Suite(NodIsInstalled())
struct RebootRecoveryTests {
  struct Launch: Equatable {
    let id: UUID
    let resumeOnly: Bool
  }

  /// A workspace on disk with one open project, and a registry whose `zmx` is `alive`.
  final class Machine: @unchecked Sendable {
    let support: URL
    let project: URL
    let isGlobal: Bool
    let alive = LockIsolated<Set<UUID>>([])
    let launches = LockIsolated<[Launch]>([])
    let outcome = LockIsolated<ZmxSessionLauncher.StartOutcome>(.settled)
    let ending = LockIsolated(SessionEnding.crashed)
    let endsAtOnce = LockIsolated(false)
    let whileLooking = LockIsolated<(@Sendable () async -> Void)?>(nil)
    let whileStarting = LockIsolated<(@Sendable (ProjectRegistry) async -> Void)?>(nil)

    init(nodes: [LoopNode], isGlobal: Bool = false) throws {
      self.isGlobal = isGlobal
      let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("graphcode-reboot-\(UUID().uuidString)", isDirectory: true)
      support = root.appendingPathComponent("support", isDirectory: true)
      project = root.appendingPathComponent("project", isDirectory: true)
      for directory in [support, project] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      let persistence = ProjectPersistence(baseDirectory: support)
      var graph = LoopGraph(scope: LoopGraphScope(projectPath: path, name: "project"))
      for node in nodes { graph.nodes.append(node) }
      persistence.saveGraph(graph)
      if !isGlobal { persistence.saveOpenProjects([path]) }
    }

    deinit { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }

    var path: String {
      isGlobal
        ? LoopGraphScope.globalPath
        : ProjectRegistry.canonicalize(project.path, platformPaths: CurrentPlatformPaths.value)
    }

    /// As the launcher reports it.
    func start(_ id: UUID) async {
      alive.withValue { _ = $0.insert(id) }
      await StartFailures.shared.report(id, .took)
    }

    func boot(_ identity: String) async -> ProjectRegistry {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: nil,
        terminateSession: { [alive] node, _ in alive.withValue { _ = $0.remove(node.id) } },
        persistsSynchronously: true)
      await registry.setRecoveryHooks(
        recover: { [self, unowned registry] node, _, resumeOnly in
          launches.withValue { $0.append(Launch(id: node.id, resumeOnly: resumeOnly)) }
          await whileStarting.value?(registry)
          let result = outcome.value
          if result == .settled, !endsAtOnce.value { alive.withValue { _ = $0.insert(node.id) } }
          return result
        },
        observe: { [self] ids in
          let running = alive.value
          await whileLooking.value?()
          return Dictionary(
            uniqueKeysWithValues: ids.map { ($0, running.contains($0) ? .alive : .gone) })
        },
        ending: { [self] _ in ending.value })
      await registry.adoptLedger(boot: identity)
      return registry
    }

    /// Everything dies; the next daemon comes up under a new boot.
    func reboot(_ identity: String) async -> ProjectRegistry {
      alive.setValue([])
      launches.setValue([])
      return await boot(identity)
    }

    var launchedIDs: Set<UUID> { Set(launches.value.map(\.id)) }
  }

  private func goal(_ title: String, state: LoopState = .running) -> LoopNode {
    LoopNode(
      title: title, loopType: .goalBased, goal: GoalSpec(summary: "Ship it"),
      backend: .nod, state: state)
  }

  @Test
  func aRebootBringsBackEveryLiveLoopWithNoClientConnected() async throws {
    let main = LoopNode(title: "Main", loopType: .sketch, backend: .nod)
    let turn = LoopNode(title: "Turn", loopType: .turnBased, backend: .nod)
    let work = goal("Goal")
    let closed = LoopNode(title: "Closed last month", loopType: .sketch, backend: .nod)
    let machine = try Machine(nodes: [main, turn, work, closed])

    machine.alive.setValue([main.id, turn.id, work.id])
    await machine.boot("one").recoverSessions()
    #expect(machine.launches.value.isEmpty)

    await machine.reboot("two").recoverSessions()

    #expect(machine.launchedIDs == [main.id, turn.id, work.id])
    #expect(machine.launches.value.contains(Launch(id: main.id, resumeOnly: true)))
    #expect(machine.launches.value.contains(Launch(id: turn.id, resumeOnly: true)))
    #expect(machine.launches.value.contains(Launch(id: work.id, resumeOnly: false)))
  }

  @Test
  func aDaemonRestartWithinOneBootRelaunchesNoAttendedLoop() async throws {
    let main = LoopNode(title: "Main", loopType: .sketch, backend: .nod)
    let machine = try Machine(nodes: [main])
    machine.alive.setValue([main.id])
    await machine.boot("one").recoverSessions()

    await machine.reboot("one").recoverSessions()

    #expect(machine.launches.value.isEmpty)
  }

  @Test
  func aLoopInsideACompositeComesBackToo() async throws {
    let child = goal("Child")
    var composite = LoopNode(title: "Composite", loopType: .composite)
    var inner = LoopGraph(scope: LoopGraphScope(projectPath: "/tmp/inner", name: "inner"))
    inner.nodes.append(child)
    composite.subGraph = inner
    let machine = try Machine(nodes: [composite])
    machine.alive.setValue([child.id])
    await machine.boot("one").recoverSessions()

    await machine.reboot("two").recoverSessions()

    #expect(machine.launchedIDs == [child.id])
  }

  @Test
  func aStoppedLoopStaysStopped() async throws {
    let stopped = goal("Stopped", state: .stopped)
    let machine = try Machine(nodes: [stopped])
    machine.alive.setValue([stopped.id])
    await machine.boot("one").recoverSessions()

    await machine.reboot("two").recoverSessions()

    #expect(machine.launches.value.isEmpty)
  }

  @Test
  func aProjectOnAVolumeThatMountsLateIsRestoredWhenItAppears() async throws {
    let main = LoopNode(title: "Main", loopType: .sketch, backend: .nod)
    let machine = try Machine(nodes: [main])
    machine.alive.setValue([main.id])
    await machine.boot("one").recoverSessions()
    let unmounted = machine.project.appendingPathExtension("unmounted")
    try FileManager.default.moveItem(at: machine.project, to: unmounted)

    let registry = await machine.reboot("two")
    await registry.recoverSessions()
    #expect(machine.launches.value.isEmpty)

    try FileManager.default.moveItem(at: unmounted, to: machine.project)
    await registry.recoverSessions()
    #expect(machine.launchedIDs == [main.id])
  }

  @Test
  func aLaunchThatDoesNotStartIsRetriedAndThenLeftAlone() async throws {
    let work = goal("Goal")
    let machine = try Machine(nodes: [work])
    machine.outcome.setValue(.notStarted)
    let registry = await machine.boot("one")

    for _ in 0..<6 { await registry.recoverSessions() }

    #expect(machine.launches.value.count == SessionLedger.maximumAttempts)
  }

  @Test
  func anAttendedLoopWithNothingToResumeIsNotTriedAgain() async throws {
    let main = LoopNode(title: "Main", loopType: .sketch, backend: .nod)
    let machine = try Machine(nodes: [main])
    machine.alive.setValue([main.id])
    await machine.boot("one").recoverSessions()

    let registry = await machine.reboot("two")
    machine.outcome.setValue(.nothingToResume)
    for _ in 0..<3 { await registry.recoverSessions() }

    #expect(machine.launches.value.count == 1)
  }

  // MARK: - The ledger

  /// 2026-12-23: the sessions got SIGTERM three and a half minutes before the machine went
  /// down. A daemon still taking listings in that gap must not forget them.
  @Test
  func sessionsThatEndDuringAShutdownAreStillRemembered() {
    let id = UUID()
    let start = Date()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    ledger.observe([id: .alive], now: start)
    ledger.observe([id: .gone], now: start.addingTimeInterval(210))
    ledger.adopt(boot: "two")
    #expect(ledger.pending[id.uuidString] != nil)
  }

  @Test
  func aSessionClosedLongBeforeTheRebootIsForgotten() {
    let id = UUID()
    let start = Date()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    ledger.observe([id: .alive], now: start)
    ledger.observe([id: .gone], now: start.addingTimeInterval(60))
    ledger.observe([id: .gone], now: start.addingTimeInterval(SessionLedger.forgetAfter + 61))
    ledger.adopt(boot: "two")
    #expect(ledger.pending.isEmpty)
  }

  @Test
  func aShutdownRightAfterALongSleepForgetsNothing() throws {
    let id = UUID()
    let start = Date()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    ledger.observe([id: .alive], now: start)
    ledger.observe([id: .gone], now: start.addingTimeInterval(3600))
    ledger = try JSONDecoder().decode(SessionLedger.self, from: JSONEncoder().encode(ledger))
    ledger.adopt(boot: "two")
    #expect(ledger.pending[id.uuidString] != nil)
  }

  @Test
  func aSecondRebootStartsTheAttemptsOver() {
    let id = UUID()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    for _ in 0..<SessionLedger.maximumAttempts { ledger.noteLaunch(id) }
    ledger.adopt(boot: "two")
    #expect(ledger.pending[id.uuidString] == SessionLedger.Pending())
  }

  // MARK: - One launch at a time

  @Test
  func aSecondStartWaitsForTheFirstInsteadOfRacingIt() async {
    let gate = LaunchesInFlight()
    let id = UUID()
    let order = LockIsolated<[String]>([])
    await gate.begin(id)
    let second = Task {
      await gate.begin(id)
      order.withValue { $0.append("second") }
      await gate.end(id)
    }
    try? await Task.sleep(for: .milliseconds(100))
    order.withValue { $0.append("first") }
    await gate.end(id)
    await second.value
    #expect(order.value == ["first", "second"])
    #expect(await !gate.contains(id))
  }

  private func shell(_ script: String) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(bytes: output, encoding: .utf8) ?? ""
  }

  @Test
  func theDaemonDoesNotLaunchWhileAPaneHoldsTheClaim() throws {
    let name = "graphcode-\(UUID().uuidString)"
    let claim = FileManager.default.temporaryDirectory
      .appendingPathComponent("it's a claim \(name)/\(name)").path
    defer {
      try? FileManager.default.removeItem(
        atPath: (claim as NSString).deletingLastPathComponent)
    }
    let script = ZmxSessionLauncher.claimedLaunchScript(
      "echo ran", claim: claim, sessionName: name)

    #expect(try shell(script) == "ran\n")
    #expect(!FileManager.default.fileExists(atPath: claim))
    try FileManager.default.createDirectory(atPath: claim, withIntermediateDirectories: true)
    #expect(try shell(script).isEmpty)
    #expect(FileManager.default.fileExists(atPath: claim))
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: claim)
    #expect(try shell(script) == "ran\n")
  }

  // MARK: - What recovery means for each loop

  @Test
  func aLoopInACompositeThatIsNotRunningIsNeverHandedItsTaskAgain() async {
    let child = goal("Child")
    var inner = LoopGraph(scope: LoopGraphScope(projectPath: "/tmp/inner", name: "inner"))
    inner.nodes.append(child)
    func recovery(_ pilot: PilotState, _ state: LoopState) async -> GraphStore.RebootRecovery {
      var outer = LoopGraph(scope: LoopGraphScope(projectPath: "/tmp/outer", name: "outer"))
      outer.nodes.append(
        LoopNode(
          title: "Composite", loopType: .composite, subGraph: inner, pilotState: pilot,
          state: state))
      return await GraphStore(graph: outer).rebootRecovery(for: child.id)
    }
    #expect(await recovery(.armed, .running) == .relaunch(child))
    #expect(await recovery(.notPiloted, .idle) == .resume(child))
    #expect(await recovery(.armed, .stopped) == .never)
  }

  @Test
  func aFinishedLoopComesBackOnlyWhenFinishedSessionsAreKept() async {
    let done = goal("Done", state: .succeeded)
    var graph = LoopGraph(scope: LoopGraphScope(projectPath: "/tmp/outer", name: "outer"))
    graph.nodes.append(done)
    let kept = GraphStore(graph: graph)
    #expect(await kept.rebootRecovery(for: done.id) == .resume(done))
    let ended = GraphStore(graph: graph, onResolvedSessionGrace: { .seconds(600) })
    #expect(await ended.rebootRecovery(for: done.id) == .never)
  }

  @Test
  func anUnreadableSessionIsNotForgotten() {
    let id = UUID()
    let start = Date()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    ledger.observe([id: .alive], now: start)
    ledger.observe([id: .unknown], now: start.addingTimeInterval(1000))
    ledger.observe([id: .gone], now: start.addingTimeInterval(1010))
    #expect(ledger.live[id.uuidString] != nil)
  }

  @Test
  func aLaunchIsProvenOnlyOnceItHasOutlivedASlowBoot() {
    let id = UUID()
    let start = Date()
    var ledger = SessionLedger()
    ledger.noteLaunch(id, now: start)
    ledger.observe([id: .alive], now: start.addingTimeInterval(20))
    #expect(ledger.pending[id.uuidString] != nil)
    ledger.observe([id: .alive], now: start.addingTimeInterval(SessionLedger.provenAfter + 1))
    #expect(ledger.pending.isEmpty)
  }

  @Test
  func thisMachineHasABootIdentityThatDoesNotChange() {
    #expect(BootIdentity.current() != nil)
    #expect(BootIdentity.current() == BootIdentity.current())
  }

  // MARK: - The resume verdict

  @Test
  func onlyAResumeThatRanCountsAsDead() {
    typealias Launcher = ZmxSessionLauncher
    let ended = Launcher.SessionTaskState.exited(exitCode: 1)
    #expect(Launcher.resumeRanAndDied(launched: true, state: ended))
    #expect(!Launcher.resumeRanAndDied(launched: true, state: .alive))
    #expect(!Launcher.resumeRanAndDied(launched: true, state: .unknown))
    // The two losses of 2026-12: a live session whose listing blinked, and a `zmx run`
    // that never spawned anything on a machine still booting.
    #expect(!Launcher.resumeRanAndDied(launched: false, state: ended))
    #expect(!Launcher.resumeRanAndDied(launched: true, state: .absent))

    #expect(Launcher.resumeVerdict(state: .alive, attempt: 1, deaths: 0) == .took)
    #expect(Launcher.resumeVerdict(state: ended, attempt: 1, deaths: 1) == .retry)
    #expect(Launcher.resumeVerdict(state: ended, attempt: 2, deaths: 1) == .retry)
    #expect(Launcher.resumeVerdict(state: ended, attempt: 2, deaths: 2) == .retry)
    #expect(Launcher.resumeVerdict(state: ended, attempt: 4, deaths: 4) == .failing)
    #expect(Launcher.resumeVerdict(state: ended, attempt: 4, deaths: 1) == .notStarted)
    #expect(Launcher.resumeVerdict(state: .absent, attempt: 3, deaths: 0) == .notStarted)
  }

  /// Why `start` must not ask for the fresh launch before trying the resume.
  @Test
  func aMainLoopWithNoOpeningNoteHasNoFreshLaunchButCanStillBeResumed() {
    let node = LoopNode(title: "Main", loopType: .sketch)
    #expect(ZmxSessionLauncher.arguments(forNode: node, projectPath: "/tmp") == nil)
    #expect(
      ZmxSessionLauncher.resumeArguments(
        forNode: node, sessionID: UUID().uuidString, projectPath: "/tmp") != nil)
  }

  @Test
  func aSessionIsNotStartedWithoutItsFolder() {
    let node = LoopNode(title: "Main", loopType: .sketch)
    let missing = "/Volumes/graphcode-not-mounted-\(UUID().uuidString)/project"
    #expect(ZmxSessionLauncher.isDirectoryMissing(forNode: node, projectPath: missing))
    #expect(!ZmxSessionLauncher.isDirectoryMissing(forNode: node, projectPath: "/tmp"))
    #expect(!ZmxSessionLauncher.isDirectoryMissing(forNode: node, projectPath: nil))
    #expect(
      !ZmxSessionLauncher.isDirectoryMissing(
        forNode: node, projectPath: LoopGraphScope.globalPath))
  }
}

/// A loop whose program is not installed is stopped, and a computer that tests may have none.
struct NodIsInstalled: SuiteTrait, TestTrait, TestScoping {
  let isRecursive = true

  func provideScope(
    for test: Test, testCase: Test.Case?, performing body: @Sendable () async throws -> Void
  ) async throws {
    try await NodRuntimeLocator.$rampHere.withValue(true) {
      try await NodRuntimeLocator.$binaryHere.withValue(URL(fileURLWithPath: "/usr/bin/true")) {
        try await body()
      }
    }
  }
}
