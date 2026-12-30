import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// A chat that was open during an update comes on to the installed Nod by itself, when nothing
/// is lost by it.
@Suite
struct NodRenewalTests {
  /// One chat's runtime, as the renewal meets it.
  private final class Runtime: Sendable {
    let log = LockIsolated(NodLog())
    let process = LockIsolated<Int32?>(100)
    let isWriting = LockIsolated(false)
    let runsCommand = LockIsolated(false)
    let isShortOfMemory = LockIsolated(false)
    let comesBack = LockIsolated(true)
    let installed = LockIsolated<String?>("new")
    let told = LockIsolated(0)
    let steps = LockIsolated<[String]>([])

    init(program: String? = "old") { start(program) }

    func start(_ program: String?) {
      var fields: [String: Any] = [
        "engine": "codex", "model": "m", "conversationID": "c", "resumed": false,
      ]
      fields["program"] = program
      log.withValue { [fields] in _ = $0.add("sessionStarted", fields) }
    }

    func restart() -> Bool {
      steps.withValue { $0.append("restart") }
      process.setValue(nil)
      if comesBack.value {
        process.setValue(200)
        start(installed.value)
      }
      return true
    }

    var renewal: NodRenewal {
      NodRenewal(
        hands: .init(
          installed: { self.installed.value },
          chat: { _ in
            .init(
              fold: NodSessionFold(records: self.log.value.records), isWriting: self.isWriting.value
            )
          },
          process: { _ in self.process.value },
          runsCommand: { _ in self.runsCommand.value },
          isShortOfMemory: { self.isShortOfMemory.value },
          sayNotBack: { _ in self.told.withValue { $0 += 1 } },
          pause: .milliseconds(1)))
    }

    func renews(_ reason: NodRenewal.Reason = .update, with renewal: NodRenewal? = nil) async
      -> Bool
    {
      await (renewal ?? self.renewal).renew(
        NodRenewalTests.node(), projectPath: "/tmp/p", because: reason
      ) { self.restart() }
    }
  }

  private static let nodeID = UUID()
  private static func node(_ backend: CLISessionBackendKind = .nod) -> LoopNode {
    LoopNode(id: nodeID, title: "Chat", loopType: .sketch, backend: backend)
  }

  @Test func anIdleChatOnAnEarlierNodIsRenewedOnce() async {
    for program in ["old", nil] {
      let runtime = Runtime(program: program)
      let renewal = runtime.renewal
      #expect(await runtime.renews(with: renewal))
      #expect(await !runtime.renews(with: renewal))
      #expect(runtime.steps.value == ["restart"])
      #expect(runtime.told.value == 0)
    }
  }

  @Test func aChatOnTheInstalledNodIsLeftAlone() async {
    #expect(await !Runtime(program: "new").renews())
    let unknown = Runtime()
    unknown.installed.setValue(nil)
    #expect(await !unknown.renews())
    #expect(unknown.steps.value.isEmpty)
  }

  @Test func aChatAtWorkWaits() async {
    let turn = Runtime()
    turn.log.withValue { $0.turn(1) }
    #expect(await !turn.renews())
    #expect(await !turn.renews(.message))
    turn.log.withValue { $0.endTurn(1) }
    #expect(await turn.renews())

    let queued = Runtime()
    queued.log.withValue {
      _ = $0.add(
        "queueChanged",
        ["items": [["id": "q", "text": "Next", "attachments": [String](), "held": false]]])
    }
    #expect(await !queued.renews())
    #expect(await !queued.renews(.message))
    queued.log.withValue { _ = $0.add("queueChanged", ["items": [[String: String]]()]) }
    #expect(await queued.renews())

    let command = Runtime()
    command.runsCommand.setValue(true)
    #expect(await !command.renews())
    #expect(await !command.renews(.message))
  }

  @Test func aTurnThatBeginsDuringTheLookIsNotCut() async {
    let runtime = Runtime()
    var hands = NodRenewal.Hands()
    hands.installed = { "new" }
    hands.chat = { _ in .init(fold: NodSessionFold(records: runtime.log.value.records)) }
    hands.process = { _ in 100 }
    hands.isShortOfMemory = { false }
    hands.runsCommand = { _ in
      runtime.log.withValue { $0.turn(1) }
      return false
    }
    #expect(await !runtime.renews(with: NodRenewal(hands: hands)))
    #expect(runtime.steps.value.isEmpty)
  }

  @Test func wordsInTheBoxHoldAnUpdateBackAndNotAMessage() async {
    let runtime = Runtime()
    runtime.isWriting.setValue(true)
    #expect(await !runtime.renews())
    #expect(await runtime.renews(.message))
  }

  @Test func nothingIsStartedWhileMemoryIsShortAndItIsTriedLater() async {
    let runtime = Runtime()
    let renewal = runtime.renewal
    runtime.isShortOfMemory.setValue(true)
    #expect(await !runtime.renews(with: renewal))
    #expect(runtime.steps.value.isEmpty)
    runtime.isShortOfMemory.setValue(false)
    #expect(await runtime.renews(with: renewal))
  }

  @Test func aChatThatDoesNotComeBackIsToldOnceAndNotTriedAgain() async {
    let runtime = Runtime()
    let renewal = runtime.renewal
    runtime.comesBack.setValue(false)
    #expect(await !runtime.renews(with: renewal))
    runtime.process.setValue(300)
    #expect(await !runtime.renews(with: renewal))
    #expect(runtime.steps.value == ["restart"])
    #expect(runtime.told.value == 1)

    runtime.comesBack.setValue(true)
    runtime.installed.setValue("newer")
    #expect(await runtime.renews(with: renewal))
  }

  @Test func otherLoopsAndHostsAreLeftAlone() async {
    let runtime = Runtime()
    for (node, path) in [
      (Self.node(.claudeCode), "/tmp/p"), (Self.node(), "ssh://dev@box/srv/app"),
    ] {
      #expect(
        await !runtime.renewal.renew(node, projectPath: path, because: .message) {
          runtime.restart()
        })
    }
    #expect(runtime.steps.value.isEmpty)
  }

  @Test func whatRunsBelowTheEngineIsACommand() {
    #expect(!NodRenewal.runsCommand(below: 10, in: "   10     1\n   11    10\n   20     1\n"))
    #expect(NodRenewal.runsCommand(below: 10, in: "   10     1\n   11    10\n   12    11\n"))
    #expect(!NodRenewal.runsCommand(below: 10, in: "   21    20\n   22    21\n   11    10\n"))
  }

  @Test func writingCountsOnlyWhileItsAppIsThere() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-writing-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(!NodRenewal.isWriting(in: folder))
    NodRenewal.setWriting(true, in: folder)
    #expect(NodRenewal.isWriting(in: folder))
    NodRenewal.setWriting(false, in: folder)
    #expect(!NodRenewal.isWriting(in: folder))
    try Data("99999999".utf8).write(to: folder.appendingPathComponent("writing"))
    #expect(!NodRenewal.isWriting(in: folder))
  }

  @Test func theChatSaysThatItDidNotComeBack() throws {
    let log = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-notback-\(UUID().uuidString.prefix(8)).jsonl")
    defer { try? FileManager.default.removeItem(at: log) }
    let runtime = Runtime()
    var lines = Data()
    for record in runtime.log.value.records {
      lines += try NodProtocol.makeEncoder().encode(record) + Data("\n".utf8)
    }
    try lines.write(to: log)
    let last = try #require(NodSessionLog.fold(ofLogAt: log).lastSeq)
    NodRenewal.sayNotBack(in: log)
    let fold = NodSessionLog.fold(ofLogAt: log)
    #expect(fold.lastSeq == last + 1)
    #expect(fold.failure?.message.hasPrefix("Nod has not started again") == true)
    #expect(fold.presence == .awaitingInput)
  }

  // MARK: The store

  private func store(_ runtime: Runtime, chats: Int = 1) -> GraphStore {
    var graph = LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"))
    for index in 0..<chats {
      graph.nodes.append(
        LoopNode(
          id: index == 0 ? Self.nodeID : UUID(), title: "Chat \(index)", loopType: .sketch,
          backend: .nod))
    }
    for id in graph.nodes.ids { graph.nodes[id: id]?.state = .running }
    return GraphStore(
      graph: graph, renewal: runtime.renewal,
      onRestartSession: { _, _ in runtime.restart() },
      onDeliverMessage: { _, text, _ in
        runtime.steps.withValue { $0.append("message \(runtime.process.value ?? 0)") }
        return .typed
      })
  }

  @Test func messagesRestartTheChatFirstAndThenGoOutOnceEach() async throws {
    let runtime = Runtime()
    let store = store(runtime)
    for text in ["Hello", "Again"] {
      await store.handle(.messageNode(Self.nodeID, text: text, from: nil, followUp: nil))
    }
    try await store.settle(within: .seconds(5))
    #expect(runtime.steps.value == ["restart", "message 200", "message 200"])
    #expect(await store.graph.nodes[id: Self.nodeID]?.sessionRestarts == 1)
  }

  @Test func aMessageToAChatAtWorkGoesToTheNodItHas() async throws {
    let runtime = Runtime()
    runtime.log.withValue { $0.turn(1) }
    let store = store(runtime)
    await store.handle(.messageNode(Self.nodeID, text: "Hello", from: nil, followUp: nil))
    try await store.settle(within: .seconds(5))
    #expect(runtime.steps.value == ["message 100"])
  }

  @Test func anUpdateRenewsOneChatAtATime() async {
    let runtime = Runtime()
    let store = store(runtime, chats: 3)
    #expect(await store.renewNextChat())
    #expect(runtime.steps.value == ["restart"])
    #expect(await store.graph.nodes.map(\.sessionRestarts) == [1, 0, 0])
  }
}
