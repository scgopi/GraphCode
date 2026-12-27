import ComposableArchitecture
import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Two projects on one host: the first one's posts, while the second is still being opened.
/// The app and the Mac's daemon are the real ones, over real ssh. The app asks once for the
/// posts a graph speaks of, so whatever becomes of that request must not be the end of it.
@MainActor
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostBoardTests: ProjectHubTesting {
  /// Answers for both projects. `B` is held, or refused, as a test wants it.
  private final class Host: @unchecked Sendable {
    enum Second: Equatable {
      case opens
      /// The host answers a connection's requests in turn, so `A` waits as well.
      case blocks
      /// Only its own answer is missing.
      case isMissing
      case isRefused
    }

    private let lock = NSLock()
    private let folder: String
    private var second = Second.opens
    private var posts: [MailroomPost] = []
    private var asked = 0
    private var refused = 0
    private var mailLeftToDrop = 0
    let loop = LoopNode(title: "Waits", loopType: .turnBased, checkDescription: "?")

    init(_ rig: LoopbackSSH) { folder = rig.projectOnHost }

    var secondProject: Second {
      get { lock.withLock { second } }
      set { lock.withLock { second = newValue } }
    }
    var room: [MailroomPost] { lock.withLock { posts } }
    var mailRequests: Int { lock.withLock { asked } }
    /// While it does, the host is not connected yet.
    var isThirdMissing = false
    var refusals: Int { lock.withLock { refused } }

    func dropMail(_ count: Int) { lock.withLock { mailLeftToDrop = count } }

    func post(_ body: String) {
      lock.withLock {
        posts.append(
          MailroomPost(
            id: posts.count + 1, at: Date(timeIntervalSince1970: 1_000), authorID: nil,
            author: "a human", topic: nil, body: body))
      }
    }

    func daemon(_ rig: LoopbackSSH) throws -> ScriptedDaemon {
      try ScriptedDaemon(rig) { [self] _, frame in
        guard let asked = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: frame)
        else { return [] }
        return answer(asked).flatMap { try? JSONEncoder().encode($0) }.map { [$0] } ?? []
      }
    }

    private func answer(_ asked: DaemonWireEnvelope) -> DaemonWireEnvelope? {
      if asked.kind == .hello {
        return .helloResponse(selectedVersion: 2, capabilities: ["relay.v1"])
      }
      guard let id = asked.requestID else { return nil }
      switch asked.command {
      case .openProject(let path)? where path.hasSuffix("/second"):
        while secondProject == .blocks { usleep(20_000) }
        switch secondProject {
        case .isMissing: return nil
        case .isRefused:
          lock.withLock { refused += 1 }
          return .error(id: id, code: "request_failed", message: "not here")
        case .opens, .blocks:
          return .response(
            id: id, event: .graphChanged(LoopGraph(project: ProjectRef(path: path, name: "b"))))
        }
      case .openProject(let path)? where path.hasSuffix("/third"):
        return isThirdMissing
          ? nil
          : .response(
            id: id, event: .graphChanged(LoopGraph(project: ProjectRef(path: path, name: "c"))))
      case .openProject?:
        var graph = LoopGraph(project: ProjectRef(path: folder, name: "app"), nodes: [loop])
        graph.mailroom = room
        return .response(id: id, event: .graphChanged(graph.wireSnapshot()))
      case .mailbox(_, let query)?:
        let isDropped = lock.withLock {
          self.asked += 1
          mailLeftToDrop -= 1
          return mailLeftToDrop >= 0
        }
        // Late enough for the Mac to have called the host connected.
        if isDropped { usleep(500_000) }
        if isDropped { return .error(id: id, code: "request_failed", message: "not now") }
        let mailbox = Mailroom.serve(query, from: room) { _ in nil }
        return .response(id: id, event: .mailbox(projectPath: folder, mailbox: mailbox))
      default:
        return .response(id: id, event: .recentProjectsListed([]))
      }
    }
  }

  /// The app, with the Mac's daemon behind it.
  private final class App {
    let store: StoreOf<AppFeature>
    let window: Window
    private let path: String
    private let requests = LockIsolated(0)
    private var pump: Task<Void, Never>?

    init(_ mac: Mac) async {
      let (registry, path) = (mac.registry, mac.remote)
      let window = await mac.window()
      self.window = window
      self.path = path
      store = Store(initialState: AppFeature.State()) {
        AppFeature()
      } withDependencies: { [requests] in
        $0.orchestratorClient.send = { command in
          if case .mailbox = command { requests.withValue { $0 += 1 } }
          await registry.handle(command, connectionID: window.id)
        }
        $0.gitClient.listWorktrees = { _ in [] }
        $0.gitClient.inspectWorktrees = { _ in [] }
        $0.terminalLayoutStore = TerminalLayoutStore(
          baseDirectory: mac.rig.directory.appendingPathComponent("layouts", isDirectory: true))
      }
      pump = Task { [store] in
        var seen = 0
        while !Task.isCancelled {
          for event in await window.events.dropFirst(seen) {
            seen += 1
            store.send(.daemonEvent(event))
          }
          try? await Task.sleep(for: .milliseconds(10))
        }
      }
      let changes = [ClientCapability.nodesChanged.rawValue]
      await registry.handle(.announce(capabilities: changes), connectionID: window.id)
      await registry.handle(.restoreOpenProjects, connectionID: window.id)
    }

    deinit { pump?.cancel() }

    var asked: Int { requests.value }
    var graph: LoopGraph? { store.withState { $0.projects[id: path]?.graph } }
    var workspace: LoopGraph? { store.withState { $0.openLoop?.graph } }

    /// Requests for posts that came back, with them or with a reason.
    func returned() async -> Int {
      await window.events.filter {
        switch $0 {
        case .mailbox, .errorOccurred: true
        default: false
        }
      }.count
    }

    func openWorkspace(_ node: UUID) {
      store.send(.projects(.element(id: path, action: .nodeTapped(node))))
    }
  }

  private func withHost(
    _ body: (Mac, Host) async throws -> Void
  ) async throws {
    try await withMac { mac in
      try mac.rig.list.add(
        macName: RemoteProjectLocation(host: mac.rig.location.host, remotePath: "/srv/second")
          .projectPath)
      let rig = mac.rig
      await mac.registry.setHostLinkMaker { self.link(rig, supplier: $1, open: .seconds(20)) }
      let host = Host(rig)
      host.post("claiming #12")
      try await body(mac, host)
    }
  }

  /// The app as it is when the host has a new post, `A` is open again and `B` is not. A fresh
  /// launch sees `A` for the first time then.
  private func start(
    _ mac: Mac, _ host: Host, isRunning: Bool, second: Host.Second
  ) async throws -> (App, ScriptedDaemon) {
    guard isRunning else {
      host.post("done with #12")
      host.secondProject = second
      let daemon = try host.daemon(mac.rig)
      return (await App(mac), daemon)
    }
    let before = try host.daemon(mac.rig)
    let app = await App(mac)
    await settle { app.graph?.mailroom == host.room }
    app.openWorkspace(host.loop.id)
    #expect(app.workspace?.mailroom == host.room)
    before.stop()
    host.post("done with #12")
    host.secondProject = second
    return (app, try host.daemon(mac.rig))
  }

  private func shows(_ app: App, _ host: Host) -> Bool {
    guard let graph = app.graph, graph.nodes[id: host.loop.id] != nil else { return false }
    if app.workspace == nil { app.openWorkspace(host.loop.id) }
    return graph.mailroom == host.room && app.workspace?.mailroom == host.room
      && graph.mailroomDigest == MailroomDigest(of: host.room)
      && MailroomPresentation.unreadCount(graph: app.workspace ?? graph, seenPostID: 1)
        == host.room.count - 1
  }

  /// `B` opens only after the request for the posts of `A` has come back, and nothing more is
  /// heard of `A`.
  @Test(arguments: [true, false])
  func theBoardArrivesThoughItsRequestCameBackEmpty(isRunning: Bool) async throws {
    try await withHost { mac, host in
      let (app, daemon) = try await start(mac, host, isRunning: isRunning, second: .blocks)
      defer { daemon.stop() }
      let before = isRunning ? 1 : 0
      await settle { app.asked > before }
      await settle { await app.returned() > before }
      #expect(!shows(app, host))
      host.secondProject = .opens
      await settle { shows(app, host) }
      let asked = app.asked
      try await Task.sleep(for: .seconds(1))
      #expect(app.asked == asked)
    }
  }

  @Test(arguments: [true, false])
  func aSecondProjectThatIsStillOpeningDelaysNothing(isRunning: Bool) async throws {
    try await withHost { mac, host in
      let (app, daemon) = try await start(mac, host, isRunning: isRunning, second: .isMissing)
      defer { daemon.stop() }
      await settle { shows(app, host) }
      #expect(await app.window.errors.isEmpty)
      // Anything but a request for posts still waits until every project is open.
      let edit = await mac.registry.apply(
        create(UUID(), in: mac.remote), connectionID: app.window.id)
      #expect(edit?.error?.hasPrefix("not done") == true)
    }
  }

  /// `B` was open on the connection before this one, and that does not count any more.
  @Test func aSecondProjectThatIsRefusedDelaysNothingAndIsNotAsked() async throws {
    try await withHost { mac, host in
      let box = mac.rig.location.host
      let second = RemoteProjectLocation(host: box, remotePath: "/srv/second").projectPath
      try mac.rig.list.add(
        macName: RemoteProjectLocation(host: box, remotePath: "/srv/third").projectPath)
      func askForSecond(_ app: App) async -> String? {
        let query = MailboxQuery(selection: .board, fullBodies: true)
        return await mac.registry.apply(
          .mailbox(projectPath: second, query: query), connectionID: app.window.id)?.error
      }
      let before = try host.daemon(mac.rig)
      let app = await App(mac)
      await settle { await askForSecond(app) == nil }
      before.stop()
      host.post("done with #12")
      host.secondProject = .isRefused
      host.isThirdMissing = true
      let daemon = try host.daemon(mac.rig)
      defer { daemon.stop() }
      await settle { shows(app, host) }
      await settle { host.refusals > 0 }

      let asked = host.mailRequests
      for _ in 0..<5 {
        #expect(await askForSecond(app)?.hasPrefix("not done") == true)
        try await Task.sleep(for: .milliseconds(100))
      }
      #expect(host.mailRequests == asked)
    }
  }

  @Test func aRequestThatFailsOnceTheHostIsConnectedIsMadeAgain() async throws {
    try await withHost { mac, host in
      host.dropMail(1)
      let (app, daemon) = try await start(mac, host, isRunning: false, second: .blocks)
      defer { daemon.stop() }
      await settle { app.asked == 1 }
      host.secondProject = .opens
      await settle { shows(app, host) }
      #expect(host.mailRequests == 2)
    }
  }

  /// A host that cannot give the posts is not asked for them again and again.
  @Test func aHostThatRefusesThePostsIsAskedOnce() async throws {
    try await withHost { mac, host in
      host.dropMail(1_000)
      let (app, daemon) = try await start(mac, host, isRunning: false, second: .opens)
      defer { daemon.stop() }
      await settle { host.mailRequests > 0 }
      try await Task.sleep(for: .seconds(2))
      #expect(host.mailRequests <= 2)
      _ = app
    }
  }
}
