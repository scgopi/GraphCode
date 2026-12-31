import ConcurrencyExtras
import Foundation
import Testing

@testable import GraphcodeKit

/// The index is judged by what it reads, not by how long it takes: the cost being removed
/// is one file open per session folder per lookup.
@Suite
struct CopilotSessionIndexTests {
  @Test
  func repeatedHitsAndMissesReadNothing() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let wanted = try sessions.add(name: "graphcode-WANTED")
    for other in 0..<50 { try sessions.add(name: "graphcode-OTHER\(other)") }
    try sessions.age()
    let index = sessions.index()

    #expect(await index.lookup("graphcode-WANTED") == .found(wanted))
    #expect(await index.lookup("graphcode-MISSING") == .absent)
    #expect(sessions.reads.value.count == 51)
    #expect(sessions.lists.value == 1)

    for _ in 0..<20 {
      #expect(await index.lookup("graphcode-WANTED") == .found(wanted))
      #expect(await index.lookup("graphcode-MISSING") == .absent)
    }
    #expect(await index.settled("graphcode-MISSING") == nil)
    #expect(sessions.reads.value.count == 51)
    #expect(sessions.lists.value == 1)
  }

  @Test
  func aNewFolderIsTheOnlyOneRead() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    for other in 0..<50 { try sessions.add(name: "graphcode-OTHER\(other)") }
    let index = sessions.index()
    #expect(await index.lookup("graphcode-NEW") == .absent)
    sessions.reads.setValue([])

    let new = try sessions.add(name: "graphcode-NEW")

    #expect(await index.lookup("graphcode-NEW") == .found(new))
    #expect(sessions.reads.value == [new.lastPathComponent])
  }

  @Test
  func aRelaunchWinsOnceItsFolderIsNamed() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let old = try sessions.add(name: "graphcode-LOOP", modified: 100)
    let new = try sessions.add(name: nil, modified: 200)
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LOOP") == .found(old))

    try sessions.write(name: "graphcode-LOOP", in: new, modified: 200)

    #expect(await index.lookup("graphcode-LOOP") == .found(new))
    #expect(sessions.lists.value == 1)
  }

  @Test
  func aLateWorkspaceFileEndsARememberedMiss() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let late = try sessions.add(workspace: nil)
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LATE") == .absent)

    try sessions.write(name: nil, in: late)
    #expect(await index.lookup("graphcode-LATE") == .absent)
    try sessions.write(name: "graphcode-LATE", in: late)

    #expect(await index.lookup("graphcode-LATE") == .found(late))
    #expect(sessions.lists.value == 1)
  }

  @Test
  func foldersThatNeverGetANameAreReadOnce() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    for _ in 0..<30 { try sessions.add(name: nil) }
    try sessions.age()
    let index = sessions.index()

    for _ in 0..<10 { #expect(await index.lookup("graphcode-MISSING") == .absent) }

    #expect(sessions.reads.value.count == 30)
  }

  @Test
  func aLookupDoesNotLookAtOldFoldersOneByOne() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    for _ in 0..<50 { try sessions.add(name: nil, modified: -7200) }
    for other in 0..<50 { try sessions.add(name: "graphcode-OTHER\(other)") }
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-MISSING") == .absent)
    #expect(await index.lookup("graphcode-MISSING") == .absent)
    sessions.stamps.setValue(0)

    #expect(await index.lookup("graphcode-MISSING") == .absent)

    #expect(sessions.stamps.value == 1)
  }

  @Test
  func anOldUnnamedFolderIsStillFoundOnceNamed() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let folder = try sessions.add(name: nil, modified: -7200)
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LOOP") == .absent)

    try sessions.write(name: "graphcode-LOOP", in: folder, modified: -7200)

    #expect(await index.settled("graphcode-LOOP") == folder)
  }

  @Test
  func aRenameAwayIsSeenAtOnce() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let folder = try sessions.add(name: "graphcode-LOOP")
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LOOP") == .found(folder))

    try sessions.write(name: "something else", in: folder)

    #expect(await index.lookup("graphcode-LOOP") == .absent)
    #expect(sessions.lists.value == 1)
  }

  @Test
  func aRenameIntoAMatchEndsARememberedMiss() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let folder = try sessions.add(name: "something else")
    try sessions.age()
    let index = sessions.index()
    let rechecking = sessions.index(CopilotSessionIndex.Pace(recheck: .zero))
    #expect(await index.lookup("graphcode-11111111-2222") == .absent)
    #expect(await rechecking.lookup("graphcode-11111111-2222") == .absent)

    try sessions.write(name: "Fix login · 11111111", in: folder)

    #expect(await index.settled("graphcode-11111111-2222") == folder)
    #expect(await rechecking.lookup("graphcode-11111111-2222") == .found(folder))
  }

  @Test
  func resumingTheOlderOfTwoFoldersMakesItTheOne() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let older = try sessions.add(name: "graphcode-LOOP", modified: 100)
    let newer = try sessions.add(name: "graphcode-LOOP", modified: 200)
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LOOP") == .found(newer))

    try sessions.touch(older, modified: 300)

    #expect(await index.settled("graphcode-LOOP") == older)
    #expect(sessions.reads.value.count == 2)
  }

  @Test
  func deletingTheNewestFallsBackToTheOneBeforeIt() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let older = try sessions.add(name: "graphcode-LOOP", modified: 100)
    let newer = try sessions.add(name: "graphcode-LOOP", modified: 200)
    try sessions.age()
    let index = sessions.index()
    #expect(await index.lookup("graphcode-LOOP") == .found(newer))

    try FileManager.default.removeItem(at: newer)
    try sessions.age()
    #expect(await index.lookup("graphcode-LOOP") == .found(older))
    try FileManager.default.removeItem(at: older)
    #expect(await index.lookup("graphcode-LOOP") == .absent)
    try FileManager.default.removeItem(at: sessions.root)
    #expect(await index.lookup("graphcode-LOOP") == .absent)
  }

  @Test(arguments: [false, true])
  func oneFailedStatDoesNotLoseAFolderThatIsStillThere(indexed: Bool) async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let older = try sessions.add(name: "graphcode-LOOP", modified: 100)
    let newer = try sessions.add(name: "graphcode-LOOP", modified: 200)
    let only = try sessions.add(name: "graphcode-ONLY", modified: 50)
    try sessions.age()
    for (failing, name, wanted) in [
      (only, "graphcode-ONLY", only), (newer, "graphcode-LOOP", newer),
      (older, "graphcode-LOOP", newer), (sessions.root, "graphcode-ONLY", only),
    ] {
      let index = sessions.index()
      if indexed { #expect(await index.settled(name) == wanted) }
      sessions.failNextStat(of: failing)

      #expect(await index.settled(name) == wanted, "\(failing.lastPathComponent)")
    }
  }

  @Test
  func aDeletedFolderIsAbsentEvenWhenTheRootsDateHidesIt() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let folder = try sessions.add(name: "graphcode-LOOP")
    try sessions.age()
    let index = sessions.index()
    #expect(await index.settled("graphcode-LOOP") == folder)

    try FileManager.default.removeItem(at: folder)
    try sessions.age()

    #expect(await index.settled("graphcode-LOOP") == nil)
    #expect(await index.settled("graphcode-LOOP") == nil)
    #expect(sessions.lists.value == 2)
  }

  @Test
  func everyNameAnswersAsTheFullWalkDoes() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let ids = ["11111111-AAAA", "11111111-BBBB", "22222222-CCCC", "33333333-DDDD"]
    let recorded =
      ids.map { "graphcode-\($0)" }
      + [
        "Fix login · 11111111", #""Fix: login · 22222222""#, "'It''s · fine · 33333333'",
        "Fix login · 99999999", "Fix login", "· 22222222", #"Odd · 33333333""#,
        "graphcode-11111111-AAAA extra", "\"", " · ", "graphcode-22222222",
      ]
    for (offset, name) in (recorded + recorded.reversed()).enumerated() {
      try sessions.add(name: name, modified: (offset * 7) % 31)
    }
    let index = sessions.index()
    for name in ids.map({ "graphcode-\($0)" }) + ["graphcode-44444444-EEEE", "graphcode-WANTED"] {
      let walked = CopilotSessionLog.directory(forSessionNamed: name, in: sessions.root)
      #expect(
        await index.settled(name)?.lastPathComponent == walked?.lastPathComponent, "\(name)")
    }
  }

  // MARK: - The first build

  @Test
  func callersShareOneFirstBuildAndANewestHitDoesNotWaitForIt() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let held = HeldBatches()
    let folders = try (0..<20).map { try sessions.add(name: "graphcode-\($0)", modified: $0) }
    let index = sessions.index(held.pace)

    #expect(await index.lookup("graphcode-19") == .found(folders[19]))
    #expect(await index.lookup("graphcode-0") == .notReady)
    #expect(await index.lookup("graphcode-MISSING") == .notReady)
    #expect(sessions.reads.value.count == 1)

    let answered = LockIsolated(0)
    let answers = await withTaskGroup(of: URL?.self) { group in
      for caller in 0..<32 {
        group.addTask {
          let answer = await index.settled(caller.isMultiple(of: 2) ? "graphcode-0" : "missing")
          answered.withValue { $0 += 1 }
          return answer
        }
      }
      _ = await index.lookup("graphcode-0")
      #expect(answered.value == 0)
      held.release()
      return await group.reduce(into: []) { $0.append($1) }
    }

    #expect(answers.filter { $0 == folders[0] }.count == 16)
    #expect(answers.filter { $0 == nil }.count == 16)
    #expect(sessions.reads.value.count == 20)
  }

  @Test
  func aCancelledCallerDoesNotStopTheBuild() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let held = HeldBatches()
    let folders = try (0..<20).map { try sessions.add(name: "graphcode-\($0)", modified: $0) }
    let index = sessions.index(held.pace)
    let cancelled = Task { await index.settled("graphcode-0") }
    let other = Task { await index.settled("graphcode-1") }
    #expect(await index.lookup("graphcode-0") == .notReady)

    cancelled.cancel()
    held.release()

    #expect(await other.value == folders[1])
    #expect(await cancelled.value == folders[0])
    #expect(sessions.reads.value.count == 20)
  }

  @Test
  func aFolderAddedDuringTheBuildIsNotHiddenByAnOlderOne() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let held = HeldBatches()
    for age in 0..<10 { try sessions.add(name: "graphcode-LOOP", modified: age) }
    let index = sessions.index(held.pace)
    _ = await index.lookup("graphcode-LOOP")

    let relaunched = try sessions.add(name: "graphcode-LOOP", modified: 50)

    #expect(await index.lookup("graphcode-LOOP") == .notReady)
    held.release()
    #expect(await index.settled("graphcode-LOOP") == relaunched)
  }

  @Test(arguments: [false, true])
  func aFolderResumedBeforeItWasReadIsNotHiddenByANewerOne(statFails: Bool) async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let held = HeldBatches()
    let older = try sessions.add(name: "graphcode-LOOP", modified: 100)
    try sessions.add(name: "graphcode-OTHER", modified: 150)
    let newer = try sessions.add(name: "graphcode-LOOP", modified: 200)
    try sessions.age()
    let index = sessions.index(held.pace)
    #expect(await index.lookup("graphcode-LOOP") == .found(newer))

    if statFails {
      sessions.failNextStat(of: older)
    } else {
      try sessions.touch(older, modified: 300)
    }

    #expect(await index.lookup("graphcode-LOOP") == .notReady)
    let launch = Task { await index.settled("graphcode-LOOP") }
    for _ in 0..<20 { _ = await index.lookup("graphcode-LOOP") }
    held.release()
    #expect(await launch.value == (statFails ? newer : older))
  }

  @Test
  func aLaunchWaitsForTheIndexInsteadOfStartingOver() async throws {
    let sessions = try Sessions()
    defer { sessions.remove() }
    let held = HeldBatches()
    let node = LoopNode(
      id: UUID(), title: "Ship it", loopType: .goalBased, goal: GoalSpec(summary: "Tests pass"),
      backend: .copilotCLI, state: .running)
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let conversation = try sessions.add(name: name, modified: 0)
    for other in 1..<10 { try sessions.add(name: "graphcode-OTHER\(other)", modified: other) }
    let index = sessions.index(held.pace)
    let answered = LockIsolated(false)
    let launch = Task {
      let id = await ZmxSessionLauncher.resumableID(forNode: node, index: index)
      answered.setValue(true)
      return id
    }
    for _ in 0..<20 { _ = await index.lookup(name) }
    #expect(await index.lookup(name) == .notReady)
    #expect(!answered.value)

    held.release()

    #expect(await launch.value == conversation.lastPathComponent)
  }

  @Test
  func presenceIsUnknownUntilTheIndexKnows() {
    #expect(CopilotSessionLog.presence(ofLiveSession: .notReady) == .unknown)
    #expect(
      CopilotSessionLog.presence(ofLiveSession: .absent)
        == PresenceReading(presence: .idle, confidence: .heuristic))
  }
}

/// Holds the index after the batch a lookup reads for itself, until released.
private final class HeldBatches: Sendable {
  private let held = LockIsolated<[@Sendable () -> Void]?>([])

  var pace: CopilotSessionIndex.Pace {
    CopilotSessionIndex.Pace(batch: .zero) { batch in
      let runsNow = self.held.withValue { held in
        held?.append(batch)
        return held == nil
      }
      if runsNow { batch() }
    }
  }

  func release() {
    let batches = held.withValue { held in
      defer { held = nil }
      return held ?? []
    }
    for batch in batches { batch() }
  }
}

private final class Sessions: Sendable {
  let root: URL
  let reads = LockIsolated<[String]>([])
  let lists = LockIsolated(0)
  let stamps = LockIsolated(0)
  private let failing = LockIsolated<Set<String>>([])
  private let created = Date(timeIntervalSinceNow: -600)

  init() throws {
    root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("copilot-index-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  func failNextStat(of url: URL) { failing.withValue { _ = $0.insert(url.path) } }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func index(
    _ pace: CopilotSessionIndex.Pace = CopilotSessionIndex.Pace(batch: .seconds(60))
  ) -> CopilotSessionIndex {
    let disk = CopilotSessionIndex.Files.disk
    let (reads, lists, stamps, failing) = (reads, lists, stamps, failing)
    return CopilotSessionIndex(
      root: root,
      files: CopilotSessionIndex.Files(
        list: { url in
          lists.withValue { $0 += 1 }
          return disk.list(url)
        },
        stamp: { path in
          stamps.withValue { $0 += 1 }
          return failing.withValue { $0.remove(path) } == nil ? disk.stamp(path) : nil
        },
        read: { path in
          let folder = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
          reads.withValue { $0.append(folder) }
          return disk.read(path)
        }),
      pace: pace)
  }

  @discardableResult
  func add(name: String?, modified: Int = 0) throws -> URL {
    try add(workspace: Self.workspace(name: name), modified: modified)
  }

  @discardableResult
  func add(workspace: String?, modified: Int = 0) throws -> URL {
    let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let workspace { try write(workspace, in: folder) }
    try touch(folder, modified: modified)
    return folder
  }

  func write(name: String?, in folder: URL, modified: Int = 0) throws {
    try write(Self.workspace(name: name), in: folder)
    try touch(folder, modified: modified)
  }

  private func write(_ workspace: String, in folder: URL) throws {
    try workspace.write(
      to: folder.appendingPathComponent("workspace.yaml"), atomically: true, encoding: .utf8)
  }

  func touch(_ folder: URL, modified: Int) throws {
    try setDate(created.addingTimeInterval(Double(modified)), of: folder)
  }

  /// Dates the root back, because a root changed a moment ago is listed again.
  func age() throws { try setDate(Date(timeIntervalSince1970: 1_600_000_000), of: root) }

  private func setDate(_ date: Date, of url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }

  private static func workspace(name: String?) -> String {
    let line = name.map { "name: \($0)\n" } ?? ""
    return "id: x\nclient_name: github/cli\n\(line)user_named: true\n"
  }
}
