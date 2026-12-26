import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// Two hosts that reach each other only through the Mac, each over real ssh.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HostToHostTests: ProjectHubTesting {
  private struct Hosts {
    let mac: Mac
    let near: LoopbackSSH
    let far: LoopbackSSH
    let nearDaemon: HostDaemon
    /// What the near host's daemon sends with.
    let relay: HubRelay
    var farProject: String { far.location.projectPath }
    var farHost: String { DelegatedProjects.host(of: far.location) }
  }

  private func mark(_ rig: LoopbackSSH) throws {
    try Data().write(
      to: RemoteDaemons.hostMark(in: URL(fileURLWithPath: rig.home + "/.graphcode")))
  }

  private func withHosts(
    farIsHandedOver: Bool = true, _ body: (Hosts) async throws -> Void
  ) async throws {
    try await withMac { mac in
      let far = try LoopbackSSH()
      defer { far.stop() }
      let farProject = far.location.projectPath
      if farIsHandedOver { try mac.rig.list.add(macName: farProject) }
      ProjectPersistence(baseDirectory: mac.rig.directory)
        .recordOpened(ProjectRef(path: farProject, name: "far"))
      let near = mac.rig
      await mac.registry.setHostLinkMaker { location, _ in
        location.host == far.location.host ? link(far, from: near) : link(near)
      }
      try mark(near)
      try mark(far)
      let macDaemon = try HostDaemon(at: near.macSocket, registry: mac.registry, isServing: true)
      let nearDaemon = try HostDaemon(near, isServing: true)
      defer {
        nearDaemon.stop()
        macDaemon.stop()
      }
      _ = await mac.window(restoring: true)
      try #require(await settles { FileManager.default.fileExists(atPath: near.hubSocket) })
      // Until the Mac has been there once, a host does not know which folders are its own.
      let nearSupport = URL(fileURLWithPath: near.home + "/.graphcode")
      try #require(
        await settles { HubNames(directory: nearSupport).names.pairs.count == 1 })
      let hosts = Hosts(
        mac: mac, near: near, far: far, nearDaemon: nearDaemon,
        relay: HubRelay(socket: URL(fileURLWithPath: near.hubSocket)))
      try await body(hosts)
      try? mac.rig.list.remove(macName: farProject)
      await mac.registry.followHosts()
      #expect(await settles { far.clients().isEmpty })
    }
  }

  /// A loop on the near host, using its own machine's daemon.
  private func ask(_ hosts: Hosts, _ command: GraphCommand, in path: String) async throws
    -> DaemonEvent?
  {
    let client = try HostLinkConnection(socket: URL(fileURLWithPath: hosts.near.hostSocket))
    defer { client.close() }
    var last: DaemonEvent?
    for command in [
      DaemonCommand.openProject(path: path), .graphCommand(projectPath: path, command: command),
    ] {
      client.send(try JSONEncoder().encode(command)) { _ in }
      let data = await withDeadline(.seconds(10)) { try? await client.receive() } ?? nil
      last = data.flatMap { try? JSONDecoder().decode(DaemonEvent.self, from: $0) }
    }
    return last
  }

  private func post(_ text: String) -> GraphCommand {
    .mailroomPost(text: text, topic: nil, from: nil)
  }

  private func waitsFor(_ event: DaemonEvent?) -> String? {
    guard case .graphChanged(let graph)? = event else { return "no graph" }
    return graph.waitsForHost
  }

  private func room(_ daemon: HostDaemon, _ path: String) async -> [String] {
    let window = Window()
    await daemon.registry.addConnection(id: window.id, connection: window)
    _ = await daemon.registry.apply(.openProject(path: path), connectionID: window.id)
    let answer = await daemon.registry.apply(
      .mailbox(projectPath: path, query: MailboxQuery(selection: .board)),
      connectionID: window.id)
    await daemon.registry.removeConnection(window.id)
    guard case .mailbox(_, let mailbox)? = answer?.response else { return [] }
    return mailbox.posts.map(\.body)
  }

  private func connected(_ hosts: Hosts) async throws {
    try #require(
      await settles {
        let answer = await hosts.mac.registry.mailbox(of: hosts.farProject)
        return answer != nil
      })
  }

  @Test
  func aPostGoesFromOneHostToTheOther() async throws {
    try await withHosts { hosts in
      let far = try HostDaemon(hosts.far, isServing: true)
      defer { far.stop() }
      try await connected(hosts)

      #expect(waitsFor(try await ask(hosts, post("hello"), in: hosts.farProject)) == nil)

      #expect(await room(far, hosts.far.projectOnHost) == ["hello"])
    }
  }

  @Test
  func postsWaitOnTheMacForAHostThatIsAway() async throws {
    try await withHosts { hosts in
      for text in ["one", "two"] {
        let answer = try await ask(hosts, post(text), in: hosts.farProject)
        #expect(waitsFor(answer) == hosts.farHost)
      }
      let far = try HostDaemon(hosts.far, isServing: true)
      defer { far.stop() }
      #expect(
        await settles { await room(far, hosts.far.projectOnHost) == ["one", "two"] })
    }
  }

  /// The answer was lost, so the near host sends the same message again.
  @Test
  func aSecondCopyIsNotPostedTwice() async throws {
    try await withHosts { hosts in
      let far = try HostDaemon(hosts.far, isServing: true)
      defer { far.stop() }
      try await connected(hosts)
      let message = RelayedCommand(
        origin: "near", projectPath: hosts.farProject, command: post("once"))
      for _ in 0..<3 {
        let reply = await hosts.relay.relay(message).reply
        #expect(reply == .applied)
      }
      #expect(await room(far, hosts.far.projectOnHost) == ["once"])
    }
  }

  /// The Mac posted it, the answer was lost, and the project went to its host before the
  /// second copy came.
  @Test
  func aCopyFromBeforeTheHandoverIsNotPostedAgain() async throws {
    try await withHosts(farIsHandedOver: false) { hosts in
      _ = await hosts.mac.open(hosts.farProject, await hosts.mac.window(restoring: true))
      let message = RelayedCommand(
        origin: "near", projectPath: hosts.farProject, command: post("once"))
      #expect(await hosts.relay.relay(message).reply == .applied)

      try hosts.mac.rig.list.add(macName: hosts.farProject)
      await hosts.mac.registry.followHosts()
      let far = try HostDaemon(hosts.far, isServing: true)
      defer { far.stop() }
      try await connected(hosts)

      #expect(await hosts.relay.relay(message).reply == .applied)
      try await Task.sleep(for: .seconds(1))
      #expect(await room(far, hosts.far.projectOnHost).isEmpty)
    }
  }

  @Test
  func aMessageThatPassedTooManyMachinesIsRefused() async throws {
    try await withHosts { hosts in
      let message = RelayedCommand(
        origin: "near", hops: 2, projectPath: hosts.farProject, command: post("round"))
      guard case .refused(let reason) = await hosts.relay.relay(message).reply else {
        Issue.record("not refused")
        return
      }
      #expect(reason.contains("the limit is 2"))
    }
  }

  @Test
  func aMessageToALoopThatIsGoneComesBackToItsSender() async throws {
    try await withHosts { hosts in
      let sender = UUID()
      let nearProject = hosts.near.projectOnHost
      try await hosts.nearDaemon.applyLocally(draft(sender), in: nearProject)
      // The Mac finds the sender in the graph its host sent.
      let window = await hosts.mac.window()
      _ = await hosts.mac.open(hosts.mac.remote, window)
      try #require(await settles { await window.nodes(hosts.mac.remote).contains(sender) })
      let lost = GraphCommand.messageNode(
        UUID(), text: "anyone", from: sender, followUp: nil)
      #expect(waitsFor(try await ask(hosts, lost, in: hosts.farProject)) == hosts.farHost)

      let far = try HostDaemon(hosts.far, isServing: true)
      defer { far.stop() }

      #expect(
        await settles {
          await room(hosts.nearDaemon, nearProject).contains { $0.contains("was not delivered") }
        })
    }
  }

  @Test(arguments: [true, false])
  func aSpawnFromTheGlobalGraphReachesTheHost(isThere: Bool) async throws {
    try await withHosts { hosts in
      let far = isThere ? try HostDaemon(hosts.far, isServing: true) : nil
      defer { far?.stop() }
      if isThere { try await connected(hosts) }
      let window = await hosts.mac.window()
      let global = LoopGraphScope.globalPath
      _ = await hosts.mac.open(global, window)
      let (first, template) = (UUID(), UUID())
      for command in [
        GraphCommand.createNode(
          NodeDraft(
            id: first, title: "First", loopType: .goalBased, goal: GoalSpec(summary: "done"))),
        .createNode(
          NodeDraft(
            id: template, title: "Look", loopType: .timeBased, triggerPrompt: "/loop 1h Look")),
        .createEdge(
          from: first, to: template,
          spec: EdgeSpec(kind: .spawn, spawnTargetProjectPath: hosts.farProject)),
        .completeNode(first, result: "done", from: first),
      ] {
        let answer = await hosts.mac.registry.apply(
          .graphCommand(projectPath: global, command: command), connectionID: window.id)
        #expect(answer?.error == nil)
      }
      guard let far else {
        let told = await settles {
          await hosts.mac.registry.mailbox(of: global)?.posts.contains {
            $0.body.contains("Look") && $0.body.contains(hosts.farProject)
          } == true
        }
        #expect(told)
        return
      }
      let watcher = Window()
      await far.registry.addConnection(id: watcher.id, connection: watcher)
      #expect(
        await settles {
          _ = await far.registry.apply(
            .openProject(path: hosts.far.projectOnHost), connectionID: watcher.id)
          return await watcher.nodes(hosts.far.projectOnHost).count == 1
        })
    }
  }
}

extension ProjectRegistry {
  /// The mail of a project, or `nil` when its host does not answer.
  fileprivate func mailbox(of path: String) async -> Mailbox? {
    let window = Window()
    await addConnection(id: window.id, connection: window)
    let answer = await apply(
      .mailbox(projectPath: path, query: MailboxQuery(selection: .board)), connectionID: window.id)
    await removeConnection(window.id)
    guard case .mailbox(_, let mailbox)? = answer?.response else { return nil }
    return mailbox
  }
}
