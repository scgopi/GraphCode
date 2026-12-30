import ConcurrencyExtras
import Foundation
import IdentifiedCollections
import MailroomKit
import Testing

@testable import GraphcodeKit

/// Phase 4 (docs/07-roadmap.md#phase-4--projects): each project's graph is now
/// persisted under Application Support, keyed by folder path. Exercised against a
/// throwaway temp directory per test, never the app's real Application Support folder.
@Suite
struct ProjectPersistenceTests {
  private func makePersistence() -> ProjectPersistence {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    return ProjectPersistence(baseDirectory: directory)
  }

  @Test
  func savingAndLoadingAGraphRoundTrips() {
    let persistence = makePersistence()
    let project = ProjectRef(path: "/tmp/my-project", name: "my-project")
    let node = LoopNode(title: "Research", checkDescription: "Sound?")
    let graph = LoopGraph(project: project, nodes: [node])

    #expect(persistence.loadGraph(path: project.path) == nil)

    persistence.saveGraph(graph)
    let loaded = persistence.loadGraph(path: project.path)
    #expect(loaded?.nodes.count == 1)
    #expect(loaded?.project.path == project.path)
  }

  @Test
  func openProjectsAreTrackedSeparatelyFromRecents() {
    // The two lists answer different questions — "what was the sidebar showing" versus
    // "what has ever been opened" — which is what lets Close and Remove differ.
    let persistence = makePersistence()
    persistence.recordOpened(ProjectRef(path: "/tmp/a", name: "a"))
    persistence.recordOpened(ProjectRef(path: "/tmp/b", name: "b"))
    persistence.saveOpenProjects(["/tmp/a", "/tmp/b"])

    persistence.saveOpenProjects(["/tmp/a"])

    #expect(persistence.loadOpenProjects() == ["/tmp/a"])
    #expect(persistence.loadRecentProjects().count == 2)
  }

  @Test
  func forgettingAProjectLeavesItsGraphOnDisk() {
    let persistence = makePersistence()
    persistence.recordOpened(ProjectRef(path: "/tmp/a", name: "a"))
    persistence.saveGraph(
      LoopGraph(
        project: ProjectRef(path: "/tmp/a", name: "a"),
        nodes: [LoopNode(title: "Research", checkDescription: "Sound?")]))

    persistence.forgetProject(path: "/tmp/a")
    #expect(persistence.loadRecentProjects().isEmpty)
    #expect(persistence.loadGraph(path: "/tmp/a")?.nodes.count == 1)

    persistence.deleteGraph(path: "/tmp/a")
    #expect(persistence.loadGraph(path: "/tmp/a") == nil)
  }

  @Test
  func recordingAnOpenedProjectDeduplicatesByPath() {
    let persistence = makePersistence()
    let project = ProjectRef(path: "/tmp/my-project", name: "my-project", lastOpenedAt: Date())

    persistence.recordOpened(project)
    persistence.recordOpened(
      ProjectRef(
        path: project.path, name: project.name, lastOpenedAt: Date().addingTimeInterval(10)))

    #expect(persistence.loadRecentProjects().count == 1)
  }

  @Test
  func stalePresenceIsStrippedOnLoad() {
    let persistence = makePersistence()
    let project = ProjectRef(path: "/tmp/presence-test", name: "presence-test")
    var node = LoopNode(
      title: "Worker",
      loopType: .goalBased,
      goal: GoalSpec(summary: "ship it"),
      presence: PresenceReading(presence: .busy, confidence: .reported),
      state: .running)
    node.activity = "editing Foo.swift"
    let graph = LoopGraph(project: project, nodes: [node])

    persistence.saveGraph(graph)
    let loaded = persistence.loadGraph(path: project.path)

    #expect(loaded?.nodes.first?.presence == nil)
    #expect(loaded?.nodes.first?.activity == nil)
    #expect(loaded?.nodes.first?.state == .running)
  }

  @Test
  func recentProjectsAreSortedMostRecentlyOpenedFirst() {
    let persistence = makePersistence()
    let older = ProjectRef(path: "/tmp/older", name: "older", lastOpenedAt: Date())
    let newer = ProjectRef(
      path: "/tmp/newer", name: "newer", lastOpenedAt: Date().addingTimeInterval(60))

    persistence.recordOpened(older)
    persistence.recordOpened(newer)

    let recents = persistence.loadRecentProjects()
    #expect(recents.map(\.path) == [newer.path, older.path])
    #expect(recents.map(\.path) == [newer.path, older.path])
  }
  @Test
  func loadingALegacyPathDerivedGraphMigratesItToTheSafeKey() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    let persistence = ProjectPersistence(baseDirectory: directory)
    let project = ProjectRef(path: "/tmp/legacy-project", name: "legacy-project")
    let graph = LoopGraph(project: project, nodes: [LoopNode(title: "Legacy")])
    let legacyURL =
      directory
      .appendingPathComponent("projects", isDirectory: true)
      .appendingPathComponent("_tmp_legacy-project.json")
    try JSONEncoder().encode(graph).write(to: legacyURL)

    #expect(persistence.loadGraph(path: project.path)?.nodes.first?.title == "Legacy")
    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

    let files = try FileManager.default.contentsOfDirectory(
      at: directory.appendingPathComponent("projects", isDirectory: true),
      includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    #expect(files.first?.lastPathComponent.hasPrefix("v1-") == true)
  }

  @Test
  func deletingAGraphAlsoRemovesItsLegacyPathDerivedFile() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    let persistence = ProjectPersistence(baseDirectory: directory)
    let path = "/tmp/legacy-delete"
    let legacyURL =
      directory
      .appendingPathComponent("projects", isDirectory: true)
      .appendingPathComponent("_tmp_legacy-delete.json")
    let graph = LoopGraph(project: ProjectRef(path: path, name: "legacy-delete"))
    try JSONEncoder().encode(graph).write(to: legacyURL)

    persistence.deleteGraph(path: path)

    #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
    #expect(persistence.loadGraph(path: path) == nil)
  }
}

/// Issue #307: the room lives in its own file beside the graph, rewritten only when it
/// changed, and the graph file — rewritten on every change — no longer carries a post.
@Suite
struct MailroomPersistenceTests {
  private func makeDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("graphcode-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func post(_ id: Int, _ body: String) -> MailroomPost {
    MailroomPost(
      id: id, at: Date(timeIntervalSince1970: TimeInterval(id)), authorID: nil,
      author: "a human", topic: nil, body: body)
  }

  private func persistedFiles(in directory: URL) throws -> (graph: URL, room: URL) {
    let projects = directory.appendingPathComponent("projects", isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(
      at: projects, includingPropertiesForKeys: nil)
    let graph = try #require(
      files.first { url in
        guard let data = try? Data(contentsOf: url) else { return false }
        return (try? JSONDecoder().decode(LoopGraph.self, from: data)) != nil
      })
    let room = try #require(
      files.first { ProjectPersistence.isSidecarFileName($0.lastPathComponent) })
    return (graph, room)
  }

  @Test
  func theRoomIsSavedBesideTheGraphAndNeverInsideIt() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let path = "/tmp/room-\(UUID().uuidString.prefix(6))"
    var graph = LoopGraph(project: ProjectRef(path: path, name: "room"))
    graph.nodes.append(LoopNode(title: "Loop", loopType: .turnBased, firstInstruction: "Work"))
    graph.mailroom = [post(1, "SECRET-NONCE-A"), post(2, "SECRET-NONCE-B")]

    persistence.saveGraph(graph)
    let (graphFile, roomFile) = try persistedFiles(in: directory)
    let graphText = try String(contentsOf: graphFile, encoding: .utf8)
    #expect(!graphText.contains("SECRET-NONCE"))
    #expect(!graphText.contains("\"mailroom\""))
    #expect(try String(contentsOf: roomFile, encoding: .utf8).contains("SECRET-NONCE-B"))

    let loaded = try #require(persistence.loadGraph(path: path))
    #expect(loaded.mailroom == graph.mailroom)
    #expect(loaded.nodes.map(\.title) == ["Loop"])

    // A change that leaves the room alone rewrites the graph file only.
    let roomStamp =
      try FileManager.default.attributesOfItem(atPath: roomFile.path)[
        .modificationDate] as? Date
    graph.nodes[0].title = "Renamed"
    Thread.sleep(forTimeInterval: 0.02)
    persistence.saveGraph(graph)
    let roomStampAfter =
      try FileManager.default.attributesOfItem(atPath: roomFile.path)[
        .modificationDate] as? Date
    #expect(roomStamp == roomStampAfter)
    #expect(try #require(persistence.loadGraph(path: path)).nodes[0].title == "Renamed")

    persistence.deleteGraph(path: path)
    #expect(!FileManager.default.fileExists(atPath: graphFile.path))
    #expect(!FileManager.default.fileExists(atPath: roomFile.path))
  }

  /// A graph file saved before the split carries its posts inline, and loads as it did.
  @Test
  func aGraphSavedWithTheRoomInlineStillLoadsIt() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let path = "/tmp/legacy-\(UUID().uuidString.prefix(6))"
    var graph = LoopGraph(project: ProjectRef(path: path, name: "legacy"))
    graph.mailroom = [post(1, "from before the split")]
    let name = path.replacingOccurrences(of: "/", with: "_")
    try JSONEncoder().encode(graph).write(
      to: directory.appendingPathComponent("projects/\(name).json"))

    #expect(try #require(persistence.loadGraph(path: path)).mailroom == graph.mailroom)
  }

  /// A reader sees the newest snapshot whether or not it has reached the disk yet —
  /// what keeps a delete of a closed project from missing loops still queued.
  @Test
  func aLoadReturnsTheQueuedSnapshotBeforeTheDiskHasIt() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let writer = GraphWriter(persistence: persistence)
    let path = "/tmp/queued-\(UUID().uuidString.prefix(6))"
    var graph = LoopGraph(project: ProjectRef(path: path, name: "queued"))
    graph.nodes.append(LoopNode(title: "One", loopType: .turnBased, firstInstruction: "Work"))
    writer.save(graph)
    writer.flush()
    graph.nodes.append(LoopNode(title: "Two", loopType: .turnBased, firstInstruction: "Work"))
    graph.nodes.append(LoopNode(title: "Three", loopType: .turnBased, firstInstruction: "Work"))
    // Queued but, as far as this test can force it, not yet written: the writer's own
    // answer must already be the three-loop graph either way.
    writer.save(graph)
    #expect(writer.load(path: path)?.nodes.count == 3)
    writer.flush()
    #expect(persistence.loadGraph(path: path)?.nodes.count == 3)
    #expect(writer.load(path: "/tmp/never-saved") == nil)
  }

  /// A write takes as long as the disk does, and a reader in the middle of it must not be
  /// sent to the older file: what it reads may be saved again.
  @Test(arguments: [true, false])
  func aLoadDuringAWriteReturnsWhatIsBeingWritten(theWriteSucceeds: Bool) throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let began = DispatchSemaphore(value: 0)
    let mayEnd = DispatchSemaphore(value: 0)
    let writer = GraphWriter(persistence: persistence) { graph, durably in
      began.signal()
      mayEnd.wait()
      return theWriteSucceeds && persistence.saveGraph(graph, durably: durably)
    }
    let path = "/tmp/writing-\(UUID().uuidString.prefix(6))"
    let project = ProjectRef(path: path, name: "writing")
    func graph(_ titles: String...) -> LoopGraph {
      LoopGraph(
        project: project,
        nodes: IdentifiedArray(uniqueElements: titles.map { LoopNode(title: $0) }))
    }
    func titles() -> [String]? { writer.load(path: path)?.nodes.map(\.title) }
    persistence.saveGraph(graph("One"))

    writer.save(graph("One", "Two"))
    began.wait()
    #expect(titles() == ["One", "Two"])
    #expect(persistence.loadGraph(path: path)?.nodes.count == 1, "the write was not held back")
    #expect(writer.load(path: "/tmp/another") == nil)
    writer.save(graph("One", "Two", "Three"))
    #expect(titles() == ["One", "Two", "Three"], "the queued graph is newer than the written one")

    mayEnd.signal()
    began.wait()
    #expect(titles() == ["One", "Two", "Three"])
    mayEnd.signal()
    // A failed write is tried once more by the flush.
    mayEnd.signal()
    writer.flush()
    #expect(titles() == ["One", "Two", "Three"])
    #expect(persistence.loadGraph(path: path)?.nodes.count == (theWriteSucceeds ? 3 : 1))
  }

  /// `forget` waits for a write it can no longer call back, so the file can go after it.
  @Test
  func forgettingDuringAWriteWaitsForItAndLeavesNothingToLoad() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let began = DispatchSemaphore(value: 0)
    let mayEnd = DispatchSemaphore(value: 0)
    let writer = GraphWriter(persistence: persistence) { graph, durably in
      began.signal()
      mayEnd.wait()
      return persistence.saveGraph(graph, durably: durably)
    }
    let path = "/tmp/forgotten-\(UUID().uuidString.prefix(6))"
    writer.save(LoopGraph(project: ProjectRef(path: path, name: "forgotten")))
    began.wait()
    let forgotten = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      writer.forget(path: path)
      forgotten.signal()
    }
    #expect(forgotten.wait(timeout: .now() + 0.1) == .timedOut)
    mayEnd.signal()
    forgotten.wait()
    persistence.deleteGraph(path: path)
    #expect(writer.load(path: path) == nil)
  }

  /// The digest cache is process-wide while one project path is a different room file in
  /// every workspace. Keyed by the path, two workspaces would share an entry and a save
  /// be judged unchanged against a digest taken from someone else's file — the room never
  /// written, the file left stale on disk.
  @Test
  func aRoomsDigestIsJudgedAgainstItsOwnFileNotTheProjectPath() throws {
    let workspaceA = FileManager.default.temporaryDirectory
      .appendingPathComponent("digest-ws-\(UUID().uuidString)")
    let workspaceB = FileManager.default.temporaryDirectory
      .appendingPathComponent("digest-ws-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: workspaceA)
      try? FileManager.default.removeItem(at: workspaceB)
    }
    func post(_ body: String) -> MailroomPost {
      MailroomPost(
        id: 1, at: Date(timeIntervalSince1970: 1), authorID: nil, author: "a peer",
        topic: nil, body: body)
    }
    func graph(_ posts: [MailroomPost]) -> LoopGraph {
      var graph = LoopGraph(
        project: ProjectRef(path: "/tmp/p", name: "p"), nodes: [LoopNode(title: "loop")])
      graph.mailroom = posts
      return graph
    }
    let a = ProjectPersistence(baseDirectory: workspaceA)
    let b = ProjectPersistence(baseDirectory: workspaceB)
    a.saveGraph(graph([post("one")]))
    b.saveGraph(graph([post("one"), post("two")]))

    a.saveGraph(graph([post("one"), post("two")]))

    let (_, roomFileA) = try persistedFiles(in: workspaceA)
    let roomA = try String(decoding: Data(contentsOf: roomFileA), as: UTF8.self)
    #expect(roomA.contains("two"), "workspace A's room was judged unchanged and never written")
  }

  /// The other side of `aLoadReturnsTheQueuedSnapshotBeforeTheDiskHasIt`: a queued save
  /// must not outlive the graph it belongs to. Deleting a project evicts its store and
  /// removes the file, and a `load` still answering from the queue would hand the
  /// deleted loops back to the next reader.
  @Test
  func aDeletedProjectIsNotHandedBackFromTheQueue() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let writer = GraphWriter(persistence: persistence)
    let path = "/tmp/deleted-\(UUID().uuidString.prefix(6))"
    var graph = LoopGraph(project: ProjectRef(path: path, name: "deleted"))
    graph.nodes.append(LoopNode(title: "Loop", loopType: .turnBased, firstInstruction: "Work"))

    for _ in 0..<50 {
      writer.save(graph)
      writer.forget(path: path)
      persistence.deleteGraph(path: path)
      #expect(writer.load(path: path) == nil)
      writer.flush()
      #expect(persistence.loadGraph(path: path) == nil, "a queued save rewrote a deleted graph")
    }
  }

  /// The writer takes a burst and lands the newest snapshot once; `flush` returns with
  /// it on disk.
  @Test
  func theWriterCoalescesABurstAndFlushLandsTheNewest() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let writer = GraphWriter(persistence: persistence)
    let path = "/tmp/burst-\(UUID().uuidString.prefix(6))"
    var graph = LoopGraph(project: ProjectRef(path: path, name: "burst"))
    graph.nodes.append(LoopNode(title: "v0", loopType: .turnBased, firstInstruction: "Work"))
    for version in 1...50 {
      graph.nodes[0].title = "v\(version)"
      writer.save(graph)
    }
    writer.flush()
    #expect(try #require(persistence.loadGraph(path: path)).nodes[0].title == "v50")
  }

  /// A writer killed between Foundation's temp create and rename leaves
  /// `.dat.nosync<hexpid>.<6 chars>` beside the graph. Only dead-owner files with
  /// a matching name go, however fresh; the graph and everything else stay.
  @Test
  func sweepRemovesOnlyAbandonedAtomicWriteTempFiles() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let project = ProjectRef(path: "/tmp/sweep", name: "sweep")
    persistence.saveGraph(LoopGraph(project: project, nodes: []))
    let projects = directory.appendingPathComponent("projects", isDirectory: true)
    func plant(_ name: String, age: TimeInterval) throws {
      let url = projects.appendingPathComponent(name)
      try Data("{}".utf8).write(to: url)
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }
    try plant(".dat.nosync8040.a30616", age: 3600)
    try plant(".dat.nosync9000.a11111", age: 3600)
    try plant(".dat.nosync8040.a22222", age: 1)
    try plant("notes.txt", age: 3600)

    let removed = persistence.sweepAbandonedTempFiles { $0 == 0x9000 ? .alive : .dead }

    #expect(Set(removed) == [".dat.nosync8040.a30616", ".dat.nosync8040.a22222"])
    let left = try FileManager.default.contentsOfDirectory(atPath: projects.path)
    #expect(Set(left).isSuperset(of: [".dat.nosync9000.a11111", "notes.txt"]))
    #expect(persistence.loadGraph(path: project.path) != nil)
  }
}

/// Saves that fail.
extension MailroomPersistenceTests {
  private final class FailingDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: Int
    private var times: [ContinuousClock.Instant] = []

    init(failures: Int) { self.failures = failures }

    var attempts: [ContinuousClock.Instant] { lock.withLock { times } }
    func repair() { lock.withLock { failures = 0 } }
    func works() -> Bool {
      lock.withLock {
        times.append(.now)
        failures -= 1
        return failures < 0
      }
    }
  }

  private func numbered(_ path: String, _ loops: Int) -> LoopGraph {
    LoopGraph(
      project: ProjectRef(path: path, name: "failing"),
      nodes: IdentifiedArray(uniqueElements: (0..<loops).map { LoopNode(title: "\($0)") }))
  }

  @Test
  func aFailedSaveIsRepeatedWithGrowingPausesUntilItIsInTheFile() async throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let disk = FailingDisk(failures: 6)
    let log = LockIsolated<[String]>([])
    let writer = GraphWriter(
      persistence: persistence, pauses: .milliseconds(50)...(.milliseconds(200)),
      report: { line in log.withValue { $0.append(line) } },
      write: { disk.works() && persistence.saveGraph($0, durably: $1) })
    writer.save(numbered("/tmp/repeated", 2))

    let deadline = ContinuousClock.now + .seconds(20)
    while persistence.loadGraph(path: "/tmp/repeated") == nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }

    #expect(persistence.loadGraph(path: "/tmp/repeated")?.nodes.count == 2)
    let attempts = disk.attempts
    #expect(attempts.count == 7)
    let pauses = zip(attempts.dropFirst(), attempts).map { $0 - $1 }
    for (pause, least) in zip(pauses, [50, 100, 200, 200, 200, 200]) {
      #expect(pause >= .milliseconds(least))
    }
    try await Task.sleep(for: .milliseconds(400))
    #expect(disk.attempts.count == 7)
    #expect(log.value == ["graph-save-failed", "graph-save-recovered"])
  }

  @Test
  func aSaveThatComesWhileTheFailedOneIsTakenUpAgainWins() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let disk = FailingDisk(failures: .max)
    let onRepeat = LockIsolated<@Sendable () -> Void>({})
    let writer = GraphWriter(
      persistence: persistence, pauses: .seconds(3600)...(.seconds(3600)),
      right: { _ in
        onRepeat.value()
        return .mine
      },
      write: { disk.works() && persistence.saveGraph($0, durably: $1) })
    writer.save(numbered("/tmp/newer", 1))
    while disk.attempts.isEmpty { Thread.sleep(forTimeInterval: 0.005) }
    let newer = numbered("/tmp/newer", 2)
    onRepeat.setValue { [weak writer] in writer?.save(newer) }
    disk.repair()
    writer.flush()
    onRepeat.setValue {}
    writer.flush()
    #expect(persistence.loadGraph(path: "/tmp/newer")?.nodes.count == 2)
  }

  @Test
  func theLastFlushTriesAFailedSaveOnceMoreWithoutWaiting() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let disk = FailingDisk(failures: .max)
    let writer = GraphWriter(persistence: persistence, pauses: .seconds(3600)...(.seconds(3600))) {
      disk.works() && persistence.saveGraph($0, durably: $1)
    }
    writer.save(numbered("/tmp/last", 1))
    writer.flush()
    writer.save(numbered("/tmp/last", 3))
    writer.flush()
    #expect(writer.load(path: "/tmp/last")?.nodes.count == 3)
    let before = disk.attempts.count
    writer.flush()
    #expect(disk.attempts.count == before + 1)
    disk.repair()
    writer.flush()
    #expect(persistence.loadGraph(path: "/tmp/last")?.nodes.count == 3)
  }

  private enum Gone: CaseIterable { case owned, dropped, forgotten }

  @Test(arguments: Gone.allCases)
  private func aFailedSaveIsNotRepeatedOnceTheProjectIsGone(_ gone: Gone) {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let disk = FailingDisk(failures: .max)
    let isMine = LockIsolated(true)
    let writer = GraphWriter(
      persistence: persistence, pauses: .seconds(3600)...(.seconds(3600)),
      right: { _ in isMine.value ? .mine : .gone },
      write: { disk.works() && persistence.saveGraph($0, durably: $1) })
    writer.save(numbered("/tmp/gone", 1))
    writer.flush()
    persistence.saveGraph(numbered("/tmp/gone", 5))
    switch gone {
    case .owned: isMine.setValue(false)
    case .dropped: writer.dropFailed(path: "/tmp/gone")
    case .forgotten: writer.forget(path: "/tmp/gone")
    }
    disk.repair()
    writer.flush()
    #expect(persistence.loadGraph(path: "/tmp/gone")?.nodes.count == 5)
    #expect(writer.load(path: "/tmp/gone")?.nodes.count == 5)
  }

  @Test
  func aFailedSaveWaitsWhileNobodyCanTellWhoRunsTheProject() async throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let disk = FailingDisk(failures: .max)
    let right = LockIsolated(GraphWriter.Right.unknown)
    let asked = LockIsolated(0)
    let writer = GraphWriter(
      persistence: persistence, pauses: .milliseconds(20)...(.milliseconds(40)),
      right: { _ in
        asked.withValue { $0 += 1 }
        return right.value
      },
      write: { disk.works() && persistence.saveGraph($0, durably: $1) })
    writer.save(numbered("/tmp/unknown", 2))
    writer.flush()
    disk.repair()
    let writes = disk.attempts.count
    let before = asked.value
    while asked.value < before + 3 { try await Task.sleep(for: .milliseconds(10)) }
    writer.flush()
    #expect(disk.attempts.count == writes)
    #expect(persistence.loadGraph(path: "/tmp/unknown") == nil)
    #expect(writer.load(path: "/tmp/unknown")?.nodes.count == 2)

    right.setValue(.mine)
    while persistence.loadGraph(path: "/tmp/unknown") == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(persistence.loadGraph(path: "/tmp/unknown")?.nodes.count == 2)
  }

  @Test
  func aWriteThatFailsAfterTheProjectIsGoneIsNotKept() throws {
    let directory = makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let persistence = ProjectPersistence(baseDirectory: directory)
    let (began, mayEnd) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    let isMine = LockIsolated(true)
    let writes = LockIsolated(0)
    let writer = GraphWriter(
      persistence: persistence, pauses: .seconds(3600)...(.seconds(3600)),
      right: { _ in isMine.value ? .mine : .gone },
      write: { graph, durably in
        writes.withValue { $0 += 1 }
        guard writes.value == 1 else { return persistence.saveGraph(graph, durably: durably) }
        began.signal()
        mayEnd.wait()
        return false
      })
    let failed = DispatchSemaphore(value: 0)
    writer.save(numbered("/tmp/running", 1)) { _ in failed.signal() }
    began.wait()
    isMine.setValue(false)
    writer.dropFailed(path: "/tmp/running")
    mayEnd.signal()
    failed.wait()
    persistence.saveGraph(numbered("/tmp/running", 5))
    isMine.setValue(true)

    #expect(writer.load(path: "/tmp/running")?.nodes.count == 5)
    writer.flush()
    #expect(persistence.loadGraph(path: "/tmp/running")?.nodes.count == 5)
  }
}
