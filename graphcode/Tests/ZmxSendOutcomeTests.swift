import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

/// A text that is already in the composer must never be typed a second time, however the
/// send after it ends.
@Suite
struct ZmxSendOutcomeTests {
  private func type(
    _ statuses: [Int32?], pieces: [String] = ["text"], patience: Duration = .seconds(5),
    isGone: Bool = false
  ) async -> (delivery: MessageDelivery, sent: [String]) {
    let sent = LockIsolated<[String]>([])
    let delivery = await ZmxSessionLauncher.typeInOrder(
      pieces, firstPatience: patience, laterPatience: patience, isGone: { isGone },
      send: { piece in
        sent.withValue {
          $0.append(piece)
          return $0.count <= statuses.count ? statuses[$0.count - 1] : statuses.last ?? 0
        }
      })
    return (delivery, sent.value)
  }

  @Test
  func onlyThePieceThatWasNotTypedIsRepeated() async {
    let first = await type([75, 75, 0, 0])
    #expect(first.delivery == .typed)
    #expect(first.sent == ["text", "text", "text", "\r"])

    let enter = await type([0, 75, 75, 0])
    #expect(enter.delivery == .typed)
    #expect(enter.sent == ["text", "\r", "\r", "\r"])

    let middle = await type([0, 75, 0, 0], pieces: ["one", "two"])
    #expect(middle.delivery == .typed)
    #expect(middle.sent == ["one", "two", "two", "\r"])
  }

  @Test
  func whatTheSessionMayHoldIsNotCalledUntyped() async {
    #expect(await type([75], patience: .zero).delivery == .notTyped)
    #expect(await type([1]).delivery == .notTyped)
    #expect(await type([0, 75], patience: .zero).delivery == .maybeTyped)
    #expect(await type([0, 1]).delivery == .maybeTyped)
    for status in [ZmxSessionLauncher.zmxUnknown, nil] {
      #expect(await type([status]).delivery == .maybeTyped)
      #expect(await type([0, status]).delivery == .maybeTyped)
    }
  }

  @Test
  func aSessionThatIsGoneTookTheTextWithIt() async {
    let result = await type([0, 75], isGone: true)
    #expect(result.delivery == .notTyped)
    #expect(result.sent == ["text", "\r"])
  }

  @Test
  func aZmxThatAlwaysExitsZeroIsBelieved() async {
    let result = await type([0])
    #expect(result.delivery == .typed)
    #expect(result.sent == ["text", "\r"])
  }

  @Test
  func aLinkThatBrokeCountsAsTypedOnlyAfterTheScriptBegan() {
    let began = "\(ZmxSessionLauncher.remoteTypingMarker)\n"
    #expect(ZmxSessionLauncher.remoteDelivery(status: 255, output: "") == .notTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: 255, output: began) == .maybeTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: nil, output: began) == .maybeTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: 1, output: "") == .notTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: 75, output: began) == .notTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: 74, output: began) == .maybeTyped)
    #expect(ZmxSessionLauncher.remoteDelivery(status: 0, output: began) == .typed)
  }
}

/// The script a host runs, under a real zsh with a zmx that answers each send from a list.
@Suite
struct RemoteSendScriptTests {
  private struct Result {
    let status: Int32
    let output: String
    let sent: [String]
  }

  private struct Hung: Error, CustomStringConvertible {
    let report: String
    var description: String { "The script did not end.\n\(report)" }
  }

  /// A send hung on GitHub once, and the time limit of the test run left no trace of where.
  private static func whatStillRuns(_ home: URL, of session: String) async -> String {
    let report = home.appendingPathComponent("report")
    let script = """
      cd \(RemoteProjectLocation.shellQuoted(home.path)); exec >report 2>/dev/null </dev/null
      echo "pieces typed: $(tr -cd '\\000' <sent | wc -c)"
      echo "last piece: $(tr '\\000\\r' '\\n^' <sent | tail -n 1 | cut -c1-80)"
      all=$(ps -axo pid=,ppid=,pgid=,tpgid=,stat=,etime=,wchan=,command= | cut -c1-160)
      next=$(ps -axww -o pid=,ppid=,command= | grep -F -- '\(session)' |
        awk -v of=\(getpid()) -v me=$$ '$2 == of && $1 != me {printf "%s ", $1}')
      ids=$next; [ -n "$ids" ] || { echo "the script itself has ended"; exit; }
      while [ -n "$next" ]; do
        next=$(printf '%s\\n' "$all" | awk -v of=" $next " -v me=$$ \\
          '$2 > 0 && index(of, " " $2 " ") && $1 != me {printf "%s ", $1}')
        ids="$ids$next"
      done
      echo "processes:"; printf '%s\\n' "$all" | awk -v of=" $ids" 'index(of, " " $1 " ")'
      echo "open terminals and pipes:"
      lsof -nP -w -a -d 0-255 -p "$(echo $ids | tr ' ' ,)" |
        grep -E 'ttys|ptmx|PIPE' | cut -c1-140
      for id in $(echo $ids | cut -d' ' -f1-8); do sample $id 1 -file sample.$id >/dev/null & done
      wait
      for id in $ids; do sed -n '/^Call graph/,/^Total number/p' sample.$id | sed 's/^ *//' | tail -n 25; done
      """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    guard (try? process.run()) != nil else { return "nothing could be started" }
    for _ in 0..<120 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    if process.isRunning { process.terminate() }
    return (try? String(contentsOf: report, encoding: .utf8)) ?? "nothing was written"
  }

  private func run(
    _ statuses: [Int], text: String = "hello", backend: CLISessionBackendKind = .claudeCode,
    goneAfter: Int = 1000, hangsAfter piece: String? = nil
  ) async throws -> Result {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-send-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let bin = home.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let node = LoopNode(
      title: "Remote", loopType: .goalBased, goal: GoalSpec(summary: "work"), backend: backend)
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let agent = ZmxSessionLauncher.readinessAgent(forNode: node).map { "\tagent=\($0)" } ?? ""
    try """
    #!/bin/zsh
    n=$(cat "$HOME/count" 2>/dev/null || echo 0)
    case $1 in
    ls) [ $n -ge \(goneAfter) ] || printf 'name=\(name)\\tpid=1\(agent)\\n';;
    send) printf '%s\\0' "$3" >>"$HOME/sent"; echo $((n + 1)) >"$HOME/count"
      set -- \(statuses.map(String.init).joined(separator: " ")); [ $n -lt $# ] || exit 0; shift $n; exit $1;;
    set) exit 1;;
    esac
    """.write(to: bin.appendingPathComponent("zmx"), atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("zmx").path)
    try "export PATH=\"$HOME/bin:$PATH\"\n".write(
      to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    let location = try #require(
      RemoteProjectLocation.parse(projectPath: "ssh://someone@box/~/project"))
    let command = try #require(
      ZmxSessionLauncher.remoteSendInvocation(text, toNode: node, at: location).last)
    let session = try PTYProcessSession(
      executable: "/bin/zsh", arguments: ["-f", "-c", command],
      extraEnvironment: ["HOME": home.path, "ZDOTDIR": home.path])
    if let piece {
      let end = ContinuousClock.now + .seconds(20)
      while Self.sent(home).last != piece, ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    let limit: Duration = piece == nil ? .seconds(35) : .milliseconds(500)
    guard let (status, output) = await withDeadline(limit, { await session.waitForExit() }) else {
      let report = await Self.whatStillRuns(home, of: name)
      session.terminate()
      throw Hung(report: report)
    }
    return Result(status: status ?? -1, output: output, sent: Self.sent(home))
  }

  private static func sent(_ home: URL) -> [String] {
    ((try? Data(contentsOf: home.appendingPathComponent("sent"))) ?? Data())
      .split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
  }

  @Test
  func onlyThePieceThatWasNotTypedIsRepeated() async throws {
    let first = try await run([75, 0, 0])
    #expect(first.status == 0, "\(first.output)")
    #expect(first.sent == ["hello", "hello", "\r"])

    let enter = try await run([0, 75, 75, 0])
    #expect(enter.status == 0, "\(enter.output)")
    #expect(enter.sent == ["hello", "\r", "\r", "\r"])
    #expect(enter.output.contains(ZmxSessionLauncher.remoteTypingMarker))
  }

  @Test
  func theStatusSaysWhetherTheTextMayBeThere() async throws {
    #expect(try await run([1]).status == 75)
    #expect(try await run([74]).status == 74)
    #expect(try await run([143]).status == 74)
    #expect(try await run([0, 74]).status == 74)
    #expect(try await run([0, 1]).status == 74)
  }

  @Test
  func aSessionThatIsGoneIsNotWaitedFor() async throws {
    let before = try await run([75], goneAfter: 1)
    #expect(before.status == 75)
    #expect(before.sent == ["hello"])
    let after = try await run([0, 75], goneAfter: 2)
    #expect(after.status == 75)
    #expect(after.sent == ["hello", "\r"])
  }

  @Test
  func nothingIsTypedIntoAMissingSession() async throws {
    let result = try await run([0, 0], goneAfter: 0)
    #expect(result.status != 0)
    #expect(result.sent.isEmpty)
    #expect(!result.output.contains(ZmxSessionLauncher.remoteTypingMarker))
  }

  @Test
  func aLabelThatCannotBeClearedDoesNotUndoTheDelivery() async throws {
    let result = try await run([0, 0], backend: .codex)
    #expect(result.status == 0, "\(result.output)")
    #expect(result.sent == ["hello", "\r"])
  }

  @Test
  func aLongMessageKeepsItsPiecesInOrder() async throws {
    let text = String(repeating: "GC'$(x) ", count: 2000)
    let result = try await run([75, 0, 75, 0], text: text)
    let pieces = ZmxSessionLauncher.sendWrites(text)
    try #require(pieces.count > 2)
    #expect(result.status == 0, "\(result.output)")
    #expect(
      result.sent == [pieces[0], pieces[0], pieces[1], pieces[1]] + pieces.dropFirst(2) + ["\r"])
  }

  @Test
  func aScriptThatHangsSaysWhatStillRuns() async throws {
    let hung = await #expect(throws: Hung.self) {
      try await run([0] + Array(repeating: 75, count: 60), hangsAfter: "\r")
    }
    let report = try #require(hung).report
    #expect(report.contains("pieces typed: "), "\(report)")
    #expect(report.contains("last piece: ^"), "\(report)")
    #expect(report.contains("zsh"), "\(report)")
    #expect(report.contains("ttys"), "\(report)")
    #expect(report.contains("(in zsh)"), "\(report)")
    let processes = report.split(separator: "\n").drop { $0 != "processes:" }
      .prefix { !$0.hasPrefix("open terminals") }.dropFirst()
    #expect(!processes.isEmpty && processes.allSatisfy { !$0.contains("xctest") }, "\(report)")
    #expect(processes.first?.contains("zsh") == true, "\(report)")
  }
}

/// What the graph does with a message that may already be in the session.
@Suite
struct MaybeTypedMessageTests {
  private final class World: Sendable {
    let typed = LockIsolated<[String]>([])
    let ensured = LockIsolated(0)
    let ended = LockIsolated(0)
    let memory = LockIsolated<[String]>([])

    func store(_ graph: LoopGraph) -> GraphStore {
      GraphStore(
        graph: graph,
        onEnsureSession: { _, _ in self.ensured.withValue { $0 += 1 } },
        onTerminateSession: { _, _ in self.ended.withValue { $0 += 1 } },
        onDeliverMessage: { _, text, _ in
          self.typed.withValue { $0.append(text) }
          return .maybeTyped
        },
        onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) },
        onAppendMemory: { _, entry in self.memory.withValue { $0.append(entry) } })
    }

    var warnings: [String] { memory.value.filter { $0.contains("do not act on it twice") } }
  }

  private let graph = LoopGraph(
    project: ProjectRef(path: "/tmp/maybe-typed", name: "maybe"),
    nodes: [
      LoopNode(
        title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "work"), state: .running)
    ])

  @Test
  func aSendIsKeptWithAWarningAndNeverTypedAgain() async {
    let world = World()
    let store = world.store(graph)
    await store.handle(.messageNode(graph.nodes[0].id, text: "news", from: nil, followUp: nil))
    await store.finishSessionTyping()
    await store.handle(.refreshUsage)

    #expect(world.typed.value.count == 1)
    #expect(world.ensured.value == 0)
    #expect(world.warnings.count == 1)
    #expect(world.warnings.first?.hasSuffix("[graphcode] news") == true)
  }

  @Test
  func aFollowUpLeavesTheQueue() async {
    let world = World()
    let store = world.store(graph)
    await store.handle(.messageNode(graph.nodes[0].id, text: "news", from: nil, followUp: true))
    await store.handle(.refreshUsage)
    await store.handle(.refreshUsage)

    #expect(world.typed.value.count == 1)
    #expect(world.warnings.count == 1)
  }

  @Test
  func aBroadcastDoesNotRelaunchTheLoop() async {
    let world = World()
    let store = world.store(graph)
    await store.handle(.broadcastMessage(text: "rebase", from: nil))

    #expect(world.typed.value.count == 1)
    #expect(world.ensured.value == 0)
    #expect(world.warnings.count == 1)
  }

  @Test
  func aLoopThatMayHaveBeenAskedToStopIsNotKilled() async {
    let world = World()
    let store = world.store(graph)
    await store.handle(.stopNode(graph.nodes[0].id))

    #expect(world.typed.value.count == 1)
    #expect(world.ended.value == 0)
    #expect(world.memory.value.contains { $0.contains("may not have got the request") })
  }
}
