import Darwin
import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// Commands from the Mac's clients to a project its host owns.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct ProjectHubCommandTests: ProjectHubTesting {
  private func post(_ text: String, in path: String) -> DaemonCommand {
    .graphCommand(projectPath: path, command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  private func waitsFor(_ event: DaemonEvent?) -> String? {
    guard case .graphChanged(let graph)? = event else { return nil }
    return graph.waitsForHost
  }

  private func connected(_ mac: Mac, _ window: Window) async throws {
    let probe = UUID()
    try #require(
      await settles {
        await mac.registry.apply(create(probe, in: mac.remote), connectionID: window.id)?
          .succeeded == true
      })
  }

  /// The room as the host has it, read through the Mac.
  private func room(_ mac: Mac, _ window: Window) async -> [String] {
    let answer = await mac.registry.apply(
      .mailbox(projectPath: mac.remote, query: MailboxQuery(selection: .board)),
      connectionID: window.id)
    guard case .mailbox(mac.remote, let mailbox)? = answer?.response else { return [] }
    return mailbox.posts.map(\.body)
  }

  @Test
  func aCommandRunsOnTheHostAndItsAnswerShowsIt() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      try await connected(mac, window)

      let made = UUID()
      let answer = await mac.registry.apply(create(made, in: mac.remote), connectionID: window.id)

      guard case .graphChanged(let graph)? = answer?.response else {
        Issue.record("no graph in the answer: \(answer?.error ?? "nothing")")
        return
      }
      #expect(graph.project.path == mac.remote)
      #expect(graph.nodes.contains { $0.id == made })
      let arrived = await mac.registry.apply(post("hello", in: mac.remote), connectionID: window.id)
      #expect(arrived?.succeeded == true)
      #expect(waitsFor(arrived?.response) == nil)
      #expect(mac.launches.value == 0)
    }
  }

  @Test
  func anEditIsRefusedWhileTheHostIsAwayAndAPostWaits() async throws {
    try await withMac { mac in
      let window = await mac.window(restoring: true)
      let started = ContinuousClock.now
      let edit = await mac.registry.apply(create(UUID(), in: mac.remote), connectionID: window.id)
      #expect(edit?.error?.contains("is offline") == true)
      #expect(edit?.error?.contains(mac.rig.location.host) == true)
      for text in ["one", "two", "three"] {
        let kept = await mac.registry.apply(post(text, in: mac.remote), connectionID: window.id)
        #expect(kept?.succeeded == true)
        #expect(waitsFor(kept?.response) == DelegatedProjects.host(of: mac.rig.location))
      }
      #expect(ContinuousClock.now - started < .seconds(3))

      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      try await connected(mac, window)

      #expect(await settles { await room(mac, window) == ["one", "two", "three"] })
    }
  }

  @Test
  func whatWaitsOutlivesTheMacsDaemon() async throws {
    try await withMac { mac in
      // A daemon that died holds no tunnel, and this one is still in memory.
      await mac.registry.setHostLinkMaker { _, _ in throw CancellationError() }
      let window = await mac.window(restoring: true)
      _ = await mac.registry.apply(post("kept", in: mac.remote), connectionID: window.id)

      let next = Mac(
        rig: mac.rig, registry: await registry(mac.rig, mac.launches), launches: mac.launches)
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let second = await next.window(restoring: true)

      #expect(await settles { await room(next, second) == ["kept"] })
      await stop(mac.rig, next.registry)
    }
  }

  @Test
  func aMessageTheHostWillNeverTakeComesBackAsAnError() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      try await connected(mac, window)

      await mac.registry.handle(
        .graphCommand(
          projectPath: mac.remote,
          command: .messageNode(UUID(), text: "anyone there", from: nil, followUp: nil)),
        connectionID: window.id)

      #expect(await settles { await !window.errors.isEmpty })
    }
  }

  /// The last one must not overtake what the same client sent while it was still there.
  @Test
  func whatAWindowSentBeforeItWentReachesTheHostInOrder() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      let reader = await mac.window(restoring: true)
      try await connected(mac, window)

      let texts = (0..<20).map(String.init)
      for text in texts.dropLast() {
        await mac.registry.handle(post(text, in: mac.remote), connectionID: window.id)
      }
      await mac.registry.removeConnection(window.id)
      await mac.registry.handle(post(texts[19], in: mac.remote), connectionID: window.id)

      #expect(await settles { await room(mac, reader).count == texts.count })
      #expect(await room(mac, reader) == texts)
    }
  }

  @Test
  func aHostThatHangsDoesNotHoldUpALocalProject() async throws {
    try await withMac { mac in
      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      try await connected(mac, window)
      let folder = mac.rig.directory.appendingPathComponent("local", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let local = ProjectRegistry.canonicalize(folder.path)
      _ = await mac.open(local, window)
      kill(try #require(mac.rig.sessions.last), SIGSTOP)

      let started = ContinuousClock.now
      await mac.registry.handle(create(UUID(), in: mac.remote), connectionID: window.id)
      let made = UUID()
      await mac.registry.handle(create(made, in: local), connectionID: window.id)

      #expect(await window.nodes(local) == [made])
      #expect(ContinuousClock.now - started < .seconds(1))
      #expect(await settles { await !window.errors.isEmpty })
    }
  }

  @Test(arguments: [false, true])
  func whatAHostMayHaveDoneIsToldApartFromWhatItWasNotAsked(isRead: Bool) async throws {
    try await withMac { mac in
      let window = await mac.window(restoring: true)
      let command =
        isRead
        ? DaemonCommand.mailbox(
          projectPath: mac.remote, query: MailboxQuery(selection: .board))
        : create(UUID(), in: mac.remote)
      func ask() async -> [OwnReply] {
        let id = UUID()
        await mac.registry.handle(command, connectionID: window.id, replyID: id)
        _ = await settles { await !window.replies(to: id).isEmpty }
        return await window.replies(to: id)
      }
      let away = await ask()
      #expect(away.count == 1 && away.first?.reason?.contains("is offline") == true, "\(away)")
      #expect(away.first?.isUnknown == false)

      let daemon = try HostDaemon(mac.rig, isServing: true)
      defer { daemon.stop() }
      try await connected(mac, window)
      kill(try #require(mac.rig.sessions.last), SIGSTOP)
      let silent = await ask()
      #expect(silent.count == 1 && silent.first?.isUnknown == true, "\(silent)")
    }
  }

  /// The CLI reads one frame after its command. A change by someone else, just before the
  /// host refuses, must not look like success.
  @Test
  func aRefusalIsReadBeforeTheGraphThatWasHeldBack() async throws {
    try await withMac { mac in
      let folder = mac.rig.projectOnHost
      let host = try ScriptedDaemon(mac.rig) { _, frame in
        guard let asked = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: frame)
        else { return [] }
        var graph = LoopGraph(project: ProjectRef(path: folder, name: "app"))
        let answers: [DaemonWireEnvelope]
        switch asked.command {
        case nil where asked.kind == .hello:
          answers = [.helloResponse(selectedVersion: 2, capabilities: ["relay.v1"])]
        case .openProject?:
          graph.revision = 1
          answers = [.response(id: asked.requestID!, event: .graphChanged(graph))]
        case .graphCommand?:
          graph.revision = 2
          graph.nodes = [LoopNode(title: "Other", loopType: .turnBased, checkDescription: "?")]
          answers = [
            .event(sequence: 1, event: .graphChanged(graph)),
            .error(id: asked.requestID!, code: "command_rejected", message: "no such loop"),
          ]
        default:
          answers =
            asked.requestID.map { [.response(id: $0, event: .recentProjectsListed([]))] } ?? []
        }
        return answers.compactMap { try? JSONEncoder().encode($0) }
      }
      defer { host.stop() }
      let window = await mac.window(restoring: true)
      _ = await mac.open(mac.remote, window)
      try #require(await settles { await window.graphs(mac.remote).contains { $0.revision != 0 } })
      let before = await window.events.count

      await mac.registry.handle(
        .graphCommand(projectPath: mac.remote, command: .restartSessions), connectionID: window.id)

      try #require(await settles { await window.events.count == before + 2 })
      let last = await window.events.suffix(2)
      guard case .errorOccurred(let text)? = last.first else {
        Issue.record("read first: \(String(describing: last.first))")
        return
      }
      #expect(text.contains("no such loop"))
      #expect(await window.graphs(mac.remote).last?.nodes.first?.title == "Other")
    }
  }
}
