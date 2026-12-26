import Foundation
import Testing

@testable import GraphcodeKit

private actor FakeHost {
  private(set) var received: [RelayedCommand] = []
  private var answer: @Sendable (RelayedCommand) -> RelayReply = { _ in .applied }

  func answers(_ answer: @escaping @Sendable (RelayedCommand) -> RelayReply) {
    self.answer = answer
  }

  func take(_ command: RelayedCommand) -> RelayReply {
    received.append(command)
    return answer(command)
  }

  var texts: [String] { received.map(\.text) }
}

/// Writes for real, then reports what a dying disk would.
private final class FailingDisk: @unchecked Sendable {
  var failsAfterAppending = false
  var failsToReplace = false
  private struct Dead: Error {}

  func append(_ data: Data, _ url: URL) throws {
    try DurableFile.append(data, to: url)
    if failsAfterAppending { throw Dead() }
  }

  func replace(_ url: URL, _ data: Data) throws {
    if failsToReplace { throw Dead() }
    try DurableFile.replace(url, with: data)
  }
}

extension RelayedCommand {
  fileprivate var text: String {
    if case .mailroomPost(let text, _, _) = command { return text }
    return ""
  }
}

@Suite
struct RelayStoreTests {
  private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-relay-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
  }

  private func post(
    _ text: String, origin: String = "mac", path: String = "/srv/app"
  ) -> RelayedCommand {
    RelayedCommand(
      origin: origin, projectPath: path, command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  /// For the tests that save hundreds of commands: no flush after each.
  private func quickOutbox(_ directory: URL) throws -> RelayOutbox {
    try RelayOutbox(
      host: "build", directory: directory,
      append: { data, url in
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
      }, replace: nil)
  }

  private func files(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
  }

  private func file(_ directory: URL, _ prefix: String) throws -> URL {
    let name = try #require(try files(directory).first { $0.hasPrefix(prefix) })
    return directory.appendingPathComponent(name)
  }

  // MARK: - Outbox

  @Test
  func savedCommandsKeepTheirOrderAndIDsAcrossARestart() async throws {
    try await withDirectory { directory in
      let commands = (0..<20).map { post("\($0)") }
      let outbox = try RelayOutbox(host: "build", directory: directory)
      for command in commands { try await outbox.save(command) }
      try await outbox.save(commands[3])

      #expect(await outbox.waiting == commands)
      #expect(try await RelayOutbox(host: "build", directory: directory).waiting == commands)
      #expect(try await RelayOutbox(host: "other", directory: directory).waiting.isEmpty)
    }
  }

  @Test
  func aCommandLeavesTheOutboxOnlyOnceItIsAnswered() async throws {
    try await withDirectory { directory in
      let host = FakeHost()
      let outbox = try RelayOutbox(host: "build", directory: directory)
      for text in ["a", "b", "c"] { try await outbox.save(post(text)) }

      await host.answers { $0.text == "b" ? .unreachable : .applied }
      await outbox.drain(send: { await host.take($0) }, onRefused: { _, _ in })
      #expect(await host.texts == ["a", "b"])
      #expect(await outbox.waiting.map(\.text) == ["b", "c"])

      let restarted = try RelayOutbox(host: "build", directory: directory)
      await host.answers { _ in .applied }
      await restarted.drain(send: { await host.take($0) }, onRefused: { _, _ in })
      #expect(await host.texts == ["a", "b", "b", "c"])
      let ids = await host.received.map(\.id)
      #expect(ids[1] == ids[2])
      #expect(try await RelayOutbox(host: "build", directory: directory).waiting.isEmpty)
    }
  }

  @Test
  func aCommandToRetryHoldsUpOnlyItsOwnProjectAndOrigin() async throws {
    try await withDirectory { directory in
      let host = FakeHost()
      let outbox = try RelayOutbox(host: "build", directory: directory)
      try await outbox.save(post("a1"))
      try await outbox.save(post("b1", path: "/srv/other"))
      try await outbox.save(post("a2"))
      try await outbox.save(post("c1", origin: "laptop"))
      try await outbox.save(post("b2", path: "/srv/other"))

      await host.answers { $0.text == "a1" ? .retryLater("disk full") : .applied }
      await outbox.drain(send: { await host.take($0) }, onRefused: { _, _ in })
      #expect(await host.texts == ["a1", "b1", "c1", "b2"])
      #expect(await outbox.waiting.map(\.text) == ["a1", "a2"])
    }
  }

  @Test
  func aRefusedCommandIsReportedAndDoesNotBlockTheNext() async throws {
    try await withDirectory { directory in
      let host = FakeHost()
      let refused = FakeHost()
      let outbox = try RelayOutbox(host: "build", directory: directory)
      try await outbox.save(post("gone"))
      try await outbox.save(post("next"))
      await host.answers { $0.text == "gone" ? .refused("no such loop") : .applied }
      await outbox.drain(send: { await host.take($0) }) { command, reason in
        #expect(reason == "no such loop")
        _ = await refused.take(command)
      }
      #expect(await refused.texts == ["gone"])
      #expect(await host.texts == ["gone", "next"])
      #expect(await outbox.waiting.isEmpty)
    }
  }

  @Test
  func aHostThatNeverAnswersEndsThePassAndLosesNothing() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      try await outbox.save(post("a"))
      let started = ContinuousClock.now
      await outbox.drain(
        deadline: .milliseconds(50),
        send: { _ in
          try? await Task.sleep(for: .seconds(30))
          return .applied
        }, onRefused: { _, _ in })
      #expect(ContinuousClock.now - started < .seconds(10))
      #expect(await outbox.waiting.map(\.text) == ["a"])
    }
  }

  @Test
  func whatIsSavedDuringAPassGoesOutInTheSamePass() async throws {
    try await withDirectory { directory in
      let host = FakeHost()
      let outbox = try RelayOutbox(host: "build", directory: directory)
      try await outbox.save(post("a"))
      let late = post("late")
      await outbox.drain(
        send: { command in
          if command.text == "a" {
            try? await outbox.save(late)
            await outbox.drain(send: { await host.take($0) }, onRefused: { _, _ in })
          }
          return await host.take(command)
        }, onRefused: { _, _ in })
      #expect(await host.texts == ["a", "late"])
    }
  }

  @Test
  func aFullOutboxRefusesTheNewMessageAndKeepsTheRest() async throws {
    try await withDirectory { directory in
      let outbox = try quickOutbox(directory)
      for index in 0..<RelayOutbox.maxItems { try await outbox.save(post("\(index)")) }
      let extra = post("one too many")
      let error = await #expect(throws: RelayOutbox.SaveError.self) { try await outbox.save(extra) }
      #expect(error == .full(host: "build", waiting: 1_000))
      #expect(
        "\(try #require(error))"
          == "not sent: 1000 messages already wait for build and no more fit. "
          + "They are all kept; send this one again once build is back")
      let reopened = try RelayOutbox(host: "build", directory: directory)
      #expect(await reopened.waiting.map(\.text) == (0..<1_000).map(String.init))
    }
  }

  @Test
  func theByteLimitIsTheSumOfWhatWaits() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      let large = String(repeating: "x", count: 1_000_000)
      for _ in 0..<8 { try await outbox.save(post(large)) }
      await #expect(throws: RelayOutbox.SaveError.full(host: "build", waiting: 8)) {
        try await outbox.save(post(large))
      }
      try await outbox.save(post("small still fits"))
      await #expect(throws: RelayOutbox.SaveError.self) {
        try await outbox.save(post(String(repeating: "x", count: 1_100_000)))
      }
      #expect(await outbox.waiting.count == 9)
    }
  }

  @Test
  func onlyMessagesAndPostsAreSaved() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      let edit = RelayedCommand(
        origin: "mac", projectPath: "/srv/app", command: .deleteNode(UUID()))
      await #expect(throws: RelayOutbox.SaveError.notSaveable(host: "build")) {
        try await outbox.save(edit)
      }
      let far = RelayedCommand(
        origin: "mac", hops: 3, projectPath: "/srv/app",
        command: .mailroomPost(text: "x", topic: nil, from: nil))
      await #expect(throws: RelayedCommand.ValidationError.tooManyHops(3)) {
        try await outbox.save(far)
      }
      #expect(await outbox.waiting.isEmpty)
    }
  }

  @Test
  func theFileDoesNotGrowWithEverythingEverSent() async throws {
    try await withDirectory { directory in
      let outbox = try quickOutbox(directory)
      for index in 0..<(3 * RelayOutbox.compactionSlack) {
        try await outbox.save(post("\(index)"))
        await outbox.drain(send: { _ in .applied }, onRefused: { _, _ in })
      }
      try await outbox.save(post("kept"))
      let lines = try String(contentsOf: file(directory, "outbox-"), encoding: .utf8)
        .split(separator: "\n")
      #expect(lines.count <= RelayOutbox.compactionSlack + 2)
      #expect(
        try await RelayOutbox(host: "build", directory: directory).waiting.map(\.text) == ["kept"])
    }
  }

  // MARK: - Damage

  @Test
  func aDamagedOutboxIsReportedAndKeptAndItsOtherMessagesStillGo() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      for text in ["a", "b", "c"] { try await outbox.save(post(text)) }
      let url = try file(directory, "outbox-")
      var lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
      lines[1] = lines[1].replacingOccurrences(of: "\"b\"", with: "\"B\"")
      let damaged = Data(lines.joined(separator: "\n").utf8)
      try damaged.write(to: url)

      let reopened = try RelayOutbox(host: "build", directory: directory)
      #expect(reopened.damage?.contains("1 of 3 records could not be read") == true)
      #expect(await reopened.waiting.map(\.text) == ["a", "c"])
      let kept = try #require(try files(directory).first { $0.contains(".damaged-") })
      #expect(reopened.damage?.contains(kept) == true)
      #expect(try Data(contentsOf: directory.appendingPathComponent(kept)) == damaged)
      #expect(try RelayOutbox(host: "build", directory: directory).damage == nil)
    }
  }

  @Test(arguments: ["not a journal at all", "\0\0\0\0\0\0\0\0", "{\"id\":1}\n"])
  func aFileThatIsNotAJournalIsKept(content: String) async throws {
    try await withDirectory { directory in
      _ = try RelayLedger(directory: directory)
      let url = directory.appendingPathComponent("applied.log")
      try Data(content.utf8).write(to: url)
      let ledger = try RelayLedger(directory: directory)
      #expect(ledger.damage != nil)
      let kept = try file(directory, "applied.log.damaged-")
      #expect(try Data(contentsOf: kept) == Data(content.utf8))
    }
  }

  @Test
  func anAppendCutShortByACrashIsNotDamage() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      for text in ["a", "b"] { try await outbox.save(post(text)) }
      let url = try file(directory, "outbox-")
      let whole = try Data(contentsOf: url)
      let firstLine = try #require(whole.firstIndex(of: UInt8(ascii: "\n"))) + 1
      for length in firstLine..<whole.count {
        try whole.prefix(length).write(to: url)
        let reopened = try RelayOutbox(host: "build", directory: directory)
        #expect(reopened.damage == nil)
        #expect(await reopened.waiting.map(\.text) == ["a"])
      }
      let reopened = try RelayOutbox(host: "build", directory: directory)
      try await reopened.save(post("c"))
      #expect(
        try await RelayOutbox(host: "build", directory: directory).waiting.map(\.text)
          == ["a", "c"])
    }
  }

  @Test
  func aFileThatCannotBeOpenedIsLeftAlone() async throws {
    try await withDirectory { directory in
      try FileManager.default.createDirectory(
        at: directory.appendingPathComponent("applied.log"), withIntermediateDirectories: true)
      #expect(throws: (any Error).self) { try RelayLedger(directory: directory) }
      #expect(try files(directory) == ["applied.log"])
    }
  }

  @Test
  func aMessageThatCannotBeWrittenIsRefusedAndNotKept() async throws {
    try await withDirectory { directory in
      let outbox = try RelayOutbox(host: "build", directory: directory)
      try await outbox.save(post("a"))
      try FileManager.default.removeItem(at: directory)
      let error = await #expect(throws: RelayOutbox.SaveError.self) {
        try await outbox.save(post("b"))
      }
      #expect(error.map { "\($0)" }?.hasPrefix("not sent: the message for build") == true)
      #expect(await outbox.waiting.map(\.text) == ["a"])
    }
  }

  @Test
  func aMessageWhoseWriteFailedAfterReachingTheFileDoesNotGoOutLater() async throws {
    try await withDirectory { directory in
      let disk = FailingDisk()
      let outbox = try RelayOutbox(
        host: "build", directory: directory, append: disk.append, replace: disk.replace)
      try await outbox.save(post("a"))

      disk.failsAfterAppending = true
      let error = await #expect(throws: RelayOutbox.SaveError.self) {
        try await outbox.save(post("told it was not sent"))
      }
      #expect(error.map { "\($0)" }?.hasPrefix("not sent:") == true)
      #expect(
        try await RelayOutbox(host: "build", directory: directory).waiting.map(\.text) == ["a"])

      disk.failsAfterAppending = false
      try await outbox.save(post("b"))
      #expect(
        try await RelayOutbox(host: "build", directory: directory).waiting.map(\.text)
          == ["a", "b"])
    }
  }

  @Test
  func whenTheFailedWriteCannotBeTakenBackTheSenderIsToldItMayGoOut() async throws {
    try await withDirectory { directory in
      let disk = FailingDisk()
      let outbox = try RelayOutbox(
        host: "build", directory: directory, append: disk.append, replace: disk.replace)
      try await outbox.save(post("a"))
      disk.failsAfterAppending = true
      disk.failsToReplace = true
      let error = await #expect(throws: RelayOutbox.SaveError.self) {
        try await outbox.save(post("uncertain"))
      }
      #expect(error.map { "\($0)" }?.contains("may still go out") == true)

      disk.failsAfterAppending = false
      await #expect(throws: RelayOutbox.SaveError.self) { try await outbox.save(post("c")) }
      disk.failsToReplace = false
      try await outbox.save(post("d"))
      let reopened = try RelayOutbox(host: "build", directory: directory)
      #expect(reopened.damage == nil)
      #expect(await reopened.waiting.map(\.text) == ["a", "d"])
    }
  }

  // MARK: - Ledger

  @Test
  func anAppliedIDIsKnownAfterARestart() async throws {
    try await withDirectory { directory in
      let command = post("a")
      let ledger = try RelayLedger(directory: directory)
      #expect(await !ledger.contains(command.id))
      try await ledger.record(command)
      try await ledger.record(command)
      let reopened = try RelayLedger(directory: directory)
      #expect(await reopened.contains(command.id))
      #expect(await !reopened.contains(UUID()))
    }
  }

  @Test
  func oldIDsAreForgottenPerOrigin() async throws {
    try await withDirectory { directory in
      let ledger = try RelayLedger(directory: directory, retainedPerOrigin: 10)
      let quiet = post("quiet", origin: "laptop")
      try await ledger.record(quiet)
      let busy = (0..<200).map { post("\($0)") }
      for command in busy { try await ledger.record(command) }

      let reopened = try RelayLedger(directory: directory, retainedPerOrigin: 10)
      #expect(await reopened.contains(quiet.id))
      for command in busy.suffix(10) { #expect(await reopened.contains(command.id)) }
      #expect(await !reopened.contains(busy[0].id))
      let lines = try String(
        contentsOf: directory.appendingPathComponent("applied.log"), encoding: .utf8
      ).split(separator: "\n")
      #expect(lines.count <= 31)
    }
  }
}
