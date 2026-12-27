import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// A project whose open never answers on a host that is otherwise well. The host's daemon
/// answers one connection's requests in turn, so whatever is sent after that open waits too.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HangingProjectTests: ProjectHubTesting {
  private struct Folder {
    let mac: String
    let host: String
  }

  private func add(_ name: String, to rig: LoopbackSSH) throws -> Folder {
    let folder = Folder(
      mac: "ssh://\(rig.location.host)\(rig.home)/\(name)", host: "\(rig.home)/\(name)")
    try FileManager.default.createDirectory(
      atPath: folder.host, withIntermediateDirectories: true)
    try rig.list.add(macName: folder.mac)
    return folder
  }

  private func refusal(_ link: HostLink, _ command: DaemonCommand) async -> String? {
    do {
      _ = try await link.send(command)
      return nil
    } catch HostLink.LinkError.refused(let reason) {
      return reason
    } catch {
      return "not refused: \(error)"
    }
  }

  @Test
  func theOthersConnectAndItJoinsWhenItAnswers() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let stuck = try add("stuck", to: rig)
      let last = try add("last", to: rig)
      let projects = HangingProjects(stuck.host)
      let daemon = try HostDaemon(rig, hanging: projects)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      #expect(await settles { await seen.joinedProjects == [last.mac] })
      #expect(await seen.refusedProjects == [stuck.mac])
      #expect(await seen.offline == 0)
      for path in [rig.location.projectPath, last.mac] {
        let node = UUID()
        _ = try await link.send(create(node, in: path))
        #expect(await settles { await seen.nodes(path).contains(node) })
      }
      let reason = await refusal(link, create(UUID(), in: stuck.mac))
      #expect(reason?.contains("does not answer for \(stuck.host)") == true)
      #expect(
        await link.relay(
          RelayedCommand(origin: "mac", projectPath: stuck.mac, command: .refreshUsage))
          == .retryLater(try #require(reason)))

      let before = await projects.opens
      await projects.answer(for: stuck.host)
      #expect(await settles { await seen.joinedProjects == [last.mac, stuck.mac] })
      let node = UUID()
      _ = try await link.send(create(node, in: stuck.mac))
      #expect(await settles { await seen.nodes(stuck.mac).contains(node) })
      let after = await projects.opens
      #expect(after == before.merging([stuck.host: 1], uniquingKeysWith: +))
      #expect(await settles { daemon.openConnections == 1 })
    }
  }

  @Test
  func aSlowOneJoinsLikeAnyOther() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let slow = try add("slow", to: rig)
      let last = try add("last", to: rig)
      let projects = HangingProjects(slow.host)
      let daemon = try HostDaemon(rig, hanging: projects)
      defer { daemon.stop() }
      await start(link)
      // The host has said hello on the second connection, and the limit is not over.
      try #require(await settles { daemon.connections.value == 2 })
      try await Task.sleep(for: .milliseconds(500))
      await projects.answer(for: slow.host)
      try #require(await settles { await link.state == .connected })
      let opens = await projects.opens
      #expect(opens == ["\(rig.home)/link": 1, slow.host: 1, last.host: 1])
      #expect(await seen.refusedProjects.isEmpty)
      #expect(await seen.offline == 0)
    }
  }

  @Test
  func aNewConnectionDoesNotWaitForItAgain() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let stuck = try add("stuck", to: rig)
      let projects = HangingProjects(stuck.host)
      let daemon = try HostDaemon(rig, hanging: projects)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await projects.opens[stuck.host] == 2 })

      kill(try #require(rig.sessions.last), SIGKILL)
      try #require(await settles { await seen.connected == 2 })
      // Once with the others, and one question on each connection after that.
      #expect(await settles { await projects.opens[stuck.host] == 3 })
      try await Task.sleep(for: .seconds(1))
      let opens = await projects.opens[stuck.host]
      #expect(opens == 3)
      #expect(daemon.openConnections == 2)
    }
  }

  @Test
  func aQuestionThatIsLostIsAskedAgain() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let stuck = try add("stuck", to: rig)
      let projects = HangingProjects(stuck.host)
      let daemon = try HostDaemon(rig, hanging: projects)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await projects.opens[stuck.host] == 2 })
      daemon.dropNewest()
      #expect(await settles { await projects.opens[stuck.host] == 3 })
      // Opening it on the connection itself would have cost that one by now.
      try await Task.sleep(for: Self.patient.open + .seconds(1))
      #expect(await seen.connected == 1)
      await projects.answer(for: stuck.host)
      #expect(await settles { await seen.joinedProjects == [stuck.mac] })
    }
  }

  @Test
  func aHostThatHangsAsAWholeIsNoticedAsBefore() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let hello = try JSONEncoder().encode(
        DaemonWireEnvelope.helloResponse(selectedVersion: 2, capabilities: ["relay.v1"]))
      let hellos = Counter()
      let daemon = try ScriptedDaemon(rig) { _, frame in
        guard let asked = try? JSONDecoder().decode(DaemonWireEnvelope.self, from: frame)
        else { return [] }
        if asked.kind == .hello {
          hellos.add()
          return hellos.value == 1 ? [hello] : []
        }
        guard case .announce? = asked.command, let id = asked.requestID,
          let done = try? JSONEncoder().encode(DaemonWireEnvelope.success(id: id))
        else { return [] }
        return [done]
      }
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { hellos.value == 1 })
      let started = ContinuousClock.now
      try #require(await settles { await isOffline(link, "did not answer in time") })
      #expect(ContinuousClock.now - started < Self.patient.open + .seconds(1))
      #expect(await seen.refusedProjects.isEmpty)
      #expect(await seen.connected == 0)
    }
  }

  @Test
  func onlyAFewAreAskedForAtOnceAndNoneAfterItLeftTheList() async throws {
    try await withLink(timing: Self.patient) { rig, link, seen in
      let stuck = try (0..<6).map { try add("stuck\($0)", to: rig) }
      let projects = HangingProjects(stuck.map(\.host))
      let daemon = try HostDaemon(rig, hanging: projects)
      defer { daemon.stop() }
      await start(link)
      try #require(await settles { await link.state == .connected })
      let most = 1 + HostLink.mostQuestions
      #expect(await settles { daemon.openConnections == most })
      #expect(await settles { await Set(seen.refusedProjects).count == HostLink.mostQuestions })
      try await Task.sleep(for: .seconds(1))
      // Twice the project before them, the first of them with it, and the questions.
      let opens = await projects.opens.values.reduce(0, +)
      #expect(opens == 3 + HostLink.mostQuestions)

      try rig.list.remove(macName: stuck[0].mac)
      await link.openNewProjects()
      #expect(await settles { await projects.opens[stuck[4].host] == 1 })
      #expect(await settles { daemon.openConnections == most })
      #expect(await projects.opens[stuck[5].host] == nil)
      await projects.answer(for: stuck[1].host)
      #expect(await settles { await projects.opens[stuck[5].host] == 1 })

      await link.stop()
      #expect(await settles { daemon.openConnections == 0 })
    }
  }

  @Test
  func mailForItWaitsAndArrivesOnceInOrder() async throws {
    try await withMac { mac in
      await mac.registry.setHostLinkMaker { link(mac.rig, supplier: $1, timing: Self.patient) }
      let stuck = try add("stuck", to: mac.rig)
      let projects = HangingProjects(stuck.host)
      let daemon = try HostDaemon(mac.rig, isServing: true, hanging: projects)
      defer { daemon.stop() }
      let window = await mac.window(restoring: true)
      try #require(
        await settles {
          await mac.registry.apply(create(UUID(), in: mac.remote), connectionID: window.id)?
            .succeeded == true
        })
      let edit = await mac.registry.apply(create(UUID(), in: stuck.mac), connectionID: window.id)
      #expect(edit?.error?.contains("does not answer for \(stuck.host)") == true)
      // It was never sent, so its sender must not be told that it may have been applied.
      #expect(edit?.isUnknown == false)

      let texts = ["one", "two", "three"]
      for text in texts {
        let kept = await mac.registry.apply(
          .graphCommand(
            projectPath: stuck.mac, command: .mailroomPost(text: text, topic: nil, from: nil)),
          connectionID: window.id)
        #expect(kept?.succeeded == true)
      }
      _ = await mac.registry.apply(
        .graphCommand(
          projectPath: mac.remote, command: .mailroomPost(text: "past it", topic: nil, from: nil)),
        connectionID: window.id)
      #expect(await room(mac.remote, mac, window) == ["past it"])

      await projects.answer(for: stuck.host)
      #expect(await settles { await room(stuck.mac, mac, window) == texts })
      try await Task.sleep(for: .seconds(1))
      #expect(await room(stuck.mac, mac, window) == texts)
    }
  }

  private func room(_ path: String, _ mac: Mac, _ window: Window) async -> [String] {
    let answer = await mac.registry.apply(
      .mailbox(projectPath: path, query: MailboxQuery(selection: .board)),
      connectionID: window.id)
    guard case .mailbox(path, let mailbox)? = answer?.response else { return [] }
    return mailbox.posts.map(\.body)
  }
}
