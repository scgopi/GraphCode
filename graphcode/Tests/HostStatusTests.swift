import Foundation
import Testing

@testable import GraphcodeKit

/// What a person is told about a machine that owns projects, and who is told it.
@Suite
struct HostStatusTests {
  private static let path = "ssh://dev@box.example/srv/app"
  private static let utc = TimeZone(identifier: "UTC")!
  /// 2026-12-26 14:02:00 UTC
  private static let since = Date(timeIntervalSince1970: 1_798_293_720)

  private func line(
    _ state: HostStatus.State, waiting: Int = 0, asOf: Date? = since - 60, refusal: String? = nil,
    now: Date = since + 600
  ) -> String {
    HostStatus(
      host: "ssh://dev@box.example", state: state, waitingMessages: waiting,
      projects: [.init(path: Self.path, asOf: asOf, refusal: refusal)]
    ).summary(of: Self.path, now: now, timeZone: Self.utc)
  }

  @Test
  func eachStateHasItsWords() {
    #expect(line(.connected) == "dev@box.example: connected")
    #expect(line(.connecting, asOf: nil) == "dev@box.example: connecting")
    #expect(
      line(.away(since: Self.since, reason: "no route"), waiting: 2)
        == "dev@box.example: away since 14:02 (no route) · loops as of 14:01 · 2 messages wait")
    #expect(
      line(.refused(reason: "older daemon"), waiting: 1)
        == "dev@box.example: cannot be used (older daemon) · loops as of 14:01 · 1 message waits")
    #expect(
      line(.connected, refusal: "the folder is gone")
        == "dev@box.example: connected, but not this project (the folder is gone)"
        + " · loops as of 14:01")
  }

  @Test
  func anotherDayIsNamed() {
    #expect(
      line(.away(since: Self.since, reason: "r"), now: Self.since + 86_400)
        == "dev@box.example: away since 2026-12-26 14:02 (r) · loops as of 2026-12-26 14:01")
  }

  @Test
  func aHostCannotWriteToTheTerminal() {
    let text = line(.refused(reason: "a\u{1B}[2Jb\nc\u{2028}d"), asOf: nil)
    #expect(text == "dev@box.example: cannot be used (a [2Jb c d)")
  }

  @Test
  func theEventKeepsItsSpelling() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let event = DaemonEvent.hostsChanged([
      HostStatus(
        host: "box", state: .away(since: Date(timeIntervalSinceReferenceDate: 5), reason: "r"),
        waitingMessages: 1, projects: [.init(path: "ssh://box/a")])
    ])
    #expect(
      String(decoding: try encoder.encode(event), as: UTF8.self)
        == #"{"hostsChanged":{"_0":[{"host":"box","projects":[{"path":"ssh://box/a"}],"state":{"away":{"reason":"r","since":5}},"waitingMessages":1}]}}"#
    )
  }

  // MARK: - Who is told, and how often

  private actor World {
    var hosts: [HostStatus] = []
    private(set) var sent: [UUID: [[HostStatus]]] = [:]
    var gone: Set<UUID> = []

    func set(_ waiting: Int) {
      hosts = [HostStatus(host: "box", state: .connected, waitingMessages: waiting)]
    }
    func leave(_ id: UUID) { gone.insert(id) }
    func take(_ hosts: [HostStatus], _ id: UUID) -> Bool {
      sent[id, default: []].append(hosts)
      return !gone.contains(id)
    }
    func counts(_ id: UUID) -> [Int] { (sent[id] ?? []).map { $0.first?.waitingMessages ?? -1 } }
  }

  private func board(_ world: World, pause: Duration) -> HostBoard {
    HostBoard(pause: pause, read: { await world.hosts }, send: { await world.take($0, $1) })
  }

  private func settles(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
  }

  @Test
  func aBurstMakesFewEventsAndEndsWithTheLastState() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let board = board(world, pause: .milliseconds(200))
      let window = UUID()
      await board.announced([ClientCapability.hostsV1.rawValue], by: window)
      #expect(await settles { await world.counts(window) == [-1] })
      for count in 1...50 {
        await world.set(count)
        await board.changed()
        try await Task.sleep(for: .milliseconds(2))
      }
      #expect(await settles { await world.counts(window).last == 50 })
      #expect(await world.counts(window).count <= 5)
      let told = await world.counts(window)
      await board.changed()
      try await Task.sleep(for: .milliseconds(400))
      #expect(await world.counts(window) == told)
    }
  }

  @Test
  func aNewWindowDoesNotWaitOutThePause() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let board = board(world, pause: .seconds(60))
      let first = UUID()
      await board.announced([ClientCapability.hostsV1.rawValue], by: first)
      #expect(await settles { await world.counts(first) == [-1] })
      let second = UUID()
      await board.announced([ClientCapability.hostsV1.rawValue], by: second)
      #expect(await settles { await world.counts(second) == [-1] })
      #expect(await world.counts(first) == [-1])
    }
  }

  @Test
  func whoDidNotAskOrIsGoneIsNotTold() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let world = World()
      let board = board(world, pause: .milliseconds(10))
      let old = UUID()
      let gone = UUID()
      let stays = UUID()
      await board.announced([ClientCapability.nodesChanged.rawValue], by: old)
      await world.leave(gone)
      for window in [gone, stays] {
        await board.announced([ClientCapability.hostsV1.rawValue], by: window)
      }
      #expect(await settles { await world.counts(gone).count == 1 })
      await world.set(3)
      await board.changed()
      #expect(await settles { await world.counts(stays).last == 3 })
      #expect(await world.counts(gone) == [-1])
      #expect(await world.counts(old).isEmpty)
    }
  }

  @Test
  func withNothingInUseNobodyIsTold() async throws {
    try await RemoteDaemons.$servingOverride.withValue(false) {
      let world = World()
      let board = board(world, pause: .milliseconds(10))
      let window = UUID()
      await board.announced([ClientCapability.hostsV1.rawValue], by: window)
      await board.changed()
      try await Task.sleep(for: .milliseconds(200))
      #expect(await world.counts(window).isEmpty)
    }
  }
}
