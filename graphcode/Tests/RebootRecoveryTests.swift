import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// What a reboot of this Mac ends, `graphcoded` brings back — with no app attached.
@Suite
struct RebootRecoveryTests {
  private struct Launch: Equatable {
    let id: UUID
    let resumeOnly: Bool
  }

  /// A workspace on disk with one open project, and a registry whose `zmx` is `alive`.
  private final class Machine: @unchecked Sendable {
    let support: URL
    let project: URL
    let alive = LockIsolated<Set<UUID>>([])
    let launches = LockIsolated<[Launch]>([])
    let outcome = LockIsolated<ZmxSessionLauncher.StartOutcome>(.settled)

    init(nodes: [LoopNode]) throws {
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
      persistence.saveOpenProjects([path])
    }

    deinit { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }

    var path: String {
      ProjectRegistry.canonicalize(project.path, platformPaths: CurrentPlatformPaths.value)
    }

    func boot(_ identity: String) async -> ProjectRegistry {
      let registry = ProjectRegistry(
        persistenceDirectory: support, ensureSession: nil, terminateSession: nil,
        persistsSynchronously: true)
      await registry.setRecoveryHooks(
        recover: { [self] node, _, resumeOnly in
          launches.withValue { $0.append(Launch(id: node.id, resumeOnly: resumeOnly)) }
          let result = outcome.value
          if result == .settled { alive.withValue { _ = $0.insert(node.id) } }
          return result
        },
        observe: { [self] ids in
          let running = alive.value
          return Dictionary(
            uniqueKeysWithValues: ids.map { ($0, running.contains($0) ? .alive : .gone) })
        })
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
      title: title, loopType: .goalBased, goal: GoalSpec(summary: "Ship it"), state: state)
  }

  @Test
  func aRebootBringsBackEveryLiveLoopWithNoClientConnected() async throws {
    let main = LoopNode(title: "Main", loopType: .sketch)
    let turn = LoopNode(title: "Turn", loopType: .turnBased)
    let work = goal("Goal")
    let closed = LoopNode(title: "Closed last month", loopType: .sketch)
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
    let main = LoopNode(title: "Main", loopType: .sketch)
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
    let main = LoopNode(title: "Main", loopType: .sketch)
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
    let main = LoopNode(title: "Main", loopType: .sketch)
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
    ledger.observe([id: .gone], now: start.addingTimeInterval(SessionLedger.forgetAfter + 1))
    ledger.adopt(boot: "two")
    #expect(ledger.pending.isEmpty)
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
  func aConversationIsCondemnedOnlyByAResumeThatRanAndDiedTwice() {
    typealias Launcher = ZmxSessionLauncher
    let last = Launcher.resumeAttempts
    let ended = Launcher.SessionTaskState.exited(exitCode: 1)
    #expect(Launcher.resumeVerdict(launched: true, state: ended, attempt: 1) == .retry)
    #expect(Launcher.resumeVerdict(launched: true, state: ended, attempt: last) == .dead)
    #expect(Launcher.resumeVerdict(launched: true, state: .alive, attempt: 1) == .took)
    #expect(Launcher.resumeVerdict(launched: true, state: .unknown, attempt: last) == .took)
    // The two losses of 2026-12: a live session whose listing blinked, and a `zmx run`
    // that never spawned anything on a machine still booting.
    #expect(Launcher.resumeVerdict(launched: false, state: ended, attempt: last) == .notStarted)
    #expect(Launcher.resumeVerdict(launched: false, state: .absent, attempt: last) == .notStarted)
    #expect(Launcher.resumeVerdict(launched: true, state: .absent, attempt: last) == .notStarted)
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
