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
    let renews = LockIsolated(false)
    let takesOver = LockIsolated(true)
    let now = LockIsolated(Date(timeIntervalSince1970: 1_790_000_000))
    let steps = LockIsolated<[String]>([])

    init(program: String? = "old") { start(program) }

    func start(_ program: String?) {
      var fields: [String: Any] = [
        "engine": "codex", "model": "m", "conversationID": "c", "resumed": false,
      ]
      fields["program"] = program
      fields["renews"] = renews.value ? true : nil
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
          runsCommand: { _, _ in self.runsCommand.value },
          isShortOfMemory: { self.isShortOfMemory.value },
          ask: { _ in
            self.steps.withValue { $0.append("ask") }
            if self.takesOver.value { self.start(self.installed.value) }
            return true
          },
          now: { self.now.value },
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

    for state in ["pageComing", "pageReady", "pageOpen"] {
      let signingIn = Runtime()
      func server(_ state: String) {
        signingIn.log.withValue {
          _ = $0.add("toolServers", ["servers": [["id": "s", "state": state]]])
        }
      }
      server(state)
      #expect(await !signingIn.renews())
      #expect(await !signingIn.renews(.message))
      server("needsSignIn")
      #expect(await signingIn.renews())
    }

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
    hands.runsCommand = { _, _ in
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

  @Test func whatDidNotWorkIsTriedAgainLaterOrWithTheNextUpdate() async {
    let runtime = Runtime()
    let renewal = runtime.renewal
    runtime.comesBack.setValue(false)
    #expect(await !runtime.renews(with: renewal))
    runtime.process.setValue(300)
    #expect(await !runtime.renews(with: renewal))
    #expect(runtime.steps.value == ["restart"])

    runtime.comesBack.setValue(true)
    runtime.now.withValue { $0 += NodRenewal.secondsUntilNextTry }
    #expect(await runtime.renews(with: renewal))
    runtime.process.setValue(300)
    runtime.installed.setValue("newer")
    #expect(await runtime.renews(with: renewal))
  }

  @Test func aNodThatRenewsItselfIsAskedAndNeverEnded() async {
    let runtime = Runtime()
    runtime.renews.setValue(true)
    runtime.start("old")
    let renewal = runtime.renewal
    // It looks itself before the turn of a message.
    #expect(await !runtime.renews(.message, with: renewal))
    #expect(runtime.steps.value.isEmpty)

    runtime.takesOver.setValue(false)
    #expect(await !runtime.renews(with: renewal))
    #expect(await !runtime.renews(with: renewal))
    #expect(runtime.steps.value == ["ask"])

    runtime.takesOver.setValue(true)
    runtime.now.withValue { $0 += NodRenewal.secondsUntilNextTry }
    runtime.log.withValue { $0.turn(1) }
    #expect(await !runtime.renews(with: renewal))
    runtime.log.withValue { $0.endTurn(1) }
    #expect(await runtime.renews(with: renewal))
    #expect(runtime.steps.value == ["ask", "ask"])
  }

  /// Nobody at the socket for a moment is not a session that ended.
  @Test func aCommandWaitsWhileTheProcessIsHandedOver() async throws {
    let folder = URL(fileURLWithPath: "/tmp/nodho-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let socket = folder.appendingPathComponent("control.sock").path
    let mark = folder.appendingPathComponent("handover")
    #expect(!NodRenewal.waitForHandOver(at: socket))
    try Data("99999999".utf8).write(to: mark)
    #expect(!NodRenewal.waitForHandOver(at: socket))

    try Data("\(ProcessInfo.processInfo.processIdentifier)".utf8).write(to: mark)
    #expect(NodRenewal.waitForHandOver(at: socket, atMost: 0.1))
    let isBack = LockIsolated(false)
    let waiting = Task.detached {
      let isWaited = NodRenewal.waitForHandOver(at: socket)
      return isWaited && isBack.value
    }
    try await Task.sleep(for: .milliseconds(200))
    isBack.setValue(true)
    try FileManager.default.removeItem(at: mark)
    #expect(await waiting.value)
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

  /// A log whose only turn uses tools from 100 to 200 seconds after `start`.
  private static let start = Date(timeIntervalSince1970: 1_790_000_000)
  private func toolTurn(resumedInPlace: Bool = false) throws -> NodSessionFold {
    var fold = NodSessionFold()
    var lines = [
      (
        0,
        #""type":"sessionStarted","engine":"codex","model":"m","conversationID":"c","resumed":false"#
      ),
      (90, #""type":"turnStarted","turn":1,"origin":"user""#),
      (100, #""type":"toolCall","turn":1,"callID":"t","tool":"Bash","title":"Serve""#),
      (110, #""type":"toolResult","callID":"t","status":"ok","summary":"goes on""#),
      (
        200, #""type":"turnEnded","turn":1,"filesChanged":0,"added":0,"removed":0,"summary":"Done""#
      ),
    ]
    if resumedInPlace {
      lines.append(
        (
          300,
          #""type":"sessionStarted","engine":"codex","model":"m","conversationID":"d","resumed":false,"sameRun":true"#
        ))
    }
    for (index, (seconds, words)) in lines.enumerated() {
      let at = ISO8601DateFormatter().string(from: Self.start + TimeInterval(seconds))
      let line = #"{"v":1,"seq":\#(index + 1),"at":"\#(at)",\#(words)}"#
      fold.apply(
        try NodProtocol.makeDecoder().decode(NodEventRecord.self, from: Data(line.utf8)))
    }
    return fold
  }

  @Test func aToolServerIsNoCommandAndWhatBeganWithTheToolsIsOne() throws {
    func runs(_ begun: TimeInterval..., in fold: NodSessionFold? = nil) throws -> Bool {
      let all = [
        NodRenewal.Running(process: 10, parent: 1, begunAt: Self.start),
        .init(process: 11, parent: 10, begunAt: Self.start + 150),
        .init(process: 12, parent: 11, begunAt: Self.start + 2),
        .init(process: 90, parent: 1, begunAt: Self.start + 150),
      ]
      let below = begun.enumerated().map {
        NodRenewal.Running(
          process: Int32(20 + $0.offset), parent: $0.offset == 0 ? 11 : 12,
          begunAt: Self.start + $0.element)
      }
      return NodRenewal.runsCommand(below: 10, try fold ?? toolTurn(), among: all + below)
    }
    #expect(try !runs())
    #expect(try !runs(1, 95))
    #expect(try !runs(400))
    #expect(try runs(99.5))
    #expect(try runs(180))
    #expect(try runs(200.9))
    #expect(try runs(1, 120))
    #expect(try runs(120, in: toolTurn(resumedInPlace: true)))
    #expect(NodRenewal.runsCommand(below: 10, try toolTurn(), among: nil))
  }

  /// Real programs: a runtime, its engine, and below that a tool server.
  @Test func aRealServerBelowTheEngineIsToldFromACommandBesideIt() async throws {
    let runtime = Process()
    let input = Pipe()
    runtime.executableURL = URL(fileURLWithPath: "/bin/sh")
    runtime.arguments = [
      "-c", "/bin/sh -c '/bin/sleep 60 & read line; /bin/sleep 61 & read line; kill %1 %2'; exit 0",
    ]
    runtime.standardInput = input
    try runtime.run()
    // Not `waitUntilExit`: after an `await` it can miss the end and never return.
    defer { try? input.fileHandleForWriting.close() }
    func below() -> [NodRenewal.Running] {
      let all = NodRenewal.running() ?? []
      let engines = all.filter { $0.parent == runtime.processIdentifier }.map(\.process)
      return all.filter { engines.contains($0.parent) }
    }
    func until(_ count: Int) async throws {
      for _ in 0..<200 where below().count != count { try await Task.sleep(for: .milliseconds(20)) }
      try #require(below().count == count)
    }
    try await until(1)
    try await Task.sleep(for: .seconds(3))
    var log = NodLog(startingAt: Date() - 2)
    log.turn(1)
    log.tool("t", turn: 1, tool: "Bash", title: "Serve", status: "ok", summary: "goes on")
    log.endTurn(1)
    let fold = NodSessionFold(records: log.records)
    #expect(!NodRenewal.runsCommand(below: runtime.processIdentifier, fold))
    try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
    try await until(2)
    #expect(NodRenewal.runsCommand(below: runtime.processIdentifier, fold))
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
