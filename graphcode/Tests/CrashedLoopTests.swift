import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

private struct CommandSender: DaemonConnection {
  let id = UUID()
  let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {}
  func close() async throws {}
}

/// A loop that works on its own comes back when its session was killed hard, with no person
/// and no message, and not for ever.
@Suite(NodIsInstalled())
struct CrashedLoopTests {
  private typealias Machine = RebootRecoveryTests.Machine

  /// One loop that ran for a while, seen alive by a daemon that has been up for as long.
  private final class Rig {
    let machine: Machine
    private(set) var registry: ProjectRegistry
    let node: LoopNode
    var now = Date().addingTimeInterval(SessionLedger.provenAfter * 2)

    init(
      _ node: LoopNode, isGlobal: Bool = false, isNew: Bool = false, inside box: LoopNode? = nil
    ) async throws {
      self.node = node
      machine = try Machine(nodes: [box ?? node], isGlobal: isGlobal)
      machine.alive.setValue([node.id])
      registry = await machine.boot("one")
      await registry.recoverSessions(now: now)
      guard isNew else { return }
      // Whatever ran when the project was opened is over and forgotten.
      machine.ending.setValue(.ordered)
      await crash()
      await pass(after: SessionLedger.forgetAfter + 1)
      machine.ending.setValue(.crashed)
    }

    func start() async { await machine.start(node.id) }

    func crash() async {
      machine.alive.setValue([])
      await pass(after: 20)
    }

    func pass(after seconds: TimeInterval) async {
      now += seconds
      await registry.recoverSessions(now: now)
    }

    func restartDaemon() async {
      registry = await machine.boot("one")
      await pass(after: 20)
    }

    var starts: Int { machine.launches.value.count }

    var stored: LoopNode? {
      ProjectPersistence(baseDirectory: machine.support).loadGraph(path: machine.path)?
        .nodes[id: node.id]
    }
  }

  private static let loops = [
    LoopNode(
      title: "Goal", loopType: .goalBased, goal: GoalSpec(summary: "Ship it"),
      backend: .nod, state: .running),
    LoopNode(
      title: "Timed", loopType: .timeBased, firstInstruction: "/loop 1h check",
      backend: .nod, state: .running),
  ]

  @Test(arguments: [CLISessionBackendKind.claudeCode, .nod])
  func anUnattendedLoopComesBackAfterACrash(backend: CLISessionBackendKind) async throws {
    // This shell finds every program, so Claude Code counts as installed too.
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await ZshLocator.$pathOverrideForTesting.withValue("/usr/bin/true") {
        for var loop in Self.loops {
          loop.backend = backend
          let rig = try await Rig(loop)
          #expect(rig.starts == 0)
          await rig.crash()
          #expect(rig.machine.launches.value == [.init(id: loop.id, resumeOnly: false)])
          await rig.pass(after: 20)
          #expect(rig.starts == 1)
          #expect(rig.stored?.startTrouble == nil)
        }
      }
    }
  }

  @Test(arguments: [false, true])
  func aLoopThatCrashesBeforeItWasSeenComesBack(daemonRestarts: Bool) async throws {
    let rig = try await Rig(Self.loops[0], isNew: true)
    await rig.start()
    if daemonRestarts {
      rig.machine.alive.setValue([])
      await rig.restartDaemon()
    } else {
      await rig.crash()
    }
    #expect(rig.starts == 1)
    #expect(rig.stored?.startTrouble == nil)
  }

  @Test(arguments: [false, true])
  func aLoopInsideACompositeComesBackOnlyWhileThatRuns(isPiloted: Bool) async throws {
    let box = LoopNode(
      title: "Box", loopType: .composite,
      subGraph: LoopGraph(
        project: ProjectRef(path: "/tmp/inner", name: "inner"), nodes: [Self.loops[0]]),
      pilotState: isPiloted ? .piloted : .notPiloted)
    let rig = try await Rig(Self.loops[0], isNew: true, inside: box)
    await rig.start()
    await rig.crash()
    #expect(rig.starts == (isPiloted ? 1 : 0))
  }

  /// The computer was asked before the loop was started and answers after it.
  @Test(arguments: [false, true])
  func aLookFromBeforeTheStartIsNoCrash(ranBefore: Bool) async throws {
    let rig = try await Rig(Self.loops[0], isNew: !ranBefore)
    rig.machine.alive.setValue([])
    rig.machine.whileLooking.setValue { [machine = rig.machine, id = rig.node.id] in
      await machine.start(id)
    }
    await rig.pass(after: 20)
    rig.machine.whileLooking.setValue(nil)
    await rig.pass(after: 20)
    #expect(rig.starts == 0)
    await rig.crash()
    #expect(rig.starts == 1)
    #expect(rig.stored?.startTrouble == nil)
  }

  @Test
  func aLoopThatEndsAtOnceEachTimeRunsIntoTheLimit() async throws {
    let rig = try await Rig(Self.loops[0], isNew: true)
    rig.machine.endsAtOnce.setValue(true)
    await StartFailures.shared.report(rig.node.id, .took)
    for _ in 0..<60 { await rig.pass(after: 20) }
    #expect(rig.starts == 3)
    #expect(rig.stored?.startTrouble != nil || rig.stored?.launchFailure != nil)
  }

  @Test
  func aNewSessionThatWasEndedOnPurposeStaysEnded() async throws {
    let rig = try await Rig(Self.loops[0], isNew: true)
    rig.machine.ending.setValue(.ordered)
    await rig.start()
    await rig.crash()
    for _ in 0..<20 { await rig.pass(after: 20) }
    #expect(rig.starts == 0)
  }

  @Test(arguments: [LoopState.stopped, .succeeded, .running])
  func aNewSessionNobodyWaitsForStaysClosed(state: LoopState) async throws {
    var loop = Self.loops[0]
    if state == .running { loop = LoopNode(title: "Main", loopType: .sketch, backend: .nod) }
    loop.state = state
    let rig = try await Rig(loop, isNew: true)
    await rig.start()
    await rig.crash()
    let ledger = rig.machine.support.appendingPathComponent("session-ledger.json")
    #expect(SessionLedger.load(from: ledger).live.isEmpty)
    await rig.pass(after: 600)
    #expect(rig.starts == 0)
    #expect(rig.stored?.startTrouble == nil)
  }

  @Test(arguments: [
    StartReport.notStarted,
    .failed(LaunchFailure(executable: "claude", backend: .claudeCode, reason: "It is not there")),
  ])
  func aStartThatNeverCameUpIsNoCrash(report: StartReport) async throws {
    let rig = try await Rig(Self.loops[0], isNew: true)
    await StartFailures.shared.report(rig.node.id, report)
    for _ in 0..<10 { await rig.pass(after: 20) }
    #expect(rig.starts == 0)
  }

  /// It is in no list of open projects.
  @Test
  func aLoopOfTheGlobalGraphComesBackToo() async throws {
    let rig = try await Rig(Self.loops[1], isGlobal: true)
    await rig.crash()
    #expect(rig.starts == 1)
    #expect(!rig.machine.alive.value.isEmpty)
  }

  @Test
  func aProgramThatLeftByItselfComesBackToo() async throws {
    let rig = try await Rig(Self.loops[1])
    rig.machine.ending.setValue(.byItself)
    await rig.crash()
    #expect(rig.starts == 1)
  }

  @Test
  func aSessionEndedOnPurposeStaysEnded() async throws {
    let rig = try await Rig(Self.loops[0])
    rig.machine.ending.setValue(.ordered)
    await rig.crash()
    for _ in 0..<20 { await rig.pass(after: 20) }
    #expect(rig.starts == 0)
  }

  @Test(arguments: [LoopState.stopped, .succeeded, .failed])
  func aLoopThatIsOverStaysClosed(state: LoopState) async throws {
    var loop = Self.loops[0]
    loop.state = state
    let rig = try await Rig(loop)
    await rig.crash()
    #expect(rig.starts == 0)
  }

  @Test
  func anAttendedLoopWaitsForItsPersonOrAMessage() async throws {
    let rig = try await Rig(
      LoopNode(title: "Main", loopType: .sketch, backend: .nod, state: .running))
    await rig.crash()
    await rig.pass(after: 600)
    #expect(rig.starts == 0)
    #expect(rig.stored?.startTrouble == nil)
    #expect(rig.stored?.state == .running)
  }

  @Test
  func aLoopThatKeepsCrashingIsStartedLaterEachTimeAndThenStopped() async throws {
    let rig = try await Rig(Self.loops[1])
    await rig.crash()
    #expect(rig.starts == 1)

    await rig.crash()
    #expect(rig.starts == 1)
    #expect(rig.stored?.startTrouble != nil)
    await rig.pass(after: 60)
    #expect(rig.starts == 2)

    await rig.crash()
    await rig.pass(after: 200)
    #expect(rig.starts == 2)
    await rig.pass(after: 100)
    #expect(rig.starts == 3)

    await rig.crash()
    for _ in 0..<30 { await rig.pass(after: 60) }
    #expect(rig.starts == 3)
    let node = rig.stored
    #expect(node?.state == .stopped)
    #expect(node?.launchFailure?.title.contains("crashed several times in an hour") == true)
    #expect(node?.launchFailure?.keepsConversation == true)
  }

  @Test
  func aLoopThatCrashesNowAndThenIsStoppedAfterSixTimesInADay() async throws {
    let rig = try await Rig(Self.loops[1])
    for expected in 1...6 {
      await rig.crash()
      #expect(rig.starts == expected)
      await rig.pass(after: SessionLedger.crashWindow + 1)
      if expected == 3 { await rig.restartDaemon() }
    }
    await rig.crash()
    for _ in 0..<30 { await rig.pass(after: 60) }
    #expect(rig.starts == 6)
    #expect(rig.stored?.state == .stopped)
    #expect(
      rig.stored?.launchFailure?.title.contains("crashed more than 6 times in a day") == true)
  }

  @Test
  func aRebootDoesNotForgetTheCrashesOfTheDay() {
    let (id, start) = (UUID(), Date())
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    for hour in 0..<6 {
      #expect(ledger.noteCrash(id, now: start.addingTimeInterval(Double(hour) * 3601)) == nil)
    }
    ledger.adopt(boot: "two")
    #expect(!ledger.isDue(id, now: .distantFuture))
    #expect(ledger.noteCrash(id, now: start.addingTimeInterval(6 * 3601)) == .day)
  }

  @Test
  func aCrashOfYesterdayDoesNotCount() async throws {
    let rig = try await Rig(Self.loops[1])
    for expected in 1...8 {
      await rig.crash()
      #expect(rig.starts == expected)
      await rig.pass(after: SessionLedger.crashDay + 1)
    }
  }

  private enum Closing: CaseIterable { case finish, stop, delete, closeProject, deleteProject }

  @Test(arguments: Closing.allCases, [false, true])
  private func whoClosesALoopWhileItIsStartedAgainWins(
    closing: Closing, isReboot: Bool
  ) async throws {
    let rig = try await Rig(Self.loops[0])
    let (path, id) = (rig.machine.path, rig.node.id)
    rig.machine.whileStarting.setValue { registry in
      let command: DaemonCommand =
        switch closing {
        case .finish: .graphCommand(projectPath: path, command: .nodeCheckApproved(id))
        case .stop: .graphCommand(projectPath: path, command: .stopNode(id))
        case .delete: .graphCommand(projectPath: path, command: .deleteNode(id))
        case .closeProject: .closeProject(path: path)
        case .deleteProject: .deleteProjectGraph(path: path)
        }
      let sender = CommandSender()
      await registry.addConnection(id: sender.id, connection: sender, mode: .v1)
      _ = await registry.apply(command, connectionID: sender.id)
    }
    if isReboot {
      await rig.machine.reboot("two").recoverSessions()
    } else {
      await rig.crash()
    }
    #expect(rig.starts == 1)
    // After a reboot a finished loop is brought back too, for whoever wants to read on.
    #expect(rig.machine.alive.value.isEmpty != (isReboot && closing == .finish))
    let state: LoopState? =
      switch closing {
      case .finish: .succeeded
      case .stop: .stopped
      case .closeProject: .running
      case .delete, .deleteProject: nil
      }
    #expect(rig.stored?.state == state)
  }

  @Test
  func aStartThatDidNotHappenIsTriedAgainAndSpendsNothing() async throws {
    let rig = try await Rig(Self.loops[1])
    rig.machine.outcome.setValue(.directoryMissing)
    await rig.crash()
    rig.machine.outcome.setValue(.settled)
    await rig.pass(after: 10)
    #expect(rig.machine.alive.value == [rig.node.id])
    #expect(rig.starts == 2)
  }

  @Test
  func aRebootWhileALoopWaitsBringsItBack() async throws {
    let rig = try await Rig(Self.loops[1])
    await rig.crash()
    await rig.crash()
    #expect(rig.starts == 1)
    await rig.machine.reboot("two").recoverSessions()
    #expect(rig.starts == 1)
    #expect(rig.machine.launchedIDs == [rig.node.id])
  }

  @Test
  func aLedgerFromBeforeIsStillRead() throws {
    let id = UUID()
    var ledger = SessionLedger()
    ledger.adopt(boot: "one")
    ledger.observe([id: .alive])
    let data = try JSONEncoder().encode(ledger)
    #expect(!String(decoding: data, as: UTF8.self).contains("crashed"))
    #expect(try JSONDecoder().decode(SessionLedger.self, from: data) == ledger)
  }

  @Test(arguments: [true, false])
  func aPaneWhoseSessionCrashedDoesNotFinishTheLoop(crashed: Bool) async {
    let store = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "/tmp/crash", name: "crash"),
        nodes: .init(uniqueElements: Self.loops)),
      onSessionLiveness: { _, _ in .absent }, onSessionCrashed: { _ in crashed })
    await store.handle(.nodeCheckApproved(Self.loops[0].id))
    #expect(await store.graph.nodes[id: Self.loops[0].id]?.isResolved == !crashed)
  }
}

/// Lines as `zmx` 0.6 writes them, one ending each, taken from real sessions.
@Suite
struct SessionEndingTests {
  private static let start = """
    [1] [info] (default): pty spawned session=a pid=7
    [2] [info] (default): client connected fd=10 total=1
    [3] [info] (default): client disconnected fd=10 remaining=0

    """
  private static let end = """
    [5] [info] (default): daemon loop shutdown
    [5] [info] (default): kill received session=a
    [5] [info] (default): shutting down daemon session=a

    """

  private static let sigterm =
    "[4] [info] (default): SIGTERM received, shutting down gracefully session=a\n"
  private static let exited = "[4] [info] (default): shell exited pty_fd=7\n"

  private static let logs: [(String, String?, SessionEnding)] = [
    (start, nil, .crashed),
    (start + exited + end, "7", .byItself),
    (start + exited + end, nil, .ordered),
    (start + exited + end, "8", .ordered),
    // Crashed, then ran again and left no number of its own.
    (
      start + exited + end + start.replacingOccurrences(of: "pid=7", with: "pid=8") + exited + end,
      "7", .ordered
    ),
    (start + sigterm + end, "7", .ordered),
    (start + sigterm + end, nil, .ordered),
    (start + sigterm + exited + end, nil, .ordered),
    // Killed before it could take its number away.
    (start + sigterm + exited + end, "7", .ordered),
    (start + end, nil, .ordered),
    (start + end + start, nil, .crashed),
    ("", nil, .ordered),
  ]

  @Test(arguments: logs)
  func theLogTellsHowASessionEnded(log: String, running: String?, ending: SessionEnding) {
    #expect(SessionEnding.ending(log: log, running: running) == ending)
  }

  @Test(arguments: [
    (nil, SessionEnding.ordered), (0, .ordered), (130, .ordered), (143, .ordered), (137, .crashed),
    (139, .crashed),
    (1, .byItself),
  ])
  func anExitCodeTellsToo(code: Int?, ending: SessionEnding) {
    #expect(SessionEnding.ending(exitCode: code) == ending)
  }

  @Test
  func theLogIsWhereZmxPutsIt() {
    #expect(
      SessionEnding.logFolder(environment: ["ZMX_DIR": "/z", "HOME": "/h"]).path == "/z/logs")
    #expect(
      SessionEnding.logFolder(environment: ["XDG_STATE_HOME": "/s"]).path == "/s/zmx/logs")
    #expect(
      SessionEnding.logFolder(environment: ["HOME": "/h"]).path == "/h/.local/state/zmx/logs")
  }
}
