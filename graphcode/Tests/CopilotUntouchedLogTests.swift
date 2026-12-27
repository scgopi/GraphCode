import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// A resumed Copilot may write nothing to its log, not even `session.resume`, until its first
/// turn. What the log ends with then belongs to a process that is gone (#1161).
@Suite
struct CopilotUntouchedLogTests {
  private static let created = "2026-12-27T18:00:00"
  private static let before = "2026-12-27T17:59:59.999Z"
  private static let sameSecond = "2026-12-27T18:00:00.000Z"
  private static let after = "2026-12-27T18:05:00.123Z"

  private static func event(_ type: String, _ at: String, _ data: String = "{}") -> String {
    #"{"type":"\#(type)","data":\#(data),"id":"x","timestamp":"\#(at)","parentId":null}"#
  }

  private static func finishedRun(_ at: String, ending last: String) -> [String] {
    ["session.start", "user.message", "assistant.turn_start", "assistant.turn_end", last]
      .map { event($0, at) }
  }

  private static let idle = PresenceReading(presence: .idle, confidence: .heuristic)

  @Test(arguments: ["assistant.turn_end", "session.shutdown", "permission.requested"])
  func whatAnEarlierRunEndedWithIsNotTheLiveSession(last: String) throws {
    let log = try Log(Self.finishedRun(Self.before, ending: last))
    defer { log.remove() }
    #expect(log.presence(since: Self.created) == Self.idle)
    #expect(log.presence(since: nil) != Self.idle)
    #expect(try remote(log, created: 1_798_394_400) == Self.idle)
    #expect(try remote(log, created: nil) != Self.idle)
  }

  @Test(arguments: [sameSecond, after])
  func whatThisRunWroteStillCounts(at: String) throws {
    for (type, presence) in [
      ("permission.requested", Presence.awaitingInput),
      ("assistant.turn_end", .awaitingInput), ("tool.execution_start", .busy),
    ] {
      let log = try Log(
        Self.finishedRun(Self.before, ending: "session.shutdown") + [Self.event(type, at)])
      defer { log.remove() }
      let expected = PresenceReading(presence: presence, confidence: .scanned)
      #expect(log.presence(since: Self.created) == expected)
      #expect(try remote(log, created: 1_798_394_400) == expected)
    }
  }

  @Test
  func aShutdownWrittenWhileTheNextSessionStartsIsTheEarlierRuns() throws {
    for (at, expected) in [
      ("2026-12-27T18:00:00.660Z", Self.idle), ("2026-12-27T18:00:02.900Z", Self.idle),
      ("2026-12-27T18:00:03.100Z", PresenceReading(presence: .absent, confidence: .scanned)),
    ] {
      let log = try Log(
        Self.finishedRun(Self.before, ending: "assistant.turn_end")
          + [Self.event("session.shutdown", at)])
      defer { log.remove() }
      #expect(log.presence(since: Self.created) == expected)
      #expect(try remote(log, created: 1_798_394_400) == expected)
    }
  }

  @Test
  func theEventsOwnTimeIsReadNotOneInItsContent() throws {
    let log = try Log([
      Self.event("tool.execution_start", Self.after, #"{"timestamp":"2020-01-01T00:00:00Z"}"#)
    ])
    defer { log.remove() }
    let busy = PresenceReading(presence: .busy, confidence: .scanned)
    #expect(log.presence(since: Self.created) == busy)
    #expect(try remote(log, created: 1_798_394_400) == busy)
  }

  @Test
  func anUntouchedLogRestsAndAnOpenQuestionOfThisRunDoesNot() async throws {
    let call = Self.event(
      "tool.execution_start", Self.before, #"{"toolCallId":"a","toolName":"bash"}"#)
    let old = Self.finishedRun(Self.before, ending: "session.usage_checkpoint") + [call]
    #expect(CopilotSessionLog.restsAtPrompt(old, since: Self.created))
    #expect(!CopilotSessionLog.restsAtPrompt(old))
    let asked = Self.event("permission.requested", Self.after, #"{"requestId":"p"}"#)
    #expect(!CopilotSessionLog.restsAtPrompt(old + [asked], since: Self.created))

    let log = try Log(old)
    defer { log.remove() }
    let node = LoopNode(title: "Docs", loopType: .goalBased, backend: .copilotCLI)
    let rests = await CopilotSessionLog.restsAtPrompt(
      node, projectPath: nil, lookup: { _ in .found(log.folder) },
      sessionStart: { _ in Self.created })
    #expect(rests)
  }

  @Test
  func theStartIsReadFromTheLiveRowOfThatSession() {
    let rows = [
      "  name=graphcode-AB\tpid=1\tclients=0\tcreated=1798394500\tstart_dir=/p",
      "  name=graphcode-A\tpid=2\tclients=0\tcreated=1798394450\tended=1798394460\texit_code=0",
      "  name=graphcode-A\terr=ConnectionRefused\tstatus=cleaning up",
      "→ name=graphcode-A\tpid=3\tclients=1\tcreated=1798394400\tcmd=x created=5",
    ]
    func start(_ rows: [String]) -> String? {
      ZmxSessionLauncher.parseSessionStart(
        lsOutput: rows.joined(separator: "\n"), sessionName: "graphcode-A")
    }
    #expect(start(rows) == Self.created)
    #expect(start(Array(rows.dropLast())) == nil)
    #expect(start(["name=graphcode-A\tpid=3\tclients=1\tcreated=0"]) == nil)
  }

  @Test(arguments: [true, false])
  func aTurnEndedSinceTheResumeIsTypedIntoOnlyIfNothingIsOpen(rests: Bool) async {
    let events = LockIsolated<[String]>([])
    let live = LockIsolated(false)
    var node = LoopNode(title: "Docs", loopType: .goalBased, backend: .copilotCLI)
    node.state = .succeeded
    var timing = GraphStore.WakeTiming()
    timing.readyDeadline = .milliseconds(200)
    timing.settle = .milliseconds(20)
    timing.poll = .milliseconds(5)
    let store = GraphStore(
      graph: LoopGraph(project: ProjectRef(path: "/tmp/wake", name: "wake"), nodes: [node]),
      wakeTiming: timing,
      onDeliverMessage: { _, text, _ in
        guard live.value else { return .notTyped }
        events.withValue { $0.append(text) }
        return .typed
      },
      onReadPresence: { _, _ in
        live.value ? PresenceReading(presence: .awaitingInput, confidence: .scanned) : .absent
      },
      onSessionAlive: { _, _ in live.value },
      onSessionLiveness: { _, _ in live.value ? .live : .absent },
      onRestsAtPrompt: { _, _ in rests },
      onResumeSession: { _, _ in
        live.setValue(true)
        return true
      })
    await store.handle(.messageNode(node.id, text: "hello", from: nil, followUp: false))
    await store.finishSessionTyping()
    #expect(events.value == (rests ? ["[graphcode] hello"] : []))
  }

  /// The script a remote host runs, against a home of its own and a `zmx` that lists one
  /// session.
  private func remote(_ log: Log, created: Int?) throws -> PresenceReading {
    let node = LoopNode(title: "Docs", loopType: .goalBased, backend: .copilotCLI)
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let home = log.folder.appendingPathComponent("home-\(UUID().uuidString)")
    let bin = home.appendingPathComponent("bin")
    let session = home.appendingPathComponent(".copilot/session-state/s")
    for folder in [bin, session] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try "name: \(name)\n".write(
      to: session.appendingPathComponent("workspace.yaml"), atomically: true, encoding: .utf8)
    try FileManager.default.copyItem(
      at: log.file, to: session.appendingPathComponent("events.jsonl"))
    let field = created.map { "\\tcreated=\($0)" } ?? ""
    let zmx = bin.appendingPathComponent("zmx")
    try """
    #!/bin/sh
    [ "$1" = ls ] && printf '  name=\(name)\\tpid=1\\tclients=0\(field)\\tstart_dir=/p\\n'
    exit 0
    """.write(to: zmx, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: zmx.path)

    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
      "-c",
      try #require(
        CopilotSessionLog.remotePresenceInvocation(
          forNode: node, at: RemoteProjectLocation(host: "box", remotePath: "/srv/widget")
        ).last),
    ]
    process.environment = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin"]
    process.standardOutput = pipe
    try process.run()
    let output = String(
      decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return CopilotSessionLog.parseRemotePresence(succeeded: true, output: output)
  }

  private struct Log {
    let folder: URL
    var file: URL { folder.appendingPathComponent("events.jsonl") }

    init(_ lines: [String]) throws {
      folder = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("copilot-untouched-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    func presence(since start: String?) -> PresenceReading {
      CopilotSessionLog.presence(ofLiveSession: .found(folder), since: start)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
  }
}
