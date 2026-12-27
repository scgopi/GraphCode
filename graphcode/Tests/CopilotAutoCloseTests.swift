import ConcurrencyExtras
import Foundation
import Testing

@testable import GraphcodeKit

/// A finished Copilot loop's session is ended like any other backend's, but never while
/// something in it is still open (#1139).
@Suite
struct CopilotAutoCloseTests {
  private static let start = #"{"type":"session.start","data":{}}"#
  private static let resume = #"{"type":"session.resume","data":{}}"#
  private static let shutdown = #"{"type":"session.shutdown","data":{}}"#
  private static let user = #"{"type":"user.message","data":{}}"#
  private static let turnStart = #"{"type":"assistant.turn_start","data":{}}"#
  private static let turnEnd = #"{"type":"assistant.turn_end","data":{}}"#
  private static let checkpoint = #"{"type":"session.usage_checkpoint","data":{}}"#

  private static func call(_ id: String, _ tool: String = "bash") -> String {
    #"{"type":"tool.execution_start","data":{"toolCallId":"\#(id)","toolName":"\#(tool)"}}"#
  }
  private static func result(_ id: String) -> String {
    #"{"type":"tool.execution_complete","data":{"toolCallId":"\#(id)"}}"#
  }
  private static func ask(_ id: String) -> String {
    #"{"type":"permission.requested","data":{"requestId":"\#(id)"}}"#
  }
  private static func answer(_ id: String) -> String {
    #"{"type":"permission.completed","data":{"requestId":"\#(id)","toolCallId":"call"}}"#
  }

  private static func byAgent(_ event: String) -> String {
    String(event.dropLast()) + #","agentId":"background"}"#
  }

  /// Copilot 1.0.130-12, content removed: the main agent and a background agent both asked
  /// for permission, only the main one was answered, and the main turn ended.
  private static let backgroundPromptOpen = """
    {"type":"session.start","data":{}}
    {"type":"user.message","data":{"turnId":"0"}}
    {"type":"assistant.turn_start","data":{"turnId":"0"}}
    {"type":"tool.execution_start","data":{"toolCallId":"call_2","toolName":"task","turnId":"0"}}
    {"type":"subagent.started","data":{"toolCallId":"call_2"},"agentId":"background"}
    {"type":"tool.execution_complete","data":{"toolCallId":"call_2","turnId":"0"}}
    {"type":"assistant.turn_end","data":{"turnId":"0"}}
    {"type":"assistant.turn_start","data":{"turnId":"1"}}
    {"type":"tool.execution_start","data":{"toolCallId":"call_3","toolName":"bash","turnId":"1"}}
    {"type":"user.message","data":{"turnId":"0"},"agentId":"background"}
    {"type":"assistant.turn_start","data":{"turnId":"0"},"agentId":"background"}
    {"type":"tool.execution_start","data":{"toolCallId":"call_5","toolName":"bash"},"agentId":"background"}
    {"type":"permission.requested","data":{"requestId":"main"}}
    {"type":"permission.requested","data":{"requestId":"other"},"agentId":"background"}
    {"type":"permission.completed","data":{"requestId":"main","toolCallId":"call_3"}}
    {"type":"tool.execution_complete","data":{"toolCallId":"call_3","turnId":"1"}}
    {"type":"assistant.turn_end","data":{"turnId":"1"}}
    {"type":"assistant.turn_start","data":{"turnId":"2"}}
    {"type":"assistant.turn_end","data":{"turnId":"2"}}
    """.split(separator: "\n").map(String.init)

  @Test(arguments: [
    [start, user, turnStart, turnEnd],
    [start, user, turnStart, turnEnd, checkpoint],
    [start, user, turnStart, call("a"), ask("p"), answer("p"), result("a"), turnEnd],
    [start, user, turnStart, turnEnd, shutdown, resume],
    [start, user, turnStart, call("a"), ask("p"), shutdown, resume],
    [start, shutdown, resume, user, turnStart, turnEnd],
    [start, user, turnStart, turnEnd, byAgent(user), byAgent(turnStart), byAgent(turnEnd)],
  ])
  func aFinishedOrUntouchedRunRests(log: [String]) {
    #expect(CopilotSessionLog.restsAtPrompt(log))
  }

  @Test(arguments: [
    [],
    [start],
    [start, user],
    [start, user, turnStart, turnEnd, user],
    [start, user, turnStart, turnEnd, turnStart],
    [start, user, turnStart, turnEnd, resume, user, turnStart],
    [start, user, turnStart, call("a"), result("a")],
    [start, user, turnStart, byAgent(user), byAgent(turnStart), turnEnd],
    [start, user, turnStart, turnEnd, byAgent(turnStart), byAgent(turnEnd), turnStart],
    [start, user, turnStart, call("a", "ask_user")],
    [start, user, turnStart, call("a", "ask_user"), turnEnd],
    [start, user, turnStart, call("a"), call("b"), result("a"), turnEnd],
    [start, user, turnStart, ask("p"), turnEnd],
    [start, user, turnStart, ask("p"), ask("q"), answer("q"), turnEnd],
    [user, turnStart, turnEnd],
  ])
  func anythingOpenOrUnknownDoesNotRest(log: [String]) {
    #expect(!CopilotSessionLog.restsAtPrompt(log))
  }

  @Test
  func aBackgroundAgentsPromptIsStillOpenAfterTheMainOneWasAnswered() {
    #expect(!CopilotSessionLog.restsAtPrompt(Self.backgroundPromptOpen))
    let answered = Self.backgroundPromptOpen + [Self.answer("other"), Self.result("call_5")]
    #expect(!CopilotSessionLog.restsAtPrompt(answered + [Self.turnEnd]))
    #expect(CopilotSessionLog.restsAtPrompt(answered + [Self.byAgent(Self.turnEnd)]))
  }

  @Test
  func aRunLongerThanThePresenceTailIsReadToItsBeginning() async throws {
    let text = String(repeating: "x", count: 1000)
    let filler = #"{"type":"assistant.message","data":{"content":"\#(text)"}}"#
    let opened = [Self.start, Self.user, Self.turnStart, Self.call("a"), Self.ask("p")]
    let later = Array(repeating: filler, count: 100) + [Self.turnEnd]
    let session = try Session(log: opened + later)
    defer { session.remove() }

    #expect(CopilotSessionLog.lastStateChange(inLogAt: session.log) == .awaitingInput)
    #expect(await !rests(.found(session.folder)))

    let answered = try Session(
      log: opened + [Self.answer("p"), Self.result("a")] + later)
    defer { answered.remove() }
    #expect(await rests(.found(answered.folder)))
  }

  @Test
  func onlyAFoundReadableLocalLogCanRest() async throws {
    let session = try Session(log: [Self.start, Self.user, Self.turnStart, Self.turnEnd])
    defer { session.remove() }
    #expect(await rests(.found(session.folder)))
    #expect(await !rests(.notReady))
    #expect(await !rests(.absent))

    try FileManager.default.removeItem(at: session.log)
    #expect(await !rests(.found(session.folder)))
  }

  @Test
  func aRemoteLoopIsNeverLookedUp() async throws {
    let session = try Session(log: [Self.start, Self.user, Self.turnStart, Self.turnEnd])
    defer { session.remove() }
    let lookups = LockIsolated(0)
    let rests = await CopilotSessionLog.restsAtPrompt(
      node(), projectPath: "ssh://box.invalid/srv/widget"
    ) { _ in
      lookups.withValue { $0 += 1 }
      return .found(session.folder)
    }
    #expect(!rests)
    #expect(lookups.value == 0)
  }

  @Test(arguments: [
    PresenceReading(presence: .awaitingInput, confidence: .scanned),
    PresenceReading(presence: .idle, confidence: .heuristic),
  ])
  func aRestingCopilotSessionIsEndedOnTheSecondReading(reading: PresenceReading) async {
    let harness = Harness(reading: reading)
    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value == 0)
    #expect(harness.asked.value == ["clients", "log"])
    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value == 1)
  }

  @Test
  func aPromptOpenedBetweenTheReadingsKeepsTheSession() async {
    let harness = Harness()
    await harness.store.endResolvedSession(harness.id)
    harness.rests.setValue(false)
    await harness.store.endResolvedSession(harness.id)
    harness.rests.setValue(true)
    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value == 0)
    await harness.store.endResolvedSession(harness.id)
    #expect(harness.ended.value == 1)
  }

  @Test(arguments: [
    PresenceReading(presence: .busy, confidence: .scanned), .unknown, .absent,
  ])
  func aBusyUnknownOrAbsentSessionIsKeptWithoutReadingTheLog(reading: PresenceReading) async {
    let harness = Harness(reading: reading)
    await harness.endTwice()
    #expect(harness.ended.value == 0)
    #expect(harness.asked.value.isEmpty)
  }

  @Test(arguments: [1, nil])
  func anAttachedOrUncountedSessionIsKeptWithoutReadingTheLog(clients: Int?) async {
    let harness = Harness(clients: clients)
    await harness.endTwice()
    #expect(harness.ended.value == 0)
    #expect(harness.asked.value == ["clients", "clients"])
  }

  @Test(arguments: CLISessionBackendKind.allCases.filter { $0 != .copilotCLI })
  func otherBackendsAreDecidedAsBeforeAndNeverReadALog(backend: CLISessionBackendKind) async {
    for reading in [
      PresenceReading(presence: .awaitingInput, confidence: .reported),
      PresenceReading(presence: .idle, confidence: .heuristic),
    ] {
      let harness = Harness(backend: backend, reading: reading)
      await harness.endTwice()
      #expect(harness.ended.value == 0)
      #expect(harness.asked.value.isEmpty)
    }
    let idle = Harness(
      backend: backend, reading: PresenceReading(presence: .idle, confidence: .reported))
    await idle.endTwice()
    #expect(idle.ended.value == 1)
    #expect(idle.asked.value == ["clients", "clients"])
  }

  @Test(arguments: [true, false])
  func aSessionLeftOverFromBeforeARestartIsEndedOnlyIfItRests(rests: Bool) async {
    let after = Harness(rests: rests, grace: .milliseconds(5))
    await after.store.ensureUnattendedSessions()

    for _ in 0..<500 where after.asked.value.count < 4 && after.ended.value == 0 {
      try? await Task.sleep(for: .milliseconds(10))
    }
    for _ in 0..<100 where rests && after.ended.value == 0 {
      try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(after.asked.value.count >= 4)
    #expect(after.ended.value == (rests ? 1 : 0))
  }

  private func node() -> LoopNode {
    LoopNode(title: "Docs", loopType: .goalBased, backend: .copilotCLI)
  }

  private func rests(_ session: CopilotSessionIndex.Lookup) async -> Bool {
    await CopilotSessionLog.restsAtPrompt(node(), projectPath: nil) { _ in session }
  }

  private struct Session {
    let folder: URL
    var log: URL { folder.appendingPathComponent("events.jsonl") }

    init(log lines: [String]) throws {
      folder = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("copilot-rest-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try (lines.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
  }

  private struct Harness {
    let store: GraphStore
    let id: UUID
    let ended = LockIsolated(0)
    let asked = LockIsolated<[String]>([])
    let rests: LockIsolated<Bool>

    init(
      backend: CLISessionBackendKind = .copilotCLI,
      reading: PresenceReading = PresenceReading(presence: .awaitingInput, confidence: .scanned),
      clients: Int? = 0, rests: Bool = true, grace: Duration? = nil
    ) {
      let node = LoopNode(
        title: "Docs", loopType: .goalBased, goal: GoalSpec(summary: "Write it"),
        backend: backend, state: .succeeded)
      id = node.id
      let resting = LockIsolated(rests)
      self.rests = resting
      store = GraphStore(
        graph: LoopGraph(project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [node]),
        onReadPresence: { _, _ in reading },
        onEndSession: { [ended] _, _ in
          ended.withValue { $0 += 1 }
          return true
        },
        onAttachedClients: { [asked] _, _ in
          asked.withValue { $0.append("clients") }
          return clients
        },
        onRestsAtPrompt: { [asked] _, _ in
          asked.withValue { $0.append("log") }
          return resting.value
        },
        onResolvedSessionGrace: { grace })
    }

    func endTwice() async {
      await store.endResolvedSession(id)
      await store.endResolvedSession(id)
    }
  }
}
