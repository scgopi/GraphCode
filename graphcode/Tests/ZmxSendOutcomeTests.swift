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

  private func run(
    _ statuses: [Int], text: String = "hello", backend: CLISessionBackendKind = .claudeCode,
    goneAfter: Int = 1000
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
    let (status, output) = await session.waitForExit()
    let sent = (try? Data(contentsOf: home.appendingPathComponent("sent"))) ?? Data()
    return Result(
      status: status ?? -1, output: output,
      sent: sent.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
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
