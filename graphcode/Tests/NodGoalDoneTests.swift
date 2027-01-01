import ComposableArchitecture
import Darwin
import Foundation
import GraphcodeKit
import Testing

@Suite
struct NodGoalDoneTests {
  private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<300 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  private func makeNode(
    title: String = "Worker",
    loopType: LoopType = .goalBased,
    backend: CLISessionBackendKind = .nod,
    goal: String? = "Ship the change",
    predicate: String? = nil,
    createdBy: UUID? = nil,
    state: LoopState = .running
  ) -> LoopNode {
    LoopNode(
      title: title,
      loopType: loopType,
      goal: loopType == .goalBased
        ? GoalSpec(summary: goal ?? "Ship it", predicate: predicate) : nil,
      backend: backend,
      createdBy: createdBy,
      state: state)
  }

  @Test(arguments: [true, false])
  func nodeDoneTellsNodWhenGoalLoopSucceeds(bySelf: Bool) async {
    let notified = LockIsolated<[(UUID, String?)]>([])
    let node = makeNode()
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onNodGoalDone: { target, _ in
        notified.withValue { $0.append((target.id, target.goal?.summary)) }
      })

    await store.handle(.completeNode(node.id, result: "all good", from: bySelf ? node.id : nil))
    await store.finishNodGoalNotifications()

    #expect(await store.graph.nodes[id: node.id]?.state == .succeeded)
    #expect(notified.value.count == 1)
    #expect(notified.value.first?.0 == node.id)
    #expect(notified.value.first?.1 == "Ship the change")
  }

  @Test
  func refusedNodeDoneDoesNotTellNod() async {
    let notified = LockIsolated<[UUID]>([])
    let goalNode = makeNode(title: "Goal")
    let peer = makeNode(title: "Peer", loopType: .turnBased, goal: nil)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [goalNode, peer]),
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })

    // Unrelated peer cannot mark another loop done.
    await store.handle(.completeNode(goalNode.id, result: nil, from: peer.id))
    // Non-goal loop cannot be marked done.
    await store.handle(.completeNode(peer.id, result: nil, from: nil))
    await store.finishNodGoalNotifications()

    #expect(notified.value.isEmpty)
    #expect(await store.graph.nodes[id: goalNode.id]?.state == .running)
  }

  @Test
  func heldLeaderCompletionTellsNodOnlyWhenChildrenSucceed() async {
    let notified = LockIsolated<[UUID]>([])
    let leader = makeNode(title: "Leader")
    let child = makeNode(title: "Child", backend: .claudeCode, createdBy: leader.id)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [leader, child]),
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })

    await store.handle(.completeNode(leader.id, result: "done", from: leader.id))
    await store.finishNodGoalNotifications()

    #expect(await store.graph.nodes[id: leader.id]?.pendingCompletion != nil)
    #expect(notified.value.isEmpty)

    await store.handle(.completeNode(child.id, result: "child done", from: child.id))
    await store.finishNodGoalNotifications()

    #expect(await store.graph.nodes[id: leader.id]?.state == .succeeded)
    #expect(notified.value == [leader.id])
  }

  @Test
  func heldLeaderWithStoppedChildDoesNotTellNod() async {
    let notified = LockIsolated<[UUID]>([])
    let leader = makeNode(title: "Leader")
    let child = makeNode(title: "Child", backend: .claudeCode, createdBy: leader.id)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [leader, child]),
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })

    await store.handle(.completeNode(leader.id, result: "done", from: leader.id))
    await store.handle(.stopNode(child.id))
    await store.finishNodGoalNotifications()

    #expect(await store.graph.nodes[id: leader.id]?.state == .running)
    #expect(notified.value.isEmpty)
  }

  @Test(arguments: [false, true])
  func predicateNodeDoneTellsNodOnlyWhenPredicatePasses(passes: Bool) async {
    let notified = LockIsolated<[UUID]>([])
    let checked = LockIsolated(false)
    let node = makeNode(predicate: "make test")
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onEvaluatePredicate: { _ in
        checked.setValue(true)
        return passes
      },
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })

    await store.handle(.completeNode(node.id, result: nil, from: node.id))
    #expect(await eventually { checked.value })
    if passes {
      #expect(await eventually { await store.graph.nodes[id: node.id]?.state == .succeeded })
    }
    await store.finishNodGoalNotifications()

    #expect(notified.value == (passes ? [node.id] : []))
  }

  @Test
  func failedNonNodAndRemoteDoNotTellNod() async {
    let notified = LockIsolated<[UUID]>([])
    let claude = makeNode(title: "Claude", backend: .claudeCode)
    let localStore = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [claude]),
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })
    await localStore.handle(.completeNode(claude.id, result: nil, from: claude.id))
    await localStore.finishNodGoalNotifications()

    let remoteNode = makeNode(title: "RemoteNod")
    let remoteStore = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "ssh://dev@box/srv/app", name: "app"), nodes: [remoteNode]),
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })
    await remoteStore.handle(.completeNode(remoteNode.id, result: nil, from: remoteNode.id))
    await remoteStore.finishNodGoalNotifications()

    #expect(notified.value.isEmpty)
  }

  @Test
  func slowOrUnreachableNodDoesNotBlockNodeDone() async {
    let started = LockIsolated(false)
    let gate = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let node = makeNode()
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onNodGoalDone: { _, _ in
        started.setValue(true)
        await withCheckedContinuation { continuation in
          gate.setValue(continuation)
        }
      })

    await store.handle(.completeNode(node.id, result: "done", from: node.id))
    #expect(await store.graph.nodes[id: node.id]?.state == .succeeded)
    #expect(await eventually { started.value && gate.value != nil })
    gate.value?.resume()
    await store.finishNodGoalNotifications()
  }

  @Test
  func markGoalDoneForRoundTripsWithGoalAndAttribution() throws {
    let targeted = NodCommand.markGoalDoneFor(.init(goal: "Ship it", by: .loop))
    let line = try targeted.line()
    let decoded = try NodProtocol.makeDecoder().decode(NodCommand.self, from: line)
    #expect(decoded == targeted)
    let text = try #require(String(bytes: line, encoding: .utf8))
    #expect(text.contains("\"type\":\"markGoalDone\""))
    #expect(text.contains("\"goal\":\"Ship it\""))
    #expect(text.contains("\"by\":\"loop\""))

    let bare = try NodProtocol.makeDecoder().decode(
      NodCommand.self, from: Data("{\"type\":\"markGoalDone\"}".utf8))
    #expect(bare == .markGoalDone)
  }

  @Test
  func nativeGoalVerdictDoesNotSendMarkGoalDoneBackToNod() async {
    let notified = LockIsolated<[UUID]>([])
    let node = makeNode(goal: "The doc reads well")
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onReadGoalVerdict: { _, _ in GoalVerdict(met: true, detail: "all clauses met") },
      onNodGoalDone: { target, _ in notified.withValue { $0.append(target.id) } })

    await store.evaluateGoal(node.id)
    await store.finishNodGoalNotifications()

    let resolved = await store.graph.nodes[id: node.id]
    #expect(resolved?.state == .succeeded)
    #expect(resolved?.resolution?.basis == .nativeGoal)
    #expect(notified.value.isEmpty)
  }

  @Test
  func markGoalDoneCommandAttributesLoopPredicateAndPerson() {
    var loopNode = makeNode(goal: "Ship it")
    loopNode.resolution = LoopResolution(basis: .agentReported)
    #expect(
      NodControlClient.markGoalDoneCommand(for: loopNode)
        == .markGoalDoneFor(.init(goal: "Ship it", by: .loop)))

    loopNode.resolution = LoopResolution(basis: .predicate)
    #expect(
      NodControlClient.markGoalDoneCommand(for: loopNode)
        == .markGoalDoneFor(.init(goal: "Ship it", by: .predicate)))

    loopNode.resolution = LoopResolution(basis: .human)
    #expect(
      NodControlClient.markGoalDoneCommand(for: loopNode)
        == .markGoalDoneFor(.init(goal: "Ship it", by: .person)))
  }

  @Test
  func setGoalRoundTrips() throws {
    let command = NodCommand.setGoal(.init(goal: "Ship step two"))
    let line = try command.line()
    let decoded = try NodProtocol.makeDecoder().decode(NodCommand.self, from: line)
    #expect(decoded == command)
    let text = try #require(String(bytes: line, encoding: .utf8))
    #expect(text.contains("\"type\":\"setGoal\""))
    #expect(text.contains("\"goal\":\"Ship step two\""))
  }

  @Test
  func updateNodeGoalTellsNodAndPreservesOrderWithDone() async {
    let events = LockIsolated<[String]>([])
    let reopened = LockIsolated(false)
    let firstDoneStarted = LockIsolated(false)
    let releaseFirstDone = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let thirdSetStarted = LockIsolated(false)
    let releaseThirdSet = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let node = makeNode(goal: "First goal")
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onEnsureSession: { _, _ in reopened.setValue(true) },
      onNodGoalDone: { target, _ in
        let summary = target.goal?.summary ?? ""
        if summary == "First goal" {
          firstDoneStarted.setValue(true)
          await withCheckedContinuation { continuation in
            releaseFirstDone.setValue(continuation)
          }
        }
        events.withValue { $0.append("done:\(summary)") }
      },
      onNodGoalChanged: { target, _ in
        let summary = target.goal?.summary ?? ""
        if summary == "Third goal" {
          thirdSetStarted.setValue(true)
          await withCheckedContinuation { continuation in
            releaseThirdSet.setValue(continuation)
          }
        }
        events.withValue { $0.append("set:\(summary)") }
      })

    await store.handle(.completeNode(node.id, result: "first done", from: node.id))
    #expect(await eventually { firstDoneStarted.value && releaseFirstDone.value != nil })

    // Reopen with a new goal while the first `markGoalDone` is still in flight.
    await store.handle(.updateNode(node.id, update: NodeUpdate(goalSummary: "Second goal")))
    #expect(await store.graph.nodes[id: node.id]?.state == .running)
    #expect(await store.graph.nodes[id: node.id]?.goal?.summary == "Second goal")
    releaseFirstDone.value?.resume()
    await store.finishNodGoalNotifications()
    #expect(await eventually { reopened.value })

    // Update the running loop's goal, hold `setGoal`, and complete before it returns.
    await store.handle(.updateNode(node.id, update: NodeUpdate(goalSummary: "Third goal")))
    #expect(await eventually { thirdSetStarted.value && releaseThirdSet.value != nil })
    await store.handle(.completeNode(node.id, result: "third done", from: node.id))
    releaseThirdSet.value?.resume()
    await store.finishNodGoalNotifications()

    #expect(
      events.value == [
        "done:First goal",
        "set:Second goal",
        "set:Third goal",
        "done:Third goal",
      ])
  }

  @Test
  func promoteToGoalLoopTellsNod() async {
    let changed = LockIsolated<[(UUID, String?)]>([])
    let node = makeNode(title: "Main", loopType: .sketch, goal: nil, state: .idle)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onNodGoalChanged: { target, _ in
        changed.withValue { $0.append((target.id, target.goal?.summary)) }
      })

    await store.handle(
      .promoteNode(
        node.id, promotion: .goal(GoalSpec(summary: "Build the bridge")), promotedBy: nil))
    await store.finishNodGoalNotifications()

    #expect(changed.value.count == 1)
    #expect(changed.value.first?.0 == node.id)
    #expect(changed.value.first?.1 == "Build the bridge")
  }

  @Test
  func remoteAndNonNodGoalUpdatesDoNotTellNod() async {
    let changed = LockIsolated<[UUID]>([])
    let claude = makeNode(title: "Claude", backend: .claudeCode)
    let localStore = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [claude]),
      onNodGoalChanged: { target, _ in changed.withValue { $0.append(target.id) } })
    await localStore.handle(
      .updateNode(claude.id, update: NodeUpdate(goalSummary: "New claude goal")))
    await localStore.finishNodGoalNotifications()

    let remoteNode = makeNode(title: "RemoteNod")
    let remoteStore = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: "ssh://dev@box/srv/app", name: "app"), nodes: [remoteNode]),
      onNodGoalChanged: { target, _ in changed.withValue { $0.append(target.id) } })
    await remoteStore.handle(
      .updateNode(remoteNode.id, update: NodeUpdate(goalSummary: "New remote goal")))
    await remoteStore.finishNodGoalNotifications()

    #expect(changed.value.isEmpty)
  }

  @Test
  func updateGoalThenNodeDoneWritesGoalAndSendsControlCommands() async throws {
    let dir = URL(fileURLWithPath: "/tmp/ngd-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let socketPath = dir.appendingPathComponent("control.sock").path
    let received = LockIsolated<[NodCommand]>([])
    let serverTask = try startControlServer(at: socketPath, expectedCount: 2, into: received)

    let node = makeNode(goal: "Initial goal")
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
      onNodGoalDone: { target, _ in
        _ = await NodControlClient.send(
          NodControlClient.markGoalDoneCommand(for: target), socketPath: socketPath)
      },
      onNodGoalChanged: { target, _ in
        _ = NodRuntimeLocator.writeGoal(of: target)
        guard let summary = target.goal?.summary else { return }
        _ = await NodControlClient.send(.setGoal(.init(goal: summary)), socketPath: socketPath)
      })

    await store.handle(.updateNode(node.id, update: NodeUpdate(goalSummary: "Updated goal")))
    await store.handle(.completeNode(node.id, result: "done", from: node.id))
    await store.finishNodGoalNotifications()
    await serverTask.value

    #expect(
      received.value == [
        .setGoal(.init(goal: "Updated goal")),
        .markGoalDoneFor(.init(goal: "Updated goal", by: .loop)),
      ])
    let goalFile = NodRuntimeLocator.stateDirectory(forNodeID: node.id)
      .appendingPathComponent(NodProtocol.goalFileName)
    let written = try String(contentsOf: goalFile, encoding: .utf8)
    #expect(written == "Updated goal")
  }
}

private func startControlServer(
  at socketPath: String, expectedCount: Int, into received: LockIsolated<[NodCommand]>
) throws -> Task<Void, Never> {
  let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
  #expect(serverFD >= 0)
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
  let capacity = MemoryLayout.size(ofValue: address.sun_path)
  withUnsafeMutablePointer(to: &address.sun_path) { field in
    field.withMemoryRebound(to: CChar.self, capacity: capacity) { pointer in
      _ = socketPath.withCString { strncpy(pointer, $0, capacity - 1) }
    }
  }
  let bound = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  #expect(bound == 0)
  #expect(listen(serverFD, 4) == 0)

  return Task.detached {
    defer { close(serverFD) }
    for _ in 0..<expectedCount {
      let clientFD = accept(serverFD, nil, nil)
      guard clientFD >= 0 else { break }
      defer { close(clientFD) }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 512)
      while !data.contains(UInt8(ascii: "\n")) {
        let count = read(clientFD, &buffer, buffer.count)
        guard count > 0 else { break }
        data.append(contentsOf: buffer[0..<count])
      }
      if let line = data.split(separator: UInt8(ascii: "\n")).first,
        let command = try? NodProtocol.makeDecoder().decode(NodCommand.self, from: Data(line))
      {
        received.withValue { $0.append(command) }
      }
      let reply = Data("{\"ok\":true}\n".utf8)
      _ = reply.withUnsafeBytes { bytes in
        Darwin.send(clientFD, bytes.baseAddress!, reply.count, 0)
      }
    }
  }
}
