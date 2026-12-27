import Foundation
import Testing

@testable import GraphcodeKit

@Suite struct HandoverFreezeTests {
  private let support = URL(fileURLWithPath: "/tmp/gc-freeze-\(UUID().uuidString.prefix(8))")
  private let project = "/srv/app"

  private var freezes: HandoverFreezes { HandoverFreezes(supportDirectory: support) }

  private func remove() { try? FileManager.default.removeItem(at: support) }

  @Test
  func onlyTheAttemptThatFrozeAProjectThawsIt() throws {
    defer { remove() }
    let attempt = UUID()
    let other = UUID()
    #expect(!freezes.isFrozen(project))
    try freezes.freeze(project, attempt: attempt)
    #expect(freezes.isFrozen(project) && !freezes.isFrozen("/srv/other"))
    #expect(throws: HandoverFreezes.FreezeError.heldByAnother(attempt)) {
      try freezes.freeze(project, attempt: other)
    }
    try freezes.thaw(project, attempt: other)
    #expect(freezes.isFrozen(project))
    #expect(try !freezes.renew(project, attempt: other))
    try freezes.thaw(project, attempt: attempt)
    #expect(!freezes.isFrozen(project))
    #expect(try !freezes.renew(project, attempt: attempt))
    try freezes.thaw(project, attempt: attempt)
  }

  private final class Clock {
    private var clock = HandoverThawClock()
    func isDue(_ sign: String?, _ now: ContinuousClock.Instant) -> Bool {
      clock.isDue("/srv/app", sign: sign, now: now)
    }
  }

  @Test
  func theHostThawsOnlyWithoutASignOfLife() throws {
    defer { remove() }
    let attempt = UUID()
    let start = ContinuousClock.now
    let clock = Clock()
    #expect(!clock.isDue(freezes.sign(of: project), start))
    try freezes.freeze(project, attempt: attempt)
    #expect(!clock.isDue(freezes.sign(of: project), start))
    let almost = start.advanced(by: .seconds(899))
    #expect(!clock.isDue(freezes.sign(of: project), almost))
    #expect(try freezes.renew(project, attempt: attempt))
    let after = start.advanced(by: .seconds(1_000))
    #expect(!clock.isDue(freezes.sign(of: project), after))
    let due = after.advanced(by: HandoverThawClock.limit)
    #expect(clock.isDue(freezes.sign(of: project), due))
    // A restarted daemon counts from the beginning.
    let restarted = Clock()
    #expect(!restarted.isDue(freezes.sign(of: project), due))

    let old = try #require(freezes.sign(of: project))
    #expect(try freezes.renew(project, attempt: attempt))
    try freezes.thawItself(project, sign: old)
    #expect(freezes.isFrozen(project))
    try freezes.thawItself(project, sign: try #require(freezes.sign(of: project)))
    #expect(!freezes.isFrozen(project))
  }

  @Test
  func aTestCanOnlyShortenALimit() {
    func limit(_ given: String?) -> Duration {
      HandoverTestLimit.shortened(
        .seconds(900), environment: given.map { [HandoverTestLimit.variable: $0] } ?? [:])
    }
    #expect(HandoverThawClock.limit == .seconds(900))
    #expect(limit(nil) == .seconds(900))
    #expect(limit("40") == .seconds(40))
    for given in ["1000", "0", "-5", "soon", ""] {
      #expect(limit(given) == .seconds(900))
    }
  }

  @Test
  func aDamagedFreezeHoldsAndHasAWayOut() throws {
    defer { remove() }
    try freezes.freeze(project, attempt: UUID())
    try Data("{".utf8).write(to: freezes.url(for: project))
    #expect(freezes.isFrozen(project))
    let start = ContinuousClock.now
    let clock = Clock()
    #expect(!clock.isDue(freezes.sign(of: project), start))
    #expect(
      clock.isDue(freezes.sign(of: project), start.advanced(by: HandoverThawClock.limit)))
    let attempt = UUID()
    try freezes.freeze(project, attempt: attempt)
    try freezes.thaw(project, attempt: attempt)
    #expect(!freezes.isFrozen(project))
  }
}

@Suite struct HandoverGateTests {
  private let support = URL(fileURLWithPath: "/tmp/gc-gate-\(UUID().uuidString.prefix(8))")
  private let project = "ssh://dev@host/srv/app"

  private actor Log {
    private(set) var ids: [UUID] = []
    private(set) var isOver = false
    func add(_ id: UUID) { ids.append(id) }
    func end() { isOver = true }
  }

  private func gate(held reason: String? = nil) -> HandoverGate {
    HandoverGate(supportDirectory: support) { _ in reason }
  }

  private func message(_ text: String) -> RelayedCommand {
    RelayedCommand(
      origin: "test", projectPath: project,
      command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  private func remove() { try? FileManager.default.removeItem(at: support) }

  @Test
  func messagesAreSavedAndEverythingElseIsRefused() async throws {
    defer { remove() }
    let gate = gate()
    #expect(try await gate.perform(message("before")) { 1 } == 1)
    await gate.hold(project, because: "It is being taken back.")
    #expect(try await gate.perform(message("held")) { 1 } == nil)
    let delete = RelayedCommand(
      origin: "test", projectPath: project, command: .deleteNode(UUID()))
    let held = HandoverGate.Held(reason: "It is being taken back.")
    await #expect(throws: held) { try await gate.perform(delete) { 1 } }
    await #expect(throws: held) { try await gate.work(on: project) { 1 } }
    #expect(try await gate.work(on: "/another") { 1 } == 1)
    #expect(try await gate.saved(project).count == 1)
  }

  @Test
  func aFreezeWaitsForWhatIsUnderWay() async throws {
    defer { remove() }
    let gate = gate()
    let log = Log()
    let started = AsyncStream<Void>.makeStream()
    let mayEnd = AsyncStream<Void>.makeStream()
    let work = Task { [project] in
      try await gate.work(on: project) {
        started.continuation.yield()
        for await _ in mayEnd.stream { break }
        await log.end()
      }
    }
    for await _ in started.stream { break }
    await gate.hold(project, because: "held")
    let quiet = Task { [project] in
      try await gate.quiet(project)
      return await log.isOver
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(await !log.isOver)
    mayEnd.continuation.yield()
    #expect(try await quiet.value)
    try await work.value
  }

  /// A restart in between: the messages are still there and go out once, in order.
  @Test
  func savedMessagesSurviveARestart() async throws {
    defer { remove() }
    let messages = (0..<3).map { message("\($0)") }
    let first = gate(held: "held")
    for message in messages { #expect(try await first.perform(message) { 1 } == nil) }

    let second = gate(held: "held")
    let log = Log()
    await #expect(throws: HandoverFailure.self) {
      try await second.release(project) { _ in
        .unreachable
      } onRefused: { _, _ in
      }
    }
    #expect(await second.reason(project) == "held")
    try await second.release(project) { command in
      await log.add(command.id)
      return .applied
    } onRefused: { _, _ in
    }
    #expect(await log.ids == messages.map(\.id))
    #expect(await second.reason(project) == nil)
    #expect(try await gate().saved(project).isEmpty)
  }

  /// None may be saved after the last look and then stay behind.
  @Test
  func messagesThatComeDuringTheReleaseAreNotLeftBehind() async throws {
    defer { remove() }
    let gate = gate(held: "held")
    let log = Log()
    let messages = (0..<200).map { message("\($0)") }
    _ = try await gate.perform(messages[0]) {}
    let sending = Task {
      for message in messages.dropFirst() {
        _ = try await gate.perform(message) { await log.add(message.id) }
      }
    }
    try await gate.release(project) { command in
      await log.add(command.id)
      return .applied
    } onRefused: { _, _ in
    }
    try await sending.value
    #expect(try await gate.saved(project).isEmpty)
    #expect(await log.ids == messages.map(\.id))
  }

  /// Killed after what held the project was gone and before the messages were handed on.
  @Test
  func messagesLeftByAKilledReleaseStillGoFirst() async throws {
    defer { remove() }
    let left = message("left")
    #expect(try await gate(held: "held").perform(left) {} == nil)

    let restarted = gate()
    let newer = message("newer")
    let log = Log()
    #expect(try await restarted.perform(newer) { await log.add(newer.id) } == nil)
    await #expect(throws: HandoverGate.Held.self) {
      try await restarted.work(on: project) { 1 }
    }
    #expect(await restarted.isUnfinished(project))
    try await restarted.release(project) { command in
      await log.add(command.id)
      return .applied
    } onRefused: { _, _ in
    }
    #expect(await log.ids == [left.id, newer.id])
    #expect(try await restarted.work(on: project) { 1 } == 1)
    #expect(await !restarted.isUnfinished(project))
  }

  @Test
  func aProjectWithNothingLeftIsNotHeld() async throws {
    defer { remove() }
    let first = gate(held: "held")
    _ = try await first.perform(message("handed on")) {}
    try await first.release(project) { _ in
      .applied
    } onRefused: { _, _ in
    }
    #expect(await gate().reason(project) == nil)
    #expect(await gate().reason("/another") == nil)
  }

  /// Many tries, because the moment between the last look and the opening is short.
  @Test
  func aMessageSavedWhileTheGateOpensIsNotLeftBehind() async throws {
    defer { remove() }
    for round in 0..<300 {
      let gate = gate(held: "held")
      let message = message("\(round)")
      let log = Log()
      async let sent: Void? = gate.perform(message) { await log.add(message.id) }
      try await gate.release(project) { command in
        await log.add(command.id)
        return .applied
      } onRefused: { _, _ in
      }
      _ = try await sent
      #expect(try await gate.saved(project).isEmpty)
      #expect(await log.ids == [message.id])
    }
  }

  // MARK: - Turns

  private func record(at step: HandoverRecord.Step) -> HandoverRecord {
    var record = HandoverRecord(direction: .toHost, macName: project)
    record.step = step
    return record
  }

  @Test
  func aTurnThatComesLateHasNoEffect() async throws {
    defer { remove() }
    let records = HandoverRecords(directory: support)
    let turns = HandoverTurns(records: records)
    var record = record(at: .freeze)
    let early = record
    await #expect(throws: HandoverTurns.TurnError.over) {
      try await turns.perform(early, limit: .seconds(5)) { 1 }
    }
    try records.save(record)
    #expect(try await turns.perform(early, limit: .seconds(5)) { 1 } == 1)
    #expect(try await turns.perform(early, limit: .seconds(5)) { 2 } == 2)
    record.undo = .init(reason: "called off")
    record.round += 1
    try records.save(record)
    await #expect(throws: HandoverTurns.TurnError.over) {
      try await turns.perform(early, limit: .seconds(5)) { 1 }
    }
    #expect(try await turns.perform(record, limit: .seconds(5)) { 3 } == 3)
  }

  @Test
  func aTurnStartsAfterTheOneBeforeItHasEnded() async throws {
    defer { remove() }
    let records = HandoverRecords(directory: support)
    let turns = HandoverTurns(records: records)
    let record = record(at: .freeze)
    try records.save(record)
    let log = Log()
    let started = AsyncStream<Void>.makeStream()
    let first = Task {
      try await turns.perform(record, limit: .seconds(5)) {
        started.continuation.yield()
        try await Task.sleep(for: .milliseconds(200))
        await log.end()
      }
    }
    for await _ in started.stream { break }
    #expect(try await turns.perform(record, limit: .seconds(5)) { await log.isOver })
    try await first.value
  }

  /// A thaw comes after the freeze it follows, and a freeze that hangs cannot hold it up.
  @Test
  func theNextTurnWaitsButNotForever() async throws {
    defer { remove() }
    let records = HandoverRecords(directory: support)
    let turns = HandoverTurns(records: records)
    var record = record(at: .freeze)
    try records.save(record)
    let log = Log()
    let started = AsyncStream<Void>.makeStream()
    let early = record
    let hanging = Task {
      try await turns.perform(early, limit: .milliseconds(300)) {
        started.continuation.yield()
        defer { Task { await log.end() } }
        try await Task.sleep(for: .seconds(60))
      }
    }
    for await _ in started.stream { break }
    record.undo = .init(reason: "called off")
    record.round += 1
    try records.save(record)
    let begun = ContinuousClock.now
    #expect(try await turns.perform(record, limit: .seconds(5)) { 1 } == 1)
    #expect(begun.duration(to: .now) < .seconds(30))
    await #expect(throws: HandoverFailure.self) { try await hanging.value }
  }
}
