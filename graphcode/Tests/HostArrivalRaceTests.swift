import Foundation
import Testing

@testable import GraphcodeKit

/// Commands that meet the end of an arrival, each at a fixed moment.
@Suite(.timeLimit(.minutes(1)))
struct HostArrivalRaceTests: HostArrivalTesting {
  typealias Host = HostHandoverTests.Host

  /// A command for the project comes right after the gate has opened, before anyone else hears
  /// of it. Returns how often that was.
  private func commandAtTheOpening(
    _ registry: ProjectRegistry, _ host: Host, during body: () async throws -> Void
  ) async throws -> Int {
    let window = await client(registry, .v2(version: 2))
    let openings = Counter()
    let atStep: @Sendable (HandoverGate.Step) async -> Void = { step in
      guard step == .opened else { return }
      openings.add()
      await registry.handle(.openProject(path: host.project), connectionID: window.id)
    }
    try await HandoverGate.$stepForTests.withValue(atStep) { try await body() }
    return openings.value
  }

  private func arrives(_ texts: [String], _ host: Host) async -> Bool {
    for _ in 0..<50 {
      if posts(host) == texts { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  @Test
  func aCommandRightAfterTheOpeningKeepsNoMessageBack() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("held", in: host.project), connectionID: loop.id)
      let openings = try await commandAtTheOpening(registry, host) {
        #expect(await delivered(registry, host) == nil)
        #expect(await settles { arrivals.load(host.project)?.stage == .settled })
      }
      #expect(openings == 1)
      await registry.handle(post("late", in: host.project), connectionID: loop.id)
      #expect(await arrives(["held", "late"], host), "\(posts(host))")
      #expect(await loop.errors.isEmpty)
    }
  }

  /// It saw the arrival still going on, and reaches the gate only after its end.
  @Test
  func norDoesOneThatWasOnItsWayToTheGateBefore() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      let window = await client(registry, .v2(version: 2))
      await registry.handle(post("held", in: host.project), connectionID: loop.id)
      let (isThere, there) = AsyncStream<Void>.makeStream()
      let (mayGoOn, goOn) = AsyncStream<Void>.makeStream()
      let atStep: @Sendable (HandoverGate.Step) async -> Void = { step in
        guard step == .saving else { return }
        there.finish()
        for await _ in mayGoOn {}
      }
      let command = Task {
        await HandoverGate.$stepForTests.withValue(atStep) {
          await registry.handle(.openProject(path: host.project), connectionID: window.id)
        }
      }
      for await _ in isThere {}
      #expect(await delivered(registry, host) == nil)
      #expect(await settles { arrivals.load(host.project)?.stage == .settled })
      goOn.finish()
      await command.value
      await registry.handle(post("late", in: host.project), connectionID: loop.id)
      #expect(await arrives(["held", "late"], host), "\(posts(host))")
      #expect(await loop.errors.isEmpty)
    }
  }

  /// The same moment, and the Mac takes the project back right then.
  @Test
  func norWhenTheProjectIsTakenBackRightThen() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let mac = await client(registry, .v2(version: 2))
      let loop = await client(registry, .v1)
      await registry.handle(post("1", in: macName), connectionID: loop.id)
      func ask(_ action: HostHandoverCommand.Action) async -> String? {
        await registry.apply(
          .hostHandover(.init(action: action, projectPath: host.project, limit: 5)),
          connectionID: mac.id)?.error
      }
      let openings = try await commandAtTheOpening(registry, host) {
        #expect(await ask(.freeze) == nil)
        await registry.handle(post("2", in: macName), connectionID: loop.id)
        try host.own("mac", 3)
        #expect(await ask(.letGo) == nil)
      }
      #expect(openings > 0)
      await registry.handle(post("3", in: macName), connectionID: loop.id)
      #expect(posts(host) == ["1"])
      let texts = try await waiting(host).map { relayed in
        if case .mailroomPost(let text, _, _) = relayed.command { text } else { "?" }
      }
      #expect(texts == ["2", "3"])
      let held = RelayOutbox.waiting(in: try Data(contentsOf: heldMessages(host)))
      #expect(held.commands.isEmpty)
      #expect(await loop.errors.isEmpty)
    }
  }

  /// The end of an arrival is written down before the gate opens, or the gate stays as it is.
  @Test
  func theGateOpensOnlyOnceTheEndIsWrittenDown() async throws {
    struct DiskFull: Error {}
    let host = try Host()
    defer { host.remove() }
    let gate = HandoverGate(supportDirectory: host.support) { _ in nil }
    let project = host.project
    func isApplied(_ text: String) async throws -> Bool {
      let command = RelayedCommand(
        origin: "handover", projectPath: project,
        command: .mailroomPost(text: text, topic: nil, from: nil))
      return try await gate.perform(command) { true } == true
    }
    #expect(await gate.saveMessages(project) { true })
    #expect(try await !isApplied("1"))
    await #expect(throws: DiskFull.self) {
      try await gate.release(
        project, send: { _ in .applied }, onRefused: { _, _ in }, onEmpty: { throw DiskFull() })
    }
    #expect(try await !isApplied("2"))
    try await gate.release(project, send: { _ in .applied }, onRefused: { _, _ in })
    #expect(try await gate.saved(project).isEmpty)
    #expect(await gate.saveMessages(project) { false } == false)
    #expect(try await isApplied("3"))
  }
}
