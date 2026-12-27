import ComposableArchitecture
import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit

/// A composite's graph is saved under a made-up path, `<title>-subgraph`. A loop in it runs
/// where the project runs, so on a remote project every effect needs the project's own path.
@Suite
struct SubGraphProjectPathTests {
  struct Place: CustomTestStringConvertible, Sendable {
    let project: String
    let depth: Int
    let expected: String

    var isRemote: Bool { RemoteProjectLocation.parse(projectPath: project) != nil }
    var testDescription: String { "\(project), \(depth) deep" }
  }

  static let ssh = "ssh://dev@box.example/srv/app"
  static let codespace = "codespace://demo-space/workspaces/app"
  static let subGraphPath = "Inner-subgraph"

  static let places = [
    Place(project: ssh, depth: 1, expected: ssh),
    Place(project: ssh, depth: 2, expected: ssh),
    Place(project: codespace, depth: 1, expected: codespace),
    Place(project: codespace, depth: 2, expected: codespace),
    Place(project: "/tmp/app", depth: 1, expected: subGraphPath),
    Place(project: "/tmp/app", depth: 2, expected: subGraphPath),
  ]

  private final class Calls: Sendable {
    let all = LockIsolated<[String]>([])

    func add(_ effect: String, _ path: String?) {
      all.withValue { $0.append("\(effect) \(path ?? "nil")") }
    }

    func wait(for effect: String) async {
      for _ in 0..<400 where !all.value.contains(where: { $0.hasPrefix(effect + " ") }) {
        try? await Task.sleep(for: .milliseconds(20))
      }
    }

    var unique: Set<String> { Set(all.value) }
  }

  private struct Setup {
    let store: GraphStore
    let calls: Calls
    let texts: LockIsolated<[String]>
    let saved: LockIsolated<[LoopGraph]>
  }

  private func setup(
    _ place: Place, _ workers: [LoopNode], delivers: Bool = true, predicatePasses: Bool = false
  ) -> Setup {
    var nodes = workers
    for level in 0..<place.depth {
      let title = level == 0 ? "Inner" : "Outer"
      var composite = LoopNode(
        title: title, loopType: .composite,
        subGraph: LoopGraph(
          project: ProjectRef(path: "\(title)-subgraph", name: title),
          nodes: IdentifiedArray(uniqueElements: nodes)))
      composite.pilotState = .piloted
      composite.state = .running
      nodes = [composite]
    }
    let calls = Calls()
    let texts = LockIsolated<[String]>([])
    let saved = LockIsolated<[LoopGraph]>([])
    let store = GraphStore(
      graph: LoopGraph(
        project: ProjectRef(path: place.project, name: "app"),
        nodes: IdentifiedArray(uniqueElements: nodes)),
      onGraphChanged: { graph in saved.withValue { $0.append(graph) } },
      onTerminateSession: { calls.add("terminate", $1) },
      onRestartSession: {
        calls.add("restart", $1)
        return true
      },
      onCheckPredicate: {
        calls.add("predicate", $0.workingDirectory)
        return PredicateOutcome(passed: predicatePasses, outputTail: "2 tests failed")
      },
      onDeliverMessage: { _, text, path in
        texts.withValue { $0.append(text) }
        calls.add("deliver", path)
        return MessageDelivery(delivers)
      },
      onAwaitRenameWindow: {
        calls.add("window", $1)
        return true
      },
      onCaptureScript: {
        calls.add("capture", $0.workingDirectory)
        return "tree-1"
      },
      onReadUsage: {
        calls.add("usage", $1)
        return nil
      },
      onReadCurrentSessionTitle: {
        calls.add("currentTitle", $1)
        return nil
      },
      onReadPresence: {
        calls.add("presence", $1)
        return PresenceReading(presence: .idle, confidence: .reported)
      },
      onReadGoalVerdict: {
        calls.add("verdict", $1)
        return nil
      },
      onSessionLiveness: {
        calls.add("liveness", $1)
        return .live
      },
      onAppendMemory: { _, entry in texts.withValue { $0.append(entry) } },
      onSyncSessionTitle: { _, title in calls.add("syncTitle", title) },
      onMailroomEnabled: { true })
    return Setup(store: store, calls: calls, texts: texts, saved: saved)
  }

  private func turnLoop(_ backend: CLISessionBackendKind = .claudeCode) -> LoopNode {
    var node = LoopNode(title: "Worker", loopType: .turnBased, checkDescription: "?")
    node.backend = backend
    node.state = .running
    return node
  }

  private func goalLoop(_ goal: GoalSpec) -> LoopNode {
    var node = LoopNode(title: "Worker", loopType: .goalBased, goal: goal)
    node.state = .running
    return node
  }

  @Test(arguments: places)
  func aMessageIsTyped(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    await setup.store.handle(
      .messageNode(worker.id, text: "look at the queue", from: nil, followUp: nil))
    #expect(setup.calls.all.value == ["deliver \(place.expected)"])
  }

  @Test(arguments: places)
  func aStopThatCannotBeSaidEndsTheSession(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker], delivers: false)
    await setup.store.handle(.stopNode(worker.id))
    #expect(
      setup.calls.all.value == ["deliver \(place.expected)", "terminate \(place.expected)"])
  }

  @Test(arguments: places)
  func aDeletedLoopsSessionEnds(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    await setup.store.handle(.deleteNode(worker.id))
    #expect(setup.calls.all.value == ["terminate \(place.expected)"])
  }

  @Test(arguments: places)
  func aRestart(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    await setup.store.handle(.restartNode(worker.id))
    #expect(setup.calls.all.value == ["restart \(place.expected)"])
  }

  @Test(arguments: places)
  func aClaudeRename(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    await SessionNaming.$rampOverride.withValue(true) {
      await setup.store.handle(.renameNode(worker.id, title: "Fix login"))
      await setup.calls.wait(for: place.isRemote ? "deliver" : "syncTitle")
    }
    #expect(
      setup.calls.all.value
        == (place.isRemote
          ? ["deliver \(place.expected)"]
          : ["currentTitle \(place.expected)", "syncTitle Fix login"]))
  }

  @Test(arguments: places)
  func aCopilotRename(_ place: Place) async {
    let worker = turnLoop(.copilotCLI)
    let setup = setup(place, [worker])
    await SessionNaming.$rampOverride.withValue(true) {
      await setup.store.handle(.renameNode(worker.id, title: "Fix login"))
      await setup.calls.wait(for: "deliver")
    }
    #expect(
      setup.calls.all.value == ["window \(place.expected)", "deliver \(place.expected)"])
  }

  @Test(arguments: places)
  func aFailingGoalCheck(_ place: Place) async {
    let worker = goalLoop(
      GoalSpec(
        summary: "ship it", predicate: "make test", pollIntervalSeconds: 1,
        skipsUnchangedWorkspace: true))
    let setup = setup(place, [worker])
    await setup.store.ensureUnattendedSessions()
    await setup.calls.wait(for: "deliver")
    #expect(
      setup.calls.unique == [
        "capture \(place.expected)",
        "predicate \(place.isRemote ? "nil" : place.expected)",
        "presence \(place.expected)", "liveness \(place.expected)",
        "deliver \(place.expected)",
      ])
  }

  @Test(arguments: places)
  func aGoalInWordsWithABudget(_ place: Place) async {
    let worker = goalLoop(
      GoalSpec(summary: "ship it", pollIntervalSeconds: 1, tokenBudget: 100))
    let setup = setup(place, [worker])
    await setup.store.ensureUnattendedSessions()
    await setup.calls.wait(for: "verdict")
    #expect(
      setup.calls.unique == ["usage \(place.expected)", "verdict \(place.expected)"])
  }

  @Test(arguments: places)
  func commandsWrittenForALoopNameTheProject(_ place: Place) async {
    let worker = goalLoop(
      GoalSpec(summary: "ship it", predicate: "true", pollIntervalSeconds: 1))
    let setup = setup(place, [worker], predicatePasses: true)
    await setup.store.ensureUnattendedSessions()
    await setup.calls.wait(for: "deliver")
    let ask = setup.texts.value.first { $0.contains("graphcode mail post") }
    #expect(ask?.contains("graphcode mail post \(place.expected)") == true)
  }

  @Test(arguments: places)
  func aLoopMadeByALoopKnowsWhereToReport(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    var draft = NodeDraft(title: "Helper", loopType: .turnBased, firstInstruction: "Work")
    draft.createdBy = worker.id
    let innerID = await innerComposite(of: setup.store).id
    await setup.store.handle(.subGraphCommand(nodeID: innerID, command: .createNode(draft)))
    #expect(
      setup.texts.value.contains {
        $0.contains("graphcode node send \(place.expected) \(worker.id.uuidString)")
      })
  }

  @Test(arguments: places)
  func theSavedGraphKeepsItsOwnPath(_ place: Place) async {
    let worker = turnLoop()
    let setup = setup(place, [worker])
    await setup.store.handle(.restartNode(worker.id))
    await setup.store.handle(
      .messageNode(worker.id, text: "look at the queue", from: nil, followUp: nil))
    #expect(await innerComposite(of: setup.store).subGraph?.project.path == Self.subGraphPath)
    #expect(!setup.saved.value.isEmpty)
    for graph in setup.saved.value {
      #expect(graph.project.path == place.project)
      #expect(Self.inner(of: graph).subGraph?.project.path == Self.subGraphPath)
    }
  }

  private func innerComposite(of store: GraphStore) async -> LoopNode {
    Self.inner(of: await store.graph)
  }

  private static func inner(of graph: LoopGraph) -> LoopNode {
    var node = graph.nodes[0]
    while let next = node.subGraph?.nodes.first(where: { $0.loopType == .composite }) {
      node = next
    }
    return node
  }
}
