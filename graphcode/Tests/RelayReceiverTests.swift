import Foundation
import IdentifiedCollections
import MailroomKit
import Testing

@testable import GraphcodeKit

private actor Sessions {
  private var presence: Presence = .idle
  private(set) var typed: [String] = []

  func set(_ presence: Presence) { self.presence = presence }
  func read() -> PresenceReading { PresenceReading(presence: presence, confidence: .reported) }
  func type(_ text: String) -> Bool {
    typed.append(text)
    return true
  }
}

/// A disk whose durable saves can be held, or made to fail.
private final class Disk: @unchecked Sendable {
  private let lock = NSLock()
  private let writer: GraphWriter
  private var held: [() -> Void] = []
  private var isHolding = false
  private var isFailing = false
  private var durableSaves = 0

  init(_ directory: URL) {
    writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory))
  }

  var saves: Int { lock.withLock { durableSaves } }
  func hold() { lock.withLock { isHolding = true } }
  func fail(_ fails: Bool) { lock.withLock { isFailing = fails } }

  func release() {
    let waiting = lock.withLock {
      isHolding = false
      defer { held = [] }
      return held
    }
    for start in waiting { start() }
  }

  func save(_ graph: LoopGraph) { writer.save(graph) }

  func saveDurably(_ graph: LoopGraph, _ completion: @escaping @Sendable (Bool) -> Void) {
    let start = { [writer] in writer.saveDurably(graph, completion: completion) }
    let (fails, holds) = lock.withLock {
      durableSaves += 1
      if isHolding { held.append(start) }
      return (isFailing, isHolding)
    }
    if fails { return completion(false) }
    if !holds { start() }
  }
}

@Suite
struct RelayReceiverTests {
  private let target = LoopNode(title: "Target", loopType: .turnBased, checkDescription: "?")
  private let worker = LoopNode(title: "Worker", loopType: .turnBased, checkDescription: "?")
  private let path = "/tmp/relay-receiver"

  private var graph: LoopGraph {
    LoopGraph(
      project: ProjectRef(path: path, name: "p"),
      nodes: [
        target,
        LoopNode(
          title: "Composite", loopType: .composite,
          subGraph: LoopGraph(project: ProjectRef(path: "sub", name: "sub"), nodes: [worker]),
          pilotState: .piloted),
      ])
  }

  private struct Host {
    let store: GraphStore
    let ledger: RelayLedger
    let receiver: RelayReceiver
  }

  private func onHost(
    _ body: (URL, Sessions, Disk) async throws -> Void
  ) async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-receiver-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      try await body(directory, Sessions(), Disk(directory))
    }
  }

  private func start(
    _ directory: URL, _ sessions: Sessions, _ disk: Disk,
    deadline: Duration = .seconds(5)
  ) throws -> Host {
    let store = GraphStore(
      graph: ProjectPersistence(baseDirectory: directory).loadGraph(path: path) ?? graph,
      onGraphChanged: { disk.save($0) },
      onSaveDurably: { disk.saveDurably($0, $1) },
      onDeliverMessage: { _, text, _ in MessageDelivery(await sessions.type(text)) },
      onReadPresence: { _, _ in await sessions.read() },
      onSessionAlive: { _, _ in true },
      onMailroomEnabled: { true },
      mailSaveDeadline: deadline,
      followUpPollInterval: .milliseconds(30))
    let ledger = try RelayLedger(directory: directory.appendingPathComponent("relay"))
    return Host(
      store: store, ledger: ledger,
      receiver: RelayReceiver(ledger: ledger) { _ in .store(store) })
  }

  private func relayed(_ command: GraphCommand, id: UUID = UUID()) -> RelayedCommand {
    RelayedCommand(id: id, origin: "mac", projectPath: path, command: command)
  }

  private func message(_ text: String, followUp: Bool = false) -> RelayedCommand {
    relayed(.messageNode(target.id, text: text, from: nil, followUp: followUp))
  }

  private func onDisk(_ directory: URL) -> LoopGraph? {
    ProjectPersistence(baseDirectory: directory).loadGraph(path: path)
  }

  private func wait(_ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline, await !condition() {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  private func settle() async { try? await Task.sleep(for: .milliseconds(200)) }

  @Test
  func aMessageIsTypedOnceHoweverOftenItIsSent() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = message("once")
      for _ in 0..<3 { #expect(await host.receiver.receive(command) == .applied) }
      await wait { await sessions.typed.count == 1 }
      await settle()
      #expect(await sessions.typed == ["[graphcode] once"])
      #expect(await host.ledger.contains(command.id))
      #expect(await host.store.graph.mailroom.filter { $0.body.contains("once") }.count == 1)
    }
  }

  @Test
  func aRetryThatArrivesDuringTheFirstCopyIsNotAppliedAgain() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = relayed(.mailroomPost(text: "slow", topic: nil, from: nil))
      disk.hold()
      async let first = host.receiver.receive(command)
      await wait { disk.saves == 1 }
      async let second = host.receiver.receive(command)
      async let third = host.receiver.receive(command)
      await settle()
      #expect(await !host.ledger.contains(command.id))
      #expect(disk.saves == 1)
      #expect(await host.store.graph.mailroom.count == 1)
      disk.release()
      #expect(await [first, second, third] == [.applied, .applied, .applied])
      #expect(await host.store.graph.mailroom.map(\.body) == ["slow"])
    }
  }

  @Test
  func nothingIsTypedBeforeTheMessageIsOnTheDisk() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      disk.hold()
      let command = message("careful")
      async let reply = host.receiver.receive(command)
      await wait { disk.saves == 1 }
      await settle()
      #expect(await sessions.typed.isEmpty)
      disk.release()
      #expect(await reply == .applied)
      await wait { await !sessions.typed.isEmpty }
      #expect(await sessions.typed == ["[graphcode] careful"])
    }
  }

  @Test
  func anAppliedIdIsAnsweredFromTheLedgerBeforeAnythingElse() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = message("done")
      #expect(await host.receiver.receive(command) == .applied)
      let closed = RelayReceiver(ledger: host.ledger) { _ in .notNow("the project is closed") }
      let gone = RelayReceiver(ledger: host.ledger) { _ in .never("the project was deleted") }
      #expect(await closed.receive(command) == .applied)
      #expect(await gone.receive(command) == .applied)
      _ = await host.store.handle(.deleteNode(target.id))
      #expect(await host.receiver.receive(command) == .applied)

      let new = message("new")
      #expect(await closed.receive(new) == .retryLater("the project is closed"))
      #expect(await gone.receive(new) == .refused("the project was deleted"))
      #expect(await !host.ledger.contains(new.id))
    }
  }

  @Test
  func aRefusedCommandSaysWhyAndLeavesNoTrace() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = relayed(.messageNode(UUID(), text: "lost", from: nil, followUp: false))
      guard case .refused(let reason) = await host.receiver.receive(command) else {
        Issue.record("a message to a loop that is not there was accepted")
        return
      }
      #expect(!reason.isEmpty)
      #expect(await !host.ledger.contains(command.id))
      #expect(await host.store.unrecordedRelays.isEmpty)
      #expect(await host.receiver.receive(message("next")) == .applied)
    }
  }

  @Test
  func aFailedSaveIsRetriedWithoutApplyingAgain() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = message("persistent")
      disk.fail(true)
      guard case .retryLater = await host.receiver.receive(command) else {
        Issue.record("acknowledged without a save")
        return
      }
      await settle()
      #expect(await sessions.typed.isEmpty)
      disk.fail(false)
      #expect(await host.receiver.receive(command) == .applied)
      await wait { await !sessions.typed.isEmpty }
      await settle()
      #expect(await sessions.typed == ["[graphcode] persistent"])
      #expect(await host.store.graph.mailroom.filter { $0.body.contains("persistent") }.count == 1)
    }
  }

  @Test
  func aSaveThatFinishesAfterTheLimitStillEndsInOneDelivery() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk, deadline: .milliseconds(100))
      let command = message("late")
      for _ in 0..<2 {
        disk.hold()
        guard case .retryLater = await host.receiver.receive(command) else {
          Issue.record("acknowledged before the save finished")
          return
        }
        disk.release()
        await wait { onDisk(directory)?.savedMail?.relayed.map(\.id) == [command.id] }
      }
      #expect(await sessions.typed.isEmpty)
      // Any save can miss the limit on a slow disk, so this sends again as a sender does.
      await wait { await host.receiver.receive(command) == .applied }
      #expect(await host.receiver.receive(command) == .applied)
      await wait { await !sessions.typed.isEmpty }
      await settle()
      #expect(await sessions.typed == ["[graphcode] late"])
    }
  }

  @Test
  func aLocalFollowUpWhoseSaveIsLateIsStillDeliveredOnce() async throws {
    try await onHost { directory, sessions, disk in
      await sessions.set(.busy)
      let host = try start(directory, sessions, disk, deadline: .milliseconds(100))
      disk.hold()
      let result = await host.store.handle(
        .messageNode(target.id, text: "late", from: nil, followUp: true))
      guard case .rejected(let message, _) = result else {
        Issue.record("the sender was not told")
        return
      }
      #expect(message.contains("may be lost"))
      disk.release()
      await wait { onDisk(directory)?.savedMail?.followUps.count == 1 }
      await sessions.set(.idle)
      await wait { await !sessions.typed.isEmpty }
      await wait { onDisk(directory)?.savedMail == nil }
      #expect(onDisk(directory)?.savedMail == nil)

      _ = try start(directory, sessions, Disk(directory))
      await settle()
      #expect(await sessions.typed == ["[graphcode] late"])
    }
  }

  @Test
  func aCommandAppliedBeforeACrashIsNotAppliedAfterIt() async throws {
    try await onHost { directory, sessions, disk in
      let command = message("survivor")
      let first = try start(directory, Sessions(), disk)
      #expect(await first.store.applyRelayed(command) == .applied)
      let saved = try #require(onDisk(directory)?.savedMail)
      #expect(saved.relayed.map(\.id) == [command.id])

      let second = try start(directory, sessions, Disk(directory))
      #expect(await second.receiver.receive(command) == .applied)
      await settle()
      #expect(await second.store.graph.mailroom.filter { $0.body.contains("survivor") }.count == 1)
      #expect(await sessions.typed == ["[graphcode] survivor"])
      #expect(await second.ledger.contains(command.id))
    }
  }

  @Test
  func aPostWhoseRoomFileWasNotWrittenIsPutBack() async throws {
    try await onHost { directory, sessions, disk in
      let post = MailroomPost(
        id: 7, at: Date(), authorID: nil, author: "mac", topic: nil, body: "from the graph file")
      var saved = graph
      saved.savedMail = SavedMail(relayed: [SavedMail.Relayed(id: UUID(), posts: [post])])
      #expect(ProjectPersistence(baseDirectory: directory).saveGraph(saved))
      let host = try start(directory, sessions, disk)
      #expect(await host.store.graph.mailroom.map(\.body) == ["from the graph file"])
      #expect(await host.store.unrecordedRelays.count == 1)
    }
  }

  @Test
  func messagesToOneLoopKeepTheirOrder() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      for number in 1...6 {
        #expect(await host.receiver.receive(message("\(number)")) == .applied)
      }
      await wait { await sessions.typed.count == 6 }
      #expect(await sessions.typed == (1...6).map { "[graphcode] \($0)" })
      await wait { await host.store.graph.savedMail == nil && onDisk(directory)?.savedMail == nil }
    }
  }

  @Test
  func aFollowUpForABusyLoopIsTypedWhenItGoesIdle() async throws {
    try await onHost { directory, sessions, disk in
      await sessions.set(.busy)
      let host = try start(directory, sessions, disk)
      #expect(await host.receiver.receive(message("later", followUp: true)) == .applied)
      await settle()
      #expect(await sessions.typed.isEmpty)
      #expect(onDisk(directory)?.savedMail?.followUps.map(\.text) == ["[graphcode] later"])
      await sessions.set(.idle)
      await wait { await !sessions.typed.isEmpty }
      #expect(await sessions.typed == ["[graphcode] later"])
    }
  }

  @Test
  func aMessageToALoopInsideACompositeIsTypedOnce() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let composite = try #require(
        await host.store.graph.nodes.first { $0.loopType == .composite }?.id)
      let command = relayed(
        .subGraphCommand(
          nodeID: composite,
          command: .messageNode(worker.id, text: "inside", from: nil, followUp: false)))
      for _ in 0..<2 { #expect(await host.receiver.receive(command) == .applied) }
      await wait { await !sessions.typed.isEmpty }
      await settle()
      #expect(await sessions.typed == ["[graphcode] inside"])
    }
  }

  @Test
  func aCreateThatIsSentTwiceMakesOneLoop() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      let command = relayed(
        .createNode(NodeDraft(title: "New", loopType: .turnBased, firstInstruction: "Work")))
      for _ in 0..<2 { #expect(await host.receiver.receive(command) == .applied) }
      #expect(await host.store.graph.nodes.filter { $0.title == "New" }.count == 1)
    }
  }

  @Test
  func withTheFlagOffNothingIsApplied() async throws {
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      await RemoteDaemons.$rampOverride.withValue(false) {
        guard case .retryLater = await host.receiver.receive(message("off")) else {
          Issue.record("applied with the flag off")
          return
        }
      }
      #expect(await host.store.graph.mailroom.isEmpty)
      #expect(disk.saves == 0)
    }
  }
}

extension RelayReceiverTests {
  /// What is on the disk when a daemon dies, for the next one. The Mailroom's file is `room`'s.
  private func afterDeath(_ graph: URL, room: URL) throws -> URL {
    let next = graph.appendingPathComponent("next-\(UUID().uuidString)", isDirectory: true)
    let files = FileManager.default
    try files.createDirectory(
      at: next.appendingPathComponent("projects"), withIntermediateDirectories: true)
    for (source, isRoom) in [(graph, false), (room, true)] {
      let projects = source.appendingPathComponent("projects")
      for name in try files.contentsOfDirectory(atPath: projects.path)
      where name.hasSuffix(".json")
        && name.hasSuffix(ProjectPersistence.roomFileSuffix) == isRoom
      {
        try files.copyItem(
          at: projects.appendingPathComponent(name),
          to: next.appendingPathComponent("projects").appendingPathComponent(name))
      }
    }
    let relay = graph.appendingPathComponent("relay")
    if files.fileExists(atPath: relay.path) {
      try files.copyItem(at: relay, to: next.appendingPathComponent("relay"))
    }
    return next
  }

  /// Both daemons die after they wrote the graph and before they wrote the Mailroom.
  @Test
  func anAcknowledgedPostOutlivesTwoDeaths() async throws {
    try await onHost { directory, sessions, disk in
      let first = try start(directory, sessions, disk)
      let earlier = relayed(.mailroomPost(text: "earlier", topic: nil, from: nil))
      #expect(await first.receiver.receive(earlier) == .applied)
      let before = try afterDeath(directory, room: directory)
      let post = relayed(.mailroomPost(text: "acknowledged", topic: nil, from: nil))
      #expect(await first.store.applyRelayed(post) == .applied)

      let secondDirectory = try afterDeath(directory, room: before)
      #expect(onDisk(secondDirectory)?.mailroom.map(\.body) == ["earlier"])
      let second = try start(secondDirectory, sessions, Disk(secondDirectory))
      #expect(await second.store.applyRelayed(post) == .applied)
      let atAnswer = try afterDeath(secondDirectory, room: secondDirectory)
      #expect(onDisk(atAnswer)?.mailroom.map(\.body) == ["earlier", "acknowledged"])
      try await second.ledger.record(post)
      await second.store.forgetRelayed([post.id])
      _ = await second.store.handle(.memoNode(target.id, text: "the next save", from: nil))
      await wait { onDisk(secondDirectory)?.savedMail == nil }
      #expect(onDisk(secondDirectory)?.savedMail == nil)

      let thirdDirectory = try afterDeath(secondDirectory, room: atAnswer)
      let third = try start(thirdDirectory, sessions, Disk(thirdDirectory))
      #expect(await third.receiver.receive(post) == .applied)
      #expect(await third.store.graph.mailroom.map(\.body) == ["earlier", "acknowledged"])
    }
  }

  /// The daemon before may have died before its files were flushed.
  @Test
  func whatWasReadFromAFileIsSavedAgainBeforeItIsAcknowledged() async throws {
    try await onHost { directory, sessions, disk in
      let post = relayed(.mailroomPost(text: "written", topic: nil, from: nil))
      let first = try start(directory, sessions, disk)
      #expect(await first.store.applyRelayed(post) == .applied)

      let next = try afterDeath(directory, room: directory)
      let nextDisk = Disk(next)
      nextDisk.fail(true)
      let second = try start(next, sessions, nextDisk)
      #expect(
        await second.store.applyRelayed(post)
          == .retryLater("the command could not be saved to disk"))
      nextDisk.fail(false)
      #expect(await second.store.applyRelayed(post) == .applied)
      #expect(await second.store.graph.mailroom.map(\.body) == ["written"])
    }
  }
}

extension RelayReceiverTests {
  @Test
  func aHandedOverProjectIsServedWithTheFlagOff() async throws {
    try await onHost { directory, sessions, disk in
      try await RemoteDaemons.$rampOverride.withValue(false) {
        try await RemoteDaemons.$servingOverride.withValue(true) {
          await sessions.set(.busy)
          let host = try start(directory, sessions, disk)
          #expect(await host.receiver.receive(message("later", followUp: true)) == .applied)
          #expect(onDisk(directory)?.savedMail?.followUps.map(\.text) == ["[graphcode] later"])
          await sessions.set(.idle)
          await wait { await !sessions.typed.isEmpty }
          #expect(await sessions.typed == ["[graphcode] later"])
        }
      }
    }
  }

  @Test
  func whatIsHandedOverIsServedWhateverTheFlagSays() throws {
    try RemoteDaemons.$rampOverride.withValue(false) {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("gc-serving-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      #expect(!RemoteDaemons.isServing(directory: directory))

      let list = DelegatedProjects(directory: directory)
      try list.add(macName: "ssh://me@build/srv/app")
      #expect(RemoteDaemons.isServing(directory: directory))
      try list.remove(macName: "ssh://me@build/srv/app")
      #expect(!RemoteDaemons.isServing(directory: directory))

      try Data("not a list".utf8).write(to: list.fileURL)
      #expect(RemoteDaemons.isServing(directory: directory))
      try FileManager.default.removeItem(at: list.fileURL)

      try Data().write(to: RemoteDaemons.hostMark(in: directory))
      #expect(RemoteDaemons.isServing(directory: directory))
    }
  }

  /// The room, and what was typed, after a loop watches the board and is then sent `commands`.
  private func outcome(
    relayed isRelayed: Bool, _ commands: [GraphCommand]
  ) async throws -> (room: [String], typed: [String]) {
    var result: (room: [String], typed: [String]) = ([], [])
    try await onHost { directory, sessions, disk in
      let host = try start(directory, sessions, disk)
      _ = await host.store.handle(.mailroomWatch(on: true, topic: nil, from: target.id))
      for command in commands {
        if isRelayed {
          #expect(await host.receiver.receive(relayed(command)) == .applied)
        } else {
          _ = await host.store.handle(command)
        }
        await settle()
      }
      result.room = await host.store.graph.mailroom.map {
        "\($0.id) \($0.author) \($0.kind) \($0.topic ?? "-") \($0.body)"
      }
      result.typed = await sessions.typed
    }
    return result
  }

  @Test
  func aRelayedCommandDoesWhatALocalOneDoes() async throws {
    let commands: [GraphCommand] = [
      .mailroomPost(text: "a notice", topic: "builds", from: UUID()),
      .messageNode(target.id, text: "a letter", from: nil, followUp: false),
      .messageNode(target.id, text: "a follow-up", from: nil, followUp: true),
    ]
    let local = try await outcome(relayed: false, commands)
    let relayed = try await outcome(relayed: true, commands)
    #expect(local.typed.count == 3)
    #expect(local.room.count == 3)
    #expect(relayed.typed == local.typed)
    #expect(relayed.room == local.room)
  }
}
