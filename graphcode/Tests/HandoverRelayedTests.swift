import Foundation
import Testing

@testable import GraphcodeKit

/// Messages that the old owner has applied and whose sender never heard so.
@Suite(.timeLimit(.minutes(1)))
struct HandoverRelayedTests: HostArrivalTesting {
  private typealias Host = HostHandoverTests.Host

  private func relayed(_ text: String, to host: Host, id: UUID = UUID()) -> DaemonCommand {
    .relayedCommand(
      RelayedCommand(
        id: id, origin: "a third machine", projectPath: host.project,
        command: .mailroomPost(text: text, topic: nil, from: nil)))
  }

  private func call(
    _ action: HostHandoverCommand.Action, _ registry: ProjectRegistry, _ host: Host
  ) async throws {
    let mac = await client(registry, .v2(version: 2))
    let result = await registry.apply(
      .hostHandover(.init(action: action, projectPath: host.project, limit: 5)),
      connectionID: mac.id)
    #expect(result?.error == nil)
  }

  private func files(_ host: Host) -> HandoverFiles {
    HandoverFiles(supportDirectory: host.support, project: host.project, id: UUID())
  }

  /// What `old` has at its freeze arrives at `new`, with the graph under its name there.
  private func move(_ old: Host, to new: Host) throws {
    var copy = try files(old).bundle().files
    copy[HandoverFiles.graphName] = try files(new).bundle().files[HandoverFiles.graphName]
    let there = files(new)
    try there.stage(HandoverBundle(files: copy))
    try there.install()
  }

  /// A third machine repeats to the new owner what the old one applied: its answer was lost.
  @Test(arguments: [true, false])
  func aRepeatedMessageIsNotAppliedByTheNewOwnerToo(isStarted: Bool) async throws {
    let (old, new) = (try Host(), try Host())
    defer {
      old.remove()
      new.remove()
    }
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try old.own("host", 2)
      let first = await old.registry()
      let id = UUID()
      try await call(.start, first, old)
      let sender = await client(first, .v2(version: 2))
      _ = await first.apply(relayed("once", to: old, id: id), connectionID: sender.id)
      #expect(await settles { posts(old) == ["once"] })
      try old.freezes.freeze(old.project, attempt: UUID())
      try await call(.freeze, first, old)

      try move(old, to: new)
      try new.own("host", 3)
      let second = await new.registry()
      if isStarted { try await call(.start, second, new) } else { await second.recoverSessions() }
      let again = await client(second, .v2(version: 2))
      let repeated = await second.apply(relayed("once", to: new, id: id), connectionID: again.id)
      #expect(repeated?.error == nil)
      _ = await second.apply(relayed("after", to: new), connectionID: again.id)
      #expect(await settles { posts(new).last == "after" })
      #expect(posts(new) == ["once", "after"])
    }
  }

  /// The Mac applied it before the freeze, and this host never heard so and still has it.
  @Test
  func aMessageWhoseAnswerFromTheMacWasLostIsNotAppliedHere() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("at the Mac", in: macName), connectionID: loop.id)
      let lost = try #require(try await waiting(host).first)
      try HandoverRelayed(supportDirectory: host.support, project: host.project)
        .saveLearned(JSONEncoder().encode([lost.origin: [lost.id]]))
      try host.own("host", 2)
      await registry.handle(post("new", in: macName), connectionID: loop.id)
      #expect(await delivered(registry, host) == nil)
      #expect(await settles { arrivals.load(host.project)?.stage == .settled })
      // The graph is written to the disk by a writer of its own, after the answer.
      #expect(await settles { posts(host) == ["new"] })
      #expect(try await waiting(host).isEmpty)
    }
  }

  @Test
  func theFilesOfTheIDsGoWithTheHandover() async throws {
    try await serving { host in
      let ids = HandoverRelayed(supportDirectory: host.support, project: host.project)
      try ids.saveLearned(JSONEncoder().encode(["a": [UUID()]]))
      try host.own("host", 2)
      let registry = await host.registry()
      let attempt = UUID()
      try host.freezes.freeze(host.project, attempt: attempt)
      try await call(.freeze, registry, host)
      // Passed on, though this machine applied nothing itself.
      #expect(try ids.learnedIDs() == nil)
      #expect(try ids.appliedFile().map(HandoverRelayed.read)?.keys.sorted() == ["a"])
      try host.freezes.thaw(host.project, attempt: attempt)
      try await call(.thaw, registry, host)
      #expect(try ids.appliedFile() == nil)
    }
  }

  @Test
  func anUndoneInstallLeavesNoIDs() throws {
    let host = try Host()
    defer { host.remove() }
    let ids = HandoverRelayed(supportDirectory: host.support, project: host.project)
    try ids.saveApplied(["a": [UUID()]])
    let there = files(host)
    try there.stage(try there.bundle())
    try there.install()
    #expect(try ids.learnedIDs()?.count == 1)
    try there.putBack()
    #expect(try ids.learnedIDs() == nil)
    // A copy without them takes away what an earlier one left.
    try ids.saveLearned(JSONEncoder().encode(["a": [UUID()]]))
    try ids.forgetApplied()
    let next = files(host)
    try next.stage(try next.bundle())
    try next.install()
    #expect(try ids.learnedIDs() == nil)
  }

  @Test
  func idsThatAreNotInOrderAreRefused() throws {
    let good = try JSONEncoder().encode(["a": [UUID()]])
    #expect(try HandoverRelayed.read(good).count == 1)
    let long = String(repeating: "x", count: RelayedCommand.maxOriginBytes + 1)
    let many = [String: [UUID]](
      uniqueKeysWithValues: [("a", Array(repeating: UUID(), count: HandoverRelayed.mostIDs + 1))])
    let bad: [Data] = [
      Data(), Data("[]".utf8), Data(#"{"a":["no id"]}"#.utf8), Data(#"{"":[]}"#.utf8),
      Data(#"{"a\u0007":[]}"#.utf8), try JSONEncoder().encode([long: [UUID]()]),
      try JSONEncoder().encode(many),
    ]
    let host = try Host()
    defer { host.remove() }
    var copy = try files(host).bundle().files
    for data in bad {
      #expect(throws: (any Error).self) { try HandoverRelayed.read(data) }
      copy[HandoverFiles.relayedName] = data
      let damaged = HandoverBundle(files: copy)
      #expect(throws: (any Error).self) { try files(host).stage(damaged) }
    }
  }

  @Test
  func whatIsLearnedCountsLikeWhatWasAppliedHere() async throws {
    let folder = URL(fileURLWithPath: "/tmp/gc-ledger-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: folder) }
    func command(_ id: UUID) -> RelayedCommand {
      RelayedCommand(
        id: id, origin: "a", projectPath: "/p",
        command: .mailroomPost(text: "x", topic: nil, from: nil))
    }
    let (mine, theirs, later) = (
      (0..<4).map { _ in UUID() }, (0..<4).map { _ in UUID() }, (0..<4).map { _ in UUID() }
    )
    let ledger = try RelayLedger(directory: folder, retainedPerOrigin: 4)
    for id in mine { try await ledger.record(command(id)) }
    for _ in 0..<2 { try await ledger.learn(["a": theirs, "b": [mine[0]]]) }
    let all = await ledger.idsByOrigin["a"]
    #expect(
      all == zip(mine, theirs).flatMap { [$1, $0] }
        || all == zip(mine, theirs).flatMap { [$0, $1] })
    let again = try RelayLedger(directory: folder, retainedPerOrigin: 4)
    #expect(await again.idsByOrigin["a"] == all)
    #expect(await again.idsByOrigin["b"] == nil)
    // The oldest are forgotten from both alike.
    for id in later { try await again.record(command(id)) }
    let kept = await Set(again.idsByOrigin["a"] ?? [])
    #expect(kept.isSuperset(of: later))
    #expect(abs(kept.intersection(mine).count - kept.intersection(theirs).count) <= 1)
  }
}
