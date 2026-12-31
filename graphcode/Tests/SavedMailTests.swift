import Foundation
import IdentifiedCollections
import MailroomKit
import Testing

@testable import GraphcodeKit

private actor SavedMailWorld {
  private var presence: Presence = .busy
  private(set) var delivered: [String] = []

  func set(_ presence: Presence) { self.presence = presence }
  func read() -> PresenceReading { PresenceReading(presence: presence, confidence: .reported) }
  func deliver(_ text: String) -> Bool {
    delivered.append(text)
    return true
  }
}

/// Follow-ups that wait for a busy loop outlive the daemon that queued them.
@Suite
struct SavedMailTests {
  private let target = LoopNode(title: "Target", loopType: .turnBased, checkDescription: "?")
  private let worker = LoopNode(title: "Worker", loopType: .turnBased, checkDescription: "?")
  private let path = "/tmp/saved-mail"
  private let runs = DaemonRuns()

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

  private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-saved-mail-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
  }

  /// A store wired to disk as `ProjectRegistry` wires one. Dropping it and calling this
  /// again is a restart that flushes nothing.
  private func store(
    _ directory: URL, _ world: SavedMailWorld, late: LateSave? = nil
  ) -> GraphStore {
    let persistence = ProjectPersistence(baseDirectory: directory)
    let run = runs.next()
    let writer = GraphWriter(persistence: persistence) { graph, durably in
      late?.waitIfHeld()
      defer { late?.isDone() }
      return run.write { persistence.saveGraph(graph, durably: durably) }
    }
    return GraphStore(
      graph: persistence.loadGraph(path: path) ?? graph,
      onGraphChanged: { writer.save($0) },
      onSaveDurably: { writer.saveDurably($0, completion: $1) },
      onDeliverMessage: { _, text, _ in MessageDelivery(await world.deliver(text)) },
      onReadPresence: { _, _ in await world.read() },
      onMailroomEnabled: { true },
      followUpPollInterval: .milliseconds(30))
  }

  private func onDisk(_ directory: URL) -> LoopGraph? {
    ProjectPersistence(baseDirectory: directory).loadGraph(path: path)
  }

  private func bytes(_ directory: URL) throws -> [String: Data] {
    let projects = directory.appendingPathComponent("projects")
    return try FileManager.default.contentsOfDirectory(atPath: projects.path).reduce(into: [:]) {
      $0[$1] = try Data(contentsOf: projects.appendingPathComponent($1))
    }
  }

  private func wait(_ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline, await !condition() {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test
  func queuedFollowUpsAreOnDiskWhenTheSendReturnsAndAreTypedOnceAfterARestart() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withDirectory { directory in
        var first: GraphStore? = store(directory, SavedMailWorld())
        for text in ["one", "two", "three"] {
          let to = text == "two" ? worker.id : target.id
          _ = await first?.handle(.messageNode(to, text: text, from: nil, followUp: true))
          #expect(onDisk(directory)?.savedMail?.followUps.last?.text == "[graphcode] \(text)")
        }
        first = nil

        let world = SavedMailWorld()
        await world.set(.idle)
        let second = store(directory, world)
        await wait { await world.delivered.count == 3 }
        #expect(
          await world.delivered == ["[graphcode] one", "[graphcode] two", "[graphcode] three"])
        await wait { onDisk(directory)?.savedMail == nil }
        #expect(onDisk(directory)?.savedMail == nil)
        #expect(await second.graph.savedMail == nil)

        let third = store(directory, world)
        await third.handle(.memoNode(target.id, text: "tick", from: nil))
        #expect(await world.delivered.count == 3)
      }
    }
  }

  @Test
  func eachTypedMessageIsOffTheDiskBeforeTheNextIsTyped() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withDirectory { directory in
        let late = LateSave()
        let queueing = store(directory, SavedMailWorld(), late: late)
        for text in ["one", "two"] {
          await queueing.handle(.messageNode(target.id, text: text, from: nil, followUp: true))
        }
        late.hold()
        await queueing.handle(.memoNode(target.id, text: "late", from: nil))
        await wait { late.isWaiting }
        #expect(late.isWaiting)

        let seen = LockedStrings()
        let persistence = ProjectPersistence(baseDirectory: directory)
        let run = runs.next()
        let writer = GraphWriter(persistence: persistence) { graph, durably in
          defer { if graph.savedMail?.followUps.count == 1 { late.letGoAndWait() } }
          return run.write { persistence.saveGraph(graph, durably: durably) }
        }
        let loaded = try #require(persistence.loadGraph(path: path))
        let store = GraphStore(
          graph: loaded,
          onSaveDurably: { writer.saveDurably($0, completion: $1) },
          onDeliverMessage: { _, _, _ in
            let waiting = persistence.loadGraph(path: "/tmp/saved-mail")?.savedMail?.followUps
            seen.append((waiting ?? []).map(\.text).joined(separator: ","))
            return true
          },
          onReadPresence: { _, _ in PresenceReading(presence: .idle, confidence: .reported) })
        await store.handle(.memoNode(target.id, text: "tick", from: nil))
        await wait { seen.values.count == 2 }
        #expect(seen.values == ["[graphcode] one,[graphcode] two", "[graphcode] two"])
      }
    }
  }

  @Test
  func aFollowUpThatCannotBeSavedSaysSoAndIsStillDelivered() async {
    await RemoteDaemons.$rampOverride.withValue(true) {
      let world = SavedMailWorld()
      let store = GraphStore(
        graph: graph,
        onSaveDurably: { _, completion in completion(false) },
        onDeliverMessage: { _, text, _ in MessageDelivery(await world.deliver(text)) },
        onReadPresence: { _, _ in await world.read() },
        followUpPollInterval: .milliseconds(30))
      let result = await store.handle(
        .messageNode(target.id, text: "x", from: nil, followUp: true))
      guard case .rejected(let message, _) = result else {
        Issue.record("a follow-up that is not on disk was acknowledged")
        return
      }
      #expect(message.hasPrefix("queued, but not saved to disk"))
      if case .rejected(let message, _) = await store.handle(
        .memoNode(target.id, text: "other commands are unaffected", from: nil))
      {
        Issue.record("\(message)")
      }
      await world.set(.idle)
      await wait { await !world.delivered.isEmpty }
      #expect(await world.delivered == ["[graphcode] x"])
    }
  }

  // MARK: - Flag off

  @Test
  func withTheFlagOffOnlyWhatWaitsIsAddedToTheFile() async throws {
    let world = SavedMailWorld()
    let (saved, durable) = (LockedGraphs(), LockedGraphs())
    try await RemoteDaemons.$rampOverride.withValue(false) {
      let store = GraphStore(
        graph: graph, onGraphChanged: { saved.append($0) },
        onSaveDurably: { graph, done in
          durable.append(graph)
          saved.append(graph)
          done(true)
        },
        onDeliverMessage: { _, text, _ in MessageDelivery(await world.deliver(text)) },
        onReadPresence: { _, _ in await world.read() },
        followUpPollInterval: .milliseconds(30))
      func written() throws -> String {
        String(decoding: try JSONEncoder().encode(try #require(saved.values.last)), as: UTF8.self)
      }

      await store.handle(.renameNode(target.id, title: "Renamed"))
      #expect(durable.values.isEmpty)
      let before = try written()
      #expect(!before.contains("savedMail"))

      await store.handle(.messageNode(target.id, text: "x", from: nil, followUp: true))
      #expect(saved.values.last?.savedMail?.followUps.map(\.text) == ["[graphcode] x"])

      await world.set(.idle)
      await wait { saved.values.last?.savedMail == nil }
      #expect(await world.delivered == ["[graphcode] x"])
      let after = try written()
      #expect(!after.contains("savedMail"))
    }
  }

  @Test
  func mailAlreadyInTheFileIsKeptAndDeliveredWithTheFlagOff() async throws {
    try await withDirectory { directory in
      let world = SavedMailWorld()
      await RemoteDaemons.$rampOverride.withValue(true) {
        _ = await store(directory, SavedMailWorld()).handle(
          .messageNode(target.id, text: "kept", from: nil, followUp: true))
      }
      await RemoteDaemons.$rampOverride.withValue(false) {
        let store = store(directory, world)
        await store.handle(.memoNode(target.id, text: "still busy", from: nil))
        await wait { onDisk(directory)?.savedMail?.followUps.count == 1 }
        #expect(onDisk(directory)?.savedMail?.followUps.map(\.text) == ["[graphcode] kept"])
        await world.set(.idle)
        await store.handle(.memoNode(target.id, text: "idle", from: nil))
        #expect(await world.delivered == ["[graphcode] kept"])
        await wait { onDisk(directory)?.savedMail == nil }
        #expect(onDisk(directory)?.savedMail == nil)
      }
    }
  }

  // MARK: - Durable saves

  @Test
  func aDurableSaveIsNotOvertakenByAnOlderOne() async throws {
    try await withDirectory { directory in
      let writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory))
      for round in 0..<50 {
        var older = graph
        older.nodes[id: target.id]?.title = "older \(round)"
        var newer = graph
        newer.nodes[id: target.id]?.title = "newer \(round)"
        writer.save(older)
        let saved = await withCheckedContinuation { continuation in
          writer.saveDurably(newer) { continuation.resume(returning: $0) }
        }
        #expect(saved)
        #expect(onDisk(directory)?.nodes[id: target.id]?.title == "newer \(round)")
      }
    }
  }

  @Test
  func aDurableSaveReportsFailure() async throws {
    try await withDirectory { directory in
      let writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory))
      let projects = directory.appendingPathComponent("projects")
      try FileManager.default.removeItem(at: projects)
      try Data().write(to: projects)
      let saved = await withCheckedContinuation { continuation in
        writer.saveDurably(graph) { continuation.resume(returning: $0) }
      }
      #expect(!saved)
    }
  }

  @Test
  func aDurableSaveWritesTheSameBytesAsAnOrdinaryOne() async throws {
    try await withDirectory { directory in
      var posted = graph
      posted.mailroom = [
        MailroomPost(id: 1, at: Date(), authorID: nil, author: "a human", topic: nil, body: "x")
      ]
      let ordinary = directory.appendingPathComponent("a")
      let durable = directory.appendingPathComponent("b")
      #expect(ProjectPersistence(baseDirectory: ordinary).saveGraph(posted))
      #expect(ProjectPersistence(baseDirectory: durable).saveGraph(posted, durably: true))
      let names = (try bytes(ordinary).keys.sorted(), try bytes(durable).keys.sorted())
      #expect(names.0 == names.1)
      #expect(
        ProjectPersistence(baseDirectory: ordinary).loadGraph(path: path)
          == ProjectPersistence(baseDirectory: durable).loadGraph(path: path))
    }
  }

  // MARK: - Never on the wire

  @Test
  func snapshotsAndExportsLeaveTheMailOut() throws {
    var carrying = graph
    carrying.savedMail = SavedMail(followUps: [
      SavedMail.FollowUp(
        id: UUID(), nodeID: target.id, text: "secret", watchedPostID: nil, recorded: false,
        resumesIfAbsent: false)
    ])
    #expect(carrying.wireSnapshot(revision: 1).savedMail == nil)
    let decoded = try JSONDecoder().decode(
      LoopGraph.self, from: JSONEncoder().encode(carrying))
    #expect(decoded.savedMail == carrying.savedMail)

    let bundle = ProjectPersistence(baseDirectory: FileManager.default.temporaryDirectory)
      .createExportBundle(
        for: [target.id], from: carrying, projectPath: path, includeMemory: false)
    #expect(try #require(bundle).graphSnapshot.savedMail == nil)
  }

  @Test
  func anUnreadableMailFieldDoesNotCostTheGraph() throws {
    var object = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(graph)) as? [String: Any])
    object["savedMail"] = ["followUps": "from a later version"]
    let decoded = try JSONDecoder().decode(
      LoopGraph.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded.nodes.count == 2)
    #expect(decoded.savedMail == nil)
  }

  @Test
  func theFileIsKeptWhenItsMailCannotBeRead() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-unreadable-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    #expect(persistence.saveGraph(graph))
    let projects = directory.appendingPathComponent("projects")
    let name = try #require(try bytes(directory).keys.first { $0.hasSuffix(".json") })
    let file = projects.appendingPathComponent(name)
    var object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    object["savedMail"] = ["followUps": "from a later version"]
    let unreadable = try JSONSerialization.data(withJSONObject: object)
    try unreadable.write(to: file)

    for _ in 0..<2 {
      let loaded = try #require(persistence.loadGraph(path: path))
      #expect(loaded.nodes.count == 2)
    }
    let copies = try bytes(directory).filter { $0.key.contains(".damaged-") }
    #expect(copies.map(\.value) == [unreadable])
    #expect(persistence.saveGraph(graph))
    #expect(try bytes(directory).filter { $0.key.contains(".damaged-") }.count == 1)
    persistence.deleteGraph(path: path)
    #expect(try bytes(directory).isEmpty)
  }

  @Test
  func readableMailIsNotCopied() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-readable-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    var carrying = graph
    carrying.nodes[id: target.id]?.title = #"says "savedMail" in its title"#
    let persistence = ProjectPersistence(baseDirectory: directory)
    #expect(persistence.saveGraph(carrying))
    #expect(persistence.loadGraph(path: path)?.nodes.count == 2)
    #expect(try bytes(directory).keys.allSatisfy { !$0.contains(".damaged-") })
  }

  @Test
  func mailWrittenBeforeRelayedCommandsExistedStillReads() throws {
    let mail = try JSONDecoder().decode(SavedMail.self, from: Data(#"{"followUps":[]}"#.utf8))
    #expect(mail.isEmpty)
  }

  @Test
  func anImportNeitherBringsMailNorDisturbsWhatIsWaiting() async throws {
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withDirectory { directory in
        let world = SavedMailWorld()
        let store = store(directory, world)
        await store.handle(.messageNode(target.id, text: "mine", from: nil, followUp: true))
        var foreign = LoopGraph(
          project: ProjectRef(path: "/other", name: "o"),
          nodes: [LoopNode(title: "Imported", loopType: .turnBased, checkDescription: "?")])
        foreign.savedMail = SavedMail(followUps: [
          SavedMail.FollowUp(
            id: UUID(), nodeID: target.id, text: "foreign", watchedPostID: nil, recorded: false,
            resumesIfAbsent: false)
        ])
        await store.handle(.importNodes(GraphImportRequest(snapshot: foreign)))
        #expect(await store.graph.nodes.count == 3)
        #expect(await store.graph.savedMail == nil)
        await world.set(.idle)
        await wait { await !world.delivered.isEmpty }
        #expect(await world.delivered == ["[graphcode] mine"])
      }
    }
  }
}

extension SavedMailTests {
  /// A Mac that was off for a weekend, or a loop that waited days for its person.
  @Test(arguments: [true, false])
  func aFollowUpOlderThanADaySaysSoWhenItIsTyped(isServing: Bool) async throws {
    try await withDirectory { directory in
      try await RemoteDaemons.$rampOverride.withValue(isServing) {
        let hours: [Double?] = [73, 25, 23, nil]
        var old = graph
        old.savedMail = SavedMail(
          followUps: hours.map { age in
            SavedMail.FollowUp(
              id: UUID(), nodeID: target.id, text: "[graphcode] Peer: after \(age ?? 0)",
              watchedPostID: nil, recorded: true, resumesIfAbsent: false,
              sentAt: age.map { Date(timeIntervalSinceNow: -$0 * 3600) })
          })
        #expect(ProjectPersistence(baseDirectory: directory).saveGraph(old))
        let texts = old.savedMail?.followUps.map(\.text)

        for title in ["once", "twice"] {
          await store(directory, SavedMailWorld()).handle(.renameNode(target.id, title: title))
          await wait { onDisk(directory)?.nodes[id: target.id]?.title == title }
          #expect(onDisk(directory)?.savedMail?.followUps.map(\.text) == texts)
        }
        let world = SavedMailWorld()
        await world.set(.idle)
        let last = store(directory, world)
        await wait { await world.delivered.count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        let typed = await world.delivered
        #expect(
          typed == [
            "[graphcode] (sent 3 days ago) Peer: after 73.0",
            "[graphcode] (sent 1 day ago) Peer: after 25.0",
            "[graphcode] Peer: after 23.0", "[graphcode] Peer: after 0.0",
          ])
        #expect(await last.graph.nodes.count == graph.nodes.count)
        await wait { onDisk(directory)?.savedMail == nil }
        #expect(onDisk(directory)?.savedMail == nil)
      }
    }
  }

  /// What was typed must leave the file even when the save that takes it out fails.
  @Test(arguments: [false, true])
  func aTypedFollowUpWhoseSaveFailedIsNotTypedAfterARestart(stops: Bool) async throws {
    try await withDirectory { directory in
      try await RemoteDaemons.$rampOverride.withValue(true) {
        let persistence = ProjectPersistence(baseDirectory: directory)
        let (world, disk) = (SavedMailWorld(), HeldDisk())
        let pause: Duration = stops ? .seconds(3600) : .milliseconds(50)
        let writer = GraphWriter(persistence: persistence, pauses: pause...pause) {
          disk.write($1) && persistence.saveGraph($0, durably: $1)
        }
        let store = GraphStore(
          graph: graph, onGraphChanged: { writer.save($0) },
          onSaveDurably: { writer.saveDurably($0, completion: $1) },
          onDeliverMessage: { _, text, _ in MessageDelivery(await world.deliver(text)) },
          onReadPresence: { _, _ in await world.read() },
          onMailroomEnabled: { true }, followUpPollInterval: .milliseconds(30))
        await store.handle(.messageNode(target.id, text: "one", from: nil, followUp: true))
        await wait { onDisk(directory)?.savedMail?.followUps.count == 1 }
        disk.fail()
        await world.set(.idle)
        await wait { await !world.delivered.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(onDisk(directory)?.savedMail != nil, "the save did not fail")

        disk.fail(false)
        if stops { writer.flush() } else { await wait { onDisk(directory)?.savedMail == nil } }

        let next = self.store(directory, world)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await world.delivered == ["[graphcode] one"])
        #expect(await next.graph.nodes.count == 2)
      }
    }
  }
}

/// Posts, which are answered once they are in the file.
extension SavedMailTests {
  private func posting(
    _ directory: URL, _ disk: HeldDisk, deadline: Duration = .seconds(5),
    finishedWatcher: (alive: @Sendable () async -> Void, hears: @Sendable (String) -> Void)? = nil
  ) -> GraphStore {
    let persistence = ProjectPersistence(baseDirectory: directory)
    let writer = GraphWriter(persistence: persistence) { graph, durably in
      disk.write(durably) && persistence.saveGraph(graph, durably: durably)
    }
    var watched = graph
    if finishedWatcher != nil {
      watched.nodes[id: target.id]?.mailroomWatch = MailroomWatch()
      watched.nodes[id: target.id]?.state = .succeeded
    }
    return GraphStore(
      graph: watched, onGraphChanged: { writer.save($0) },
      onSave: { writer.save($0, completion: $1) },
      onSaveDurably: { writer.saveDurably($0, completion: $1) },
      onDeliverMessage: { _, text, _ in
        finishedWatcher?.hears(text)
        return .typed
      },
      onReadPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) },
      onSessionAlive: { _, _ in
        await finishedWatcher?.alive()
        return true
      },
      onReadStrictReason: { _ in "asks" },
      onMailroomEnabled: { true }, mailSaveDeadline: deadline)
  }

  private func post(_ text: String) -> GraphCommand {
    .mailroomPost(text: text, topic: nil, from: nil)
  }

  @Test(arguments: [false, true])
  func aPostIsAnsweredOnceItIsInTheFile(flag: Bool) async throws {
    try await withDirectory { directory in
      try await RemoteDaemons.$rampOverride.withValue(flag) {
        let disk = HeldDisk()
        let store = posting(directory, disk)
        let (author, other) = (PostReader(), PostReader())
        await store.addConnection(id: author.id, connection: author)
        await store.addConnection(id: other.id, connection: other)
        disk.hold()
        async let posted = store.handle(post("kept"), from: author.id)
        await wait { await !store.graph.mailroom.isEmpty }
        async let renamed = store.handle(
          .memoNode(target.id, text: "another command", from: nil), from: other.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await author.latestPost == 0)
        #expect(await other.latestPost == 0)
        #expect(onDisk(directory) == nil)

        disk.release()
        _ = await (posted, renamed)
        #expect(await author.latestPost == 1)
        #expect(onDisk(directory)?.mailroom.map(\.body) == ["kept"])
        #expect(!disk.flushed)
      }
    }
  }

  @Test(arguments: [false, true])
  func otherNewsDoesNotShowAPostBeforeItIsInTheFile(isPresence: Bool) async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      let store = posting(directory, disk)
      let author = PostReader()
      await store.addConnection(id: author.id, connection: author)
      disk.hold()
      async let posted = store.handle(post("kept"), from: author.id)
      await wait { await !store.graph.mailroom.isEmpty }
      async let news: Void =
        isPresence ? store.pollPresence() : store.recheckStrictReasons()
      try await Task.sleep(for: .milliseconds(300))
      #expect(await author.latestPost == 0)
      disk.release()
      _ = await (posted, news)
      #expect(await author.latestPost == 1)
    }
  }

  @Test
  func aPostThatCannotBeSavedSaysSo() async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      disk.fail()
      guard case .rejected(let message, _) = await posting(directory, disk).handle(post("x"))
      else {
        Issue.record("a post that is not in the file was acknowledged")
        return
      }
      #expect(message.hasPrefix("posted, but not saved to disk"))
    }
  }

  @Test
  func anotherCommandDoesNotTakeAFailedSaveFromTheAuthor() async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      disk.fail()
      let (begun, begin) = AsyncStream<Void>.makeStream()
      let look = HeldDisk()
      look.hold()
      let store = posting(
        directory, disk,
        finishedWatcher: (
          alive: {
            begin.yield()
            await wait { !look.isHeld }
          }, hears: { _ in }
        ))
      async let posted = store.handle(post("x"))
      _ = await withDeadline(.seconds(5)) { await begun.first { _ in true } }
      async let other = store.handle(.memoNode(worker.id, text: "beside it", from: nil))
      try await Task.sleep(for: .milliseconds(200))
      look.release()
      let (result, _) = await (posted, other)
      guard case .rejected(let message, _) = result else {
        Issue.record("a post that is not in the file was acknowledged")
        return
      }
      #expect(message.hasPrefix("posted, but not saved to disk"))
    }
  }

  @Test
  func aWatcherHearsOfAPostOnceItIsInTheFile() async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      let heard = LockedStrings()
      let store = posting(
        directory, disk, finishedWatcher: (alive: {}, hears: { heard.append($0) }))
      disk.hold()
      async let posted = store.handle(post("kept"))
      await wait { await !store.graph.mailroom.isEmpty }
      try await Task.sleep(for: .milliseconds(300))
      #expect(heard.values.isEmpty)
      disk.release()
      _ = await posted
      await wait { !heard.values.isEmpty }
      #expect(heard.values.count == 1)
      #expect(heard.values.first?.contains("kept") == true)
    }
  }

  @Test
  func aDiskThatHangsHoldsAPostOnlyForTheDeadline() async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      disk.hold()
      defer { disk.release() }
      let store = posting(directory, disk, deadline: .milliseconds(100))
      let result = await withDeadline(.seconds(10)) { await store.handle(post("x")) }
      guard case .rejected(let message, _) = result else {
        Issue.record("no refusal: \(String(describing: result))")
        return
      }
      #expect(message.hasPrefix("posted, but not saved to disk"))
    }
  }

  @Test
  func anOrdinarySaveJoinedToADurableOneIsFlushed() async throws {
    try await withDirectory { directory in
      let disk = HeldDisk()
      disk.hold()
      let writer = GraphWriter(persistence: ProjectPersistence(baseDirectory: directory)) {
        disk.write($1)
      }
      writer.save(LoopGraph(project: ProjectRef(path: "/first", name: "f")))
      await wait { disk.isWaiting }
      writer.saveDurably(graph) { _ in }
      writer.save(graph) { _ in }
      disk.release()
      writer.flush()
      #expect(disk.flushed)
    }
  }
}

private actor PostReader: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)
  private(set) var latestPost = 0

  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {
    guard case .graphChanged(let graph) = try JSONDecoder().decode(DaemonEvent.self, from: data)
    else { return }
    latestPost = max(latestPost, graph.boardDigest.latestID)
  }
  func close() async throws {}
}

/// A disk whose writes can be held back, or made to fail.
private final class HeldDisk: @unchecked Sendable {
  private let condition = NSCondition()
  private var isHolding = false
  private var isFailing = false
  private var waiting = false
  private var sawFlush = false

  var flushed: Bool { condition.withLock { sawFlush } }
  var isWaiting: Bool { condition.withLock { waiting } }
  var isHeld: Bool { condition.withLock { isHolding } }
  func hold() { condition.withLock { isHolding = true } }
  func fail(_ fails: Bool = true) { condition.withLock { isFailing = fails } }
  func release() {
    condition.withLock {
      isHolding = false
      condition.broadcast()
    }
  }

  func write(_ durably: Bool) -> Bool {
    condition.withLock {
      waiting = true
      while isHolding { condition.wait() }
      waiting = false
      sawFlush = sawFlush || durably
      return !isFailing
    }
  }
}

/// The daemons that have the files one after another. `DaemonInstanceLock` lets the next one in
/// only when the last has ended, so nothing of the last is written from then on.
private final class DaemonRuns: @unchecked Sendable {
  struct Run: Sendable {
    let runs: DaemonRuns
    let number: Int
    func write(_ save: () -> Bool) -> Bool {
      runs.lock.withLock { number == runs.latest ? save() : true }
    }
  }
  private let lock = NSLock()
  private var latest = 0
  func next() -> Run {
    lock.withLock {
      latest += 1
      return Run(runs: self, number: latest)
    }
  }
}

/// A save that is on its way when the next daemon starts.
private final class LateSave: @unchecked Sendable {
  private let condition = NSCondition()
  private var isHeld = false
  private var waiting = false
  var isWaiting: Bool { condition.withLock { waiting } }
  func hold() { condition.withLock { isHeld = true } }
  func waitIfHeld() {
    condition.withLock {
      waiting = isHeld
      while isHeld { condition.wait() }
    }
  }
  func isDone() {
    condition.withLock {
      waiting = false
      condition.broadcast()
    }
  }
  func letGoAndWait() {
    condition.withLock {
      isHeld = false
      condition.broadcast()
      while waiting { condition.wait() }
    }
  }
}

private final class LockedStrings: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var values: [String] { lock.withLock { stored } }
  func append(_ value: String) { lock.withLock { stored.append(value) } }
}

private final class LockedGraphs: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [LoopGraph] = []
  var values: [LoopGraph] { lock.withLock { stored } }
  func append(_ value: LoopGraph) { lock.withLock { stored.append(value) } }
}
