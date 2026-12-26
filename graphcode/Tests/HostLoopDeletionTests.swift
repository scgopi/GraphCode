import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// "Delete Loops" on a project that its host runs, over real ssh.
@Suite(.serialized)
struct HostLoopDeletionTests: ProjectHubTesting {
  private var earlier: LoopNode {
    LoopNode(title: "Earlier", loopType: .turnBased, firstInstruction: "Look")
  }

  private func graphOnHost(_ rig: LoopbackSSH) -> LoopGraph? {
    ProjectPersistence(
      baseDirectory: URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
    ).loadGraph(path: rig.projectOnHost)
  }

  /// A loop on the host that the Mac's window shows.
  private func makeLoop(_ mac: Mac, _ window: Window) async throws -> UUID {
    let id = UUID()
    let isMade = await settles {
      await mac.registry.apply(create(id, in: mac.remote), connectionID: window.id)?.succeeded
        == true
    }
    try #require(isMade)
    let isShown = await settles { await window.nodes(mac.remote).contains(id) }
    try #require(isShown)
    return id
  }

  @Test
  func theHostDeletesThemAndStaysTheOwnerOfAnEmptyProject() async throws {
    try await withMac(kept: earlier) { mac in
      let daemon = try HostDaemon(mac.rig)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      let other = await mac.window(restoring: true)
      let id = try await makeLoop(mac, window)
      let onHost = await settles { graphOnHost(mac.rig)?.nodes[id: id] != nil }
      try #require(onHost)

      let deleted = await mac.registry.apply(
        .deleteProjectGraph(path: mac.remote), connectionID: window.id)
      #expect(deleted?.error == nil)
      guard case .recentProjectsListed(let recent)? = deleted?.response else {
        Issue.record("no list in the answer")
        return
      }
      #expect(!recent.contains { $0.path == mac.remote })
      let own = ProjectPersistence(baseDirectory: mac.rig.directory)
      #expect(own.loadGraph(path: mac.remote) == nil)
      #expect(!own.loadOpenProjects().contains(mac.remote))
      #expect(try mac.rig.list.load().map(\.macName) == [mac.remote])
      let isEmptyElsewhere = await settles { await other.nodes(mac.remote).isEmpty }
      #expect(isEmptyElsewhere)
      #expect(graphOnHost(mac.rig)?.nodes.isEmpty != false)

      let again = await mac.open(mac.remote, window)
      #expect(again?.error == nil)
      #expect(await window.nodes(mac.remote).isEmpty)
      let next = try await makeLoop(mac, window)
      let isNextOnHost = await settles { graphOnHost(mac.rig)?.nodes.map(\.id) == [next] }
      #expect(isNextOnHost)
      let isSeenElsewhere = await settles { await other.nodes(mac.remote) == [next] }
      #expect(isSeenElsewhere)
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func aV1WindowIsToldWithAListOnlyWhenItWorked() async throws {
    try await withMac { mac in
      let window = await mac.window(restoring: true)
      func lists() async -> [[String]] {
        await window.events.compactMap {
          if case .recentProjectsListed(let list) = $0 { list.map(\.path) } else { nil }
        }
      }
      let before = await lists().count
      await mac.registry.handle(.deleteProjectGraph(path: mac.remote), connectionID: window.id)
      let isRefused = await settles { await window.errors.contains { $0.hasPrefix("not done, ") } }
      #expect(isRefused)
      #expect(await lists().count == before)

      let daemon = try HostDaemon(mac.rig)
      defer { daemon.stop() }
      _ = try await makeLoop(mac, window)
      await mac.registry.handle(.deleteProjectGraph(path: mac.remote), connectionID: window.id)
      let isTold = await settles { await lists().count == before + 1 }
      #expect(isTold)
      #expect(await lists().last?.contains(mac.remote) == false)
    }
  }

  @Test
  func aLostAnswerKeepsTheMacsOwnCopyAndSaysSo() async throws {
    try await withMac(kept: earlier) { mac in
      let stop = Stop()
      let daemon = try HostDaemon(
        at: mac.rig.hostSocket,
        registry: ProjectRegistry(
          persistenceDirectory: URL(
            fileURLWithPath: mac.rig.home + "/.graphcode", isDirectory: true),
          ensureSession: { _, _ in }, restoreRebootedSessions: nil,
          terminateSession: { _, _ in stop.daemon?.stop() }, restartSession: nil,
          evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
          awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
          readActivity: nil, readSummary: nil, readSessionTitle: nil,
          readCurrentSessionTitle: nil, readPresence: nil, sessionAlive: nil,
          sessionLiveness: nil, composeBoard: nil,
          startQuickChat: { _, _ in .failure(.unavailable("test")) },
          terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
          enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil))
      stop.daemon = daemon
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      _ = try await makeLoop(mac, window)

      let deleted = await mac.registry.apply(
        .deleteProjectGraph(path: mac.remote), connectionID: window.id)
      let reason = deleted?.error ?? "no error"
      #expect(reason.contains("may have deleted the loops"), "\(reason)")
      let own = ProjectPersistence(baseDirectory: mac.rig.directory)
      #expect(own.loadGraph(path: mac.remote)?.nodes.count == 1)
      #expect(own.loadOpenProjects() == [mac.remote])
      #expect(own.loadRecentProjects().contains { $0.path == mac.remote })
    }
  }
}

private final class Stop: @unchecked Sendable {
  var daemon: HostDaemon?
}

/// The app's row for such a project.
@MainActor
@Suite
struct HostLoopDeletionRowTests {
  private let path = "ssh://me@box.example/srv/app"

  private func store(isRunByHost: Bool, _ sent: LockIsolated<[DaemonCommand]>)
    -> TestStoreOf<AppFeature>
  {
    var state = AppFeature.State()
    let project = ProjectRef(path: path, name: "app")
    state.projects = [ProjectFeature.State(graph: LoopGraph(project: project))]
    state.selectedProjectPath = path
    state.welcome.recentProjects = [project]
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.orchestratorClient.send = { command in sent.withValue { $0.append(command) } }
      $0.remoteHostClient.isRunByHost = { _ in isRunByHost }
    }
    store.exhaustivity = .off
    return store
  }

  @Test
  func itStaysUntilTheHostHasDeletedTheLoops() async {
    let sent = LockIsolated<[DaemonCommand]>([])
    let store = store(isRunByHost: true, sent)
    await store.send(.projectDeleteLoopsConfirmed(path)).finish()
    #expect(store.state.projects.ids == [path])
    #expect(sent.value == [.deleteProjectGraph(path: path)])

    await store.send(.daemonEvent(.errorOccurred("not done, box.example is offline")))
    #expect(store.state.projects.ids == [path])
    #expect(store.state.welcome.errorMessage == "not done, box.example is offline")
    await store.send(
      .daemonEvent(.recentProjectsListed([ProjectRef(path: path, name: "app")])))
    #expect(store.state.projects.ids == [path])

    await store.send(.projectDeleteLoopsConfirmed(path)).finish()
    await store.send(.daemonEvent(.recentProjectsListed([])))
    #expect(store.state.projects.isEmpty)
    #expect(store.state.selectedProjectPath == nil)
  }

  @Test
  func onlyAListedProjectOrAnUnreadableListSaysAnotherMachineMayRunIt() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-row-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let list = DelegatedProjects(directory: directory)
    #expect(!list.mayInclude(path))
    try list.add(macName: path)
    #expect(list.mayInclude(path))
    #expect(!list.mayInclude("ssh://me@box.example/srv/else"))
    try Data("{".utf8).write(to: list.fileURL)
    #expect(list.mayInclude(path))
    #expect(!list.mayInclude("/srv/app"))
  }

  @Test
  func aListWithoutItRemovesNothingNobodyDeleted() async {
    let store = store(isRunByHost: true, LockIsolated([]))
    await store.send(.daemonEvent(.recentProjectsListed([])))
    #expect(store.state.projects.ids == [path])
  }

  @Test
  func oneThisMacRunsGoesAtOnceAsBefore() async {
    let sent = LockIsolated<[DaemonCommand]>([])
    let store = store(isRunByHost: false, sent)
    await store.send(.projectDeleteLoopsConfirmed(path)).finish()
    #expect(store.state.projects.isEmpty)
    #expect(store.state.welcome.recentProjects.isEmpty)
    #expect(sent.value == [.deleteProjectGraph(path: path)])
  }
}
