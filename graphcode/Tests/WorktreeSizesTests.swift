import ComposableArchitecture
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

/// Measuring a worktree reads all of it, and new chats waited behind 137 of them.
@Suite
struct WorktreeSizesTests {
  private static let count = 137

  fileprivate func folder(_ name: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(name)-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func repository() throws -> String {
    let repository = try folder("repo")
    try FileManager.default.createDirectory(
      at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    return repository.path
  }

  private func worktrees(of path: String) -> [WorktreeInspection] {
    (0..<Self.count).map { number in
      WorktreeInspection(
        ref: WorktreeRef(
          id: "w\(number)", repositoryPath: path, worktreePath: "\(path)-w\(number)",
          branch: "w\(number)"),
        facts: WorktreeGitFacts(
          defaultBranch: "main", commitsNotLanded: 0, dirtyFileCount: 0, pushed: true))
    }
  }

  private func graph(_ path: String, bound: [WorktreeRef]) -> LoopGraph {
    LoopGraph(
      scope: .project(ProjectRef(path: path, name: "repo")),
      nodes: IdentifiedArray(
        uniqueElements: bound.map {
          LoopNode(title: $0.id, loopType: .goalBased, worktreeBinding: $0, state: .running)
        }))
  }

  @MainActor
  private func store(
    _ path: String, open: Bool, sizes: WorktreeSizes, measured: LockIsolated<[String]>,
    facts: WorktreeFacts = WorktreeFacts(), known: LockIsolated<[Set<String>]> = LockIsolated([])
  ) -> TestStoreOf<AppFeature> {
    let all = worktrees(of: path)
    let store = TestStore(
      initialState: AppFeature.State(
        projects: open ? [ProjectFeature.State(graph: graph(path, bound: []))] : [])
    ) {
      AppFeature()
    } withDependencies: {
      $0.worktreeSizes = sizes
      $0.worktreeFacts = facts
      $0.gitClient.inspectWorktrees = { _ in
        known.withValue { $0.append([]) }
        return all
      }
      $0.gitClient.inspectWorktreesReusing = { _, kept in
        known.withValue { $0.append(Set(kept.keys)) }
        return all
      }
      $0.gitClient.worktreeSizeBytes = { path in
        measured.withValue { $0.append(path) }
        return 1000
      }
      $0.gitClient.worktreeSizeBytesInBackground = { path in
        measured.withValue { $0.append(path) }
        return 1000
      }
    }
    store.exhaustivity = .off
    return store
  }

  @Test @MainActor
  func aChangeOfOneBindingMeasuresOneWorktree() async throws {
    let path = try repository()
    let all = worktrees(of: path)
    let measured = LockIsolated<[String]>([])
    let sizes = WorktreeSizes()
    for each in all { sizes.keep(10, for: each.ref.worktreePath, begun: Date()) }
    let facts = WorktreeFacts()
    let known = LockIsolated<[Set<String>]>([])
    facts.keep(all, for: path)
    let store = store(
      path, open: true, sizes: sizes, measured: measured, facts: facts, known: known)

    await store.send(.daemonEvent(.graphChanged(graph(path, bound: [all[5].ref]))))
    await store.skipReceivedActions()
    await store.finish()

    #expect(measured.value == [all[5].ref.worktreePath])
    #expect(known.value == [Set(all.map(\.ref.worktreePath)).subtracting(measured.value)])
    #expect(store.state.worktreeStats[path]?.total == Self.count)
    #expect(store.state.worktreeStats[path]?.totalBytes == Int64(10 * (Self.count - 1) + 1000))
  }

  @Test @MainActor
  func theStartShowsWhatWasKeptAndMeasuresNothing() async throws {
    let path = try repository()
    let all = worktrees(of: path)
    let measured = LockIsolated<[String]>([])
    let kept = try folder("sizes")
    WorktreeSizes(folder: kept).keep(10, for: all[0].ref.worktreePath, begun: Date())
    let store = store(
      path, open: false, sizes: WorktreeSizes(folder: kept), measured: measured)

    await store.send(.daemonEvent(.graphChanged(graph(path, bound: [all[5].ref]))))
    await store.receive(\.worktrees.statsLoaded)
    await store.finish()

    #expect(measured.value.isEmpty)
    #expect(
      store.state.worktreeStats[path]
        == WorktreeFolderStats(
          total: Self.count, reclaimable: Self.count - 1, totalBytes: 10))
  }

  @Test
  func theRestIsMeasuredOnlyWhenTheMachineIsIdleAndNotAgain() async {
    let idle = LockIsolated(2)
    let sizes = WorktreeSizes(isIdle: {
      idle.withValue {
        $0 -= 1
        return $0 >= 0
      }
    })
    let measured = LockIsolated<[String]>([])
    let measure: @Sendable (String) async -> Int64? = { key in
      measured.withValue { $0.append(key) }
      return key == "a" ? nil : 1
    }
    await sizes.measure(["a", "b", "c"], .changed, by: measure)
    #expect(measured.value.isEmpty)
    await sizes.measure(["a", "b", "c"], .old, by: measure)
    #expect(measured.value == ["a", "b"])
    idle.setValue(9)
    await sizes.measure(["a", "b", "c"], .old, by: measure)
    #expect(measured.value == ["a", "b", "c"])
    sizes.keep(1, for: "b", begun: Date() - WorktreeSizes.age - 1)
    await sizes.measure(["a", "b", "c"], .old, by: measure)
    #expect(measured.value == ["a", "b", "c", "b"])
  }

  @Test
  func whatAnEndedPassLeftIsMeasuredByTheNext() async {
    let sizes = WorktreeSizes()
    let (begun, begin) = AsyncStream<Void>.makeStream()
    sizes.markChanged(["a", "b"])
    let first = Task {
      await sizes.measure(["a", "b"], .changed) { _ in
        begin.yield()
        try? await Task.sleep(for: .seconds(60))
        return 1
      }
    }
    for await _ in begun { break }
    first.cancel()
    await first.value
    #expect(sizes.total(["a", "b"]) == 0)

    let measured = LockIsolated<[String]>([])
    await sizes.measure(["a", "b"], .changed) { key in
      measured.withValue { $0.append(key) }
      return 1
    }
    #expect(measured.value == ["a", "b"])
  }

  @Test(arguments: [0, 1, -3600])
  func aChangeDuringTheMeasurementCountsForTheNext(clockMoves: TimeInterval) async {
    let clock = LockIsolated(Date(timeIntervalSince1970: 1_790_000_000))
    let sizes = WorktreeSizes(now: { clock.value })
    let times = LockIsolated(0)
    sizes.markChanged(["a"])
    for _ in 0..<3 {
      await sizes.measure(["a"], .changed) { _ in
        times.withValue { $0 += 1 }
        if times.value == 1 {
          clock.withValue { $0 += clockMoves }
          sizes.markChanged(["a"])
        }
        return 1
      }
    }
    #expect(times.value == 2)
  }

  @Test
  func twoWindowsMeasureEachWorktreeOnceAndNeverTwoAtATime() async throws {
    let folder = try folder("sizes")
    let windows = (0..<2).map { _ in WorktreeSizes(folder: folder) }
    let keys = ["a", "b", "c"]
    let measured = LockIsolated<[String]>([])
    let running = LockIsolated((now: 0, most: 0))
    for window in windows { window.markChanged(Set(keys)) }
    await withTaskGroup(of: Void.self) { group in
      for window in windows {
        group.addTask {
          await window.measure(keys, .changed) { key in
            measured.withValue { $0.append(key) }
            running.withValue { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
            try? await Task.sleep(for: .milliseconds(100))
            running.withValue { $0.now -= 1 }
            return 1
          }
        }
      }
    }
    #expect(measured.value.sorted() == keys)
    #expect(running.value.most == 1)
    #expect(windows.map { $0.total(keys) } == [3, 3])
  }

  @Test
  func gitIsAskedOnlyAboutTheWorktreesThatAreNotKnown() async throws {
    let root = try folder("asked")
    func git(_ arguments: String...) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.arguments =
        ["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      #expect(process.terminationStatus == 0)
    }
    try git("init", "-b", "main")
    try git("commit", "--allow-empty", "-m", "first")
    for name in ["one", "two"] { try git("worktree", "add", "-b", name, "trees/\(name)") }
    let before = try await GitClient.liveValue.inspectWorktrees(root.path)
    #expect(before.map(\.facts.dirtyFileCount) == [0, 0])
    for each in before {
      try Data("x".utf8).write(
        to: URL(fileURLWithPath: each.ref.worktreePath).appendingPathComponent("new"))
    }
    try git("worktree", "lock", "trees/one")

    let one = try #require(before.first { $0.ref.branch == "one" })
    let after = try await GitClient.liveValue.inspectWorktreesReusing(
      root.path, [one.ref.worktreePath: one.facts])
    let facts = Dictionary(uniqueKeysWithValues: after.map { ($0.ref.branch, $0.facts) })
    #expect(facts["one"]?.dirtyFileCount == 0)
    #expect(facts["one"]?.locked == true)
    #expect(facts["two"]?.dirtyFileCount == 1)
  }
}

extension WorktreeSizesTests {
  @Test
  func theSameFolderOnAHostIsAnotherWorktree() {
    let host = RemoteProjectLocation(user: "me", host: "box", port: 2222, remotePath: "/repo")
    #expect(WorktreeSizes.key("/w", on: nil) == "/w")
    #expect(WorktreeSizes.key("/w", on: host) == "ssh://me@box:2222/w")
  }

  @Test
  func theBackgroundMeasurementReadsTheSizeAndEndsWithItsTask() async throws {
    let folder = try folder("it's big")
    try Data(repeating: 7, count: 300_000).write(to: folder.appendingPathComponent("file"))
    let bytes = await GitClient.liveValue.worktreeSizeBytesInBackground(folder.path)
    #expect((300_000...400_000).contains(try #require(bytes)))

    let start = ContinuousClock.now
    let long = Task { await GitClient.liveValue.worktreeSizeBytesInBackground("/System/Library") }
    try await Task.sleep(for: .milliseconds(200))
    long.cancel()
    #expect(await long.value == nil)
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test(arguments: ["/bin/sh", "/bin/zsh"])
  func aHostMeasuresWithWhateverItHas(shell: String) throws {
    let folder = try folder("it's far")
    try Data(repeating: 7, count: 300_000).write(to: folder.appendingPathComponent("file"))
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-c", RemoteGitClient.backgroundSizeCommand(folder.path)]
    process.standardOutput = output
    try process.run()
    let said = try #require(
      String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
    #expect((300_000...400_000).contains(try #require(measuredBytes(said))))
  }
}
