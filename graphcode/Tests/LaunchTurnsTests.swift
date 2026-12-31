import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct LaunchTurnsTests {
  private final class Counter: Sendable {
    let now = LockIsolated((running: 0, most: 0, done: 0))

    func start(for duration: Duration = .milliseconds(5)) async {
      now.withValue {
        $0.running += 1
        $0.most = max($0.most, $0.running)
      }
      try? await Task.sleep(for: duration)
      now.withValue {
        $0.running -= 1
        $0.done += 1
      }
    }
  }

  @Test
  func noMoreThanTheLimitStartAtOnceAndAllGetTheirTurn() async {
    let turns = LaunchTurns(limit: 5)
    // The second round has as many at once, so every turn was given back.
    for _ in 0..<2 {
      let counter = Counter()
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<60 { group.addTask { await turns.run { await counter.start() } } }
      }
      #expect(counter.now.value.done == 60)
      #expect(counter.now.value.most == 5)
    }
  }

  @Test
  func aStartThatHangsGivesItsTurnBack() async {
    let turns = LaunchTurns(limit: 2, longest: .milliseconds(100))
    let hung = (0..<2).map { _ in
      Task { await turns.run { try? await Task.sleep(for: .seconds(600)) } }
    }
    try? await Task.sleep(for: .milliseconds(20))
    let counter = Counter()
    let others = await withDeadline(.seconds(20)) {
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<10 { group.addTask { await turns.run { await counter.start() } } }
      }
    }
    #expect(others != nil)
    #expect(counter.now.value.done == 10)
    // What comes back late, while others wait, gives nothing back a second time.
    let after = Counter()
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<12 {
        group.addTask { await turns.run { await after.start(for: .milliseconds(30)) } }
      }
      group.addTask {
        try? await Task.sleep(for: .milliseconds(40))
        for task in hung { task.cancel() }
      }
    }
    #expect(after.now.value.most == 2)
  }

  @Test
  func theTurnIsFreeOnceTheTerminalIsClosed() async {
    let turns = LaunchTurns(limit: 1)
    let first = Task {
      await turns.run {
        await LaunchTurns.terminalIsClosed()
        try? await Task.sleep(for: .seconds(600))
      }
    }
    let second = await withDeadline(.seconds(20)) { await turns.run {} }
    #expect(second != nil)
    first.cancel()
  }

  /// Loops that all end at once are tried again at once, too.
  @Test
  func laterTriesOfAStartTakeTurnsOfTheirOwn() async {
    let turns = LaunchTurns(limit: 3)
    let counter = Counter()
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<20 {
        group.addTask {
          await turns.run {
            await LaunchTurns.terminalIsClosed()
            for _ in 0..<2 {
              let launched = await LaunchTurns.again {
                await counter.start()
                await LaunchTurns.terminalIsClosed()
                return true
              }
              #expect(launched)
            }
          }
        }
      }
    }
    #expect(counter.now.value.done == 40)
    #expect(counter.now.value.most == 3)
    #expect(await LaunchTurns.again { false } == false)
  }

  @Test
  func aLaterTryOfAStartWithoutATurnDoesNotWait() async {
    let turns = LaunchTurns(limit: 1)
    let holder = Task { await turns.run { try? await Task.sleep(for: .seconds(600)) } }
    try? await Task.sleep(for: .milliseconds(20))
    let launched = await withDeadline(.seconds(20)) { await LaunchTurns.again { true } }
    #expect(launched == true)
    holder.cancel()
  }

  /// A graph that comes back, and in the middle of it one loop that a person restarts.
  @Test
  func onlyTheStartsOfAWholeGraphTakeTurns() async throws {
    var nodes = (0..<4).map {
      LoopNode(title: "Loop \($0)", loopType: .timeBased, firstInstruction: "/loop 1h Look")
    }
    // Not started with the graph: it waits for a person's restart.
    nodes[3].state = .stopped
    nodes[3].launchFailure = LaunchFailure(executable: "claude", backend: .claudeCode)
    let waits = LockIsolated<[(title: String, takesTurn: Bool)]>([])
    let store = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "/tmp/p", name: "p"),
        nodes: .init(uniqueElements: nodes)),
      onEnsureSession: { node, _ in
        waits.withValue { $0.append((node.title, LaunchTurns.isStillWanted != nil)) }
      })
    await store.ensureUnattendedSessions()
    await store.ensureUnattendedSessionsAlive()
    #expect(waits.value.count == 6)
    #expect(waits.value.allSatisfy { $0.takesTurn })
    waits.setValue([])
    await store.handle(.restartNode(nodes[3].id))
    #expect(waits.value.map(\.title) == ["Loop 3"])
    #expect(waits.value.allSatisfy { !$0.takesTurn })
  }

  private enum End: CaseIterable { case deleted, stopped, compositeStopped }

  /// The one place is taken, so all loops of the graph wait. One of them ends before its turn.
  @Test(arguments: End.allCases)
  private func aLoopThatEndsWhileItWaitsIsNotStarted(end: End) async throws {
    let turns = LaunchTurns(limit: 1)
    let gate = AsyncStream<Void>.makeStream()
    let first = Task { await turns.run { for await _ in gate.stream {} } }
    try await Task.sleep(for: .milliseconds(50))

    func loop(_ title: String) -> LoopNode {
      LoopNode(
        title: title, loopType: .timeBased, firstInstruction: "/loop 1h Look", state: .running)
    }
    let (stays, ends, child) = (loop("Stays"), loop("Ends"), loop("Child"))
    let composite = LoopNode(
      title: "Composite", loopType: .composite,
      subGraph: LoopGraph(project: ProjectRef(path: "sub", name: "sub"), nodes: [child]),
      pilotState: .armed, state: .running)
    let started = LockIsolated<[String]>([])
    let starts = LockIsolated<[Task<Void, Never>]>([])
    let store = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [stays, ends, composite]),
      onEnsureSession: { node, _ in
        guard let isStillWanted = LaunchTurns.isStillWanted else { return }
        let start = Task.detached {
          await turns.run(if: isStillWanted) { started.withValue { $0.append(node.title) } }
        }
        starts.withValue { $0.append(start) }
      },
      onTerminateSession: { _, _ in })
    await store.ensureUnattendedSessionsAlive()
    #expect(starts.value.count == 3)
    #expect(started.value.isEmpty)
    switch end {
    case .deleted: await store.handle(.deleteNode(ends.id))
    case .stopped: await store.handle(.stopNode(ends.id))
    case .compositeStopped: await store.handle(.stopNode(composite.id))
    }
    gate.continuation.finish()
    await first.value
    for start in starts.value { await start.value }
    #expect(
      Set(started.value) == (end == .compositeStopped ? ["Stays", "Ends"] : ["Stays", "Child"]))
  }
}
