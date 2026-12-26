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
      await mac.registry.setHostLinkMaker { _ in throw CancellationError() }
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
}
