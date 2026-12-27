import Darwin
import Foundation
import MailroomKit
import Testing

@testable import GraphcodeKit

/// What a loop on a host reaches through the Mac, with a real daemon session on both sides
/// and real ssh between them.
@Suite(.serialized, .enabled(if: LoopbackSSH.isAvailable), .timeLimit(.minutes(3)))
struct HubPassageTests: ProjectHubTesting {
  /// A loop's `graphcode`: one v1 connection to the daemon on its own machine.
  private final class Loop {
    private let connection: HostLinkConnection

    init(_ rig: LoopbackSSH) throws {
      connection = try HostLinkConnection(socket: URL(fileURLWithPath: rig.hostSocket))
    }

    deinit { connection.close() }

    /// Whether the daemon said that this open is done. Its graph comes a moment before that,
    /// and a Mac that stops in between leaves the open without an answer.
    func open(_ path: String) async -> Bool {
      let id = UUID()
      let command = CommandFrame(.openProject(path: path), replyID: id)
      guard let frame = try? JSONEncoder().encode(command) else { return false }
      connection.send(frame) { _ in }
      let connection = self.connection
      return await withDeadline(.seconds(10)) {
        while let data = try? await connection.receive() {
          let event = try? JSONDecoder().decode(DaemonEvent.self, from: data)
          if case .reply(id, let reply) = event, reply != .received {
            return reply == .accepted(waitsForHost: nil)
          }
        }
        return false
      } ?? false
    }

    /// The first graph, mail, list or error after it, within the 10 seconds a client reads.
    func ask(_ command: DaemonCommand) async -> DaemonEvent? {
      guard let frame = try? JSONEncoder().encode(command) else { return nil }
      connection.send(frame) { _ in }
      let connection = self.connection
      return await withDeadline(.seconds(10)) { () -> DaemonEvent? in
        while let data = try? await connection.receive() {
          let event = try? JSONDecoder().decode(DaemonEvent.self, from: data)
          switch event {
          case .graphChanged, .errorOccurred, .mailbox, .recentProjectsListed: return event
          default: continue
          }
        }
        return nil
      } ?? nil
    }
  }

  private struct Machines {
    let mac: Mac
    let host: HostDaemon
    let rig: LoopbackSSH
    /// On the host, and still the Mac's.
    let other: String
    let otherFolder: String
    let macDaemon: HostDaemon
  }

  private func hostDirectory(_ rig: LoopbackSSH) -> URL {
    URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true)
  }

  private func withMachines(_ body: (Machines) async throws -> Void) async throws {
    try await withMac { mac in
      let rig = mac.rig
      try Data().write(to: RemoteDaemons.hostMark(in: hostDirectory(rig)))
      let folder = rig.home + "/other"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      let other = "ssh://\(rig.location.host)\(folder)"
      let macDaemon = try HostDaemon(at: rig.macSocket, registry: mac.registry, isServing: true)
      let host = try HostDaemon(rig, isServing: true)
      defer {
        host.stop()
        macDaemon.stop()
      }
      let window = await mac.window(restoring: true)
      _ = await mac.open(other, window)
      try #require(await settles { FileManager.default.fileExists(atPath: rig.hubSocket) })
      try #require(
        await settles { HubNames(directory: hostDirectory(rig)).names.pairs.count == 1 })
      try await body(
        Machines(
          mac: mac, host: host, rig: rig, other: other, otherFolder: folder, macDaemon: macDaemon))
    }
  }

  private func post(_ text: String, in path: String) -> DaemonCommand {
    .graphCommand(projectPath: path, command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  private func room(_ mac: Mac, _ path: String) async -> [String] {
    let window = await mac.window()
    _ = await mac.open(path, window)
    let answer = await mac.registry.apply(
      .mailbox(projectPath: path, query: MailboxQuery(selection: .board)), connectionID: window.id)
    await mac.registry.removeConnection(window.id)
    guard case .mailbox(_, let mailbox)? = answer?.response else { return [] }
    return mailbox.posts.map(\.body)
  }

  private func isGraph(_ event: DaemonEvent?, of path: String, with node: UUID? = nil) -> Bool {
    guard case .graphChanged(let graph)? = event else { return false }
    return graph.project.path == path && node.map { graph.nodes[id: $0] != nil } != false
  }

  private func waitsFor(_ event: DaemonEvent?) -> String? {
    guard case .graphChanged(let graph)? = event else { return nil }
    return graph.waitsForHost
  }

  private func isError(_ event: DaemonEvent?, _ words: String) -> Bool {
    guard case .errorOccurred(let text)? = event else { return false }
    return text.contains(words)
  }

  /// A project in a folder of the Mac, by the name it has there.
  private func folderOfTheMac(_ both: Machines) async throws -> String {
    let folder = both.rig.directory.appendingPathComponent("mac-folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let path = ProjectRegistry.canonicalize(folder.path)
    _ = await both.mac.open(path, await both.mac.window(restoring: true))
    return path
  }

  private func macKnows(_ both: Machines) -> Set<String> {
    Set(ProjectPersistence(baseDirectory: both.rig.directory).loadRecentProjects().map(\.path))
  }

  @Test
  func aLoopWorksOnAFolderOfTheMac() async throws {
    try await withMachines { both in
      let path = try await folderOfTheMac(both)
      let loop = try Loop(both.rig)
      #expect(isGraph(await loop.ask(.openProject(path: path)), of: path))
      let made = UUID()
      #expect(isGraph(await loop.ask(create(made, in: path)), of: path, with: made))
      let posted = await loop.ask(post("hello", in: path))
      #expect(isGraph(posted, of: path))
      #expect(waitsFor(posted) == nil)
      #expect(await room(both.mac, path) == ["hello"])
      let here = ProjectPersistence(baseDirectory: hostDirectory(both.rig)).loadOpenProjects()
      #expect(here == [both.rig.projectOnHost])
    }
  }

  @Test
  func mailForAFolderOfTheMacWaitsWhileItIsAway() async throws {
    try await withMachines { both in
      let path = try await folderOfTheMac(both)
      #expect(isGraph(await (try Loop(both.rig)).ask(.openProject(path: path)), of: path))
      both.macDaemon.stop()

      let loop = try Loop(both.rig)
      guard case .graphChanged(let graph)? = await loop.ask(.openProject(path: path)) else {
        Issue.record("a project seen before did not open")
        return
      }
      #expect(graph.project.name.contains("not connected"))
      #expect(waitsFor(await loop.ask(post("later", in: path))) == "the Mac")
      let edit = await loop.ask(create(UUID(), in: path))
      #expect(isError(edit, "is not connected") || isError(edit, "did not answer"))

      let back = try HostDaemon(
        at: both.rig.macSocket, registry: both.mac.registry, isServing: true)
      defer { back.stop() }
      await both.host.registry.recoverSessions()
      #expect(await settles { await room(both.mac, path) == ["later"] })
    }
  }

  @Test
  func aFolderTheMacDoesNotListIsNeverPassedOn() async throws {
    try await withMachines { both in
      let path = try await folderOfTheMac(both)
      try FileManager.default.createDirectory(
        atPath: path + "/inside", withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(
        atPath: path + "-link", withDestinationPath: path)
      let before = macKnows(both)
      for stray in [path + "/inside", path + "-link", path + "-2"] {
        let answer = await (try Loop(both.rig)).ask(.openProject(path: stray))
        #expect(isError(answer, "knows no project"), "\(stray)")
      }
      #expect(macKnows(both) == before)
    }
  }

  @Test
  func aProjectOfTheHostWinsOverAFolderOfTheMacWithItsName() async throws {
    try await withMachines { both in
      let path = both.rig.projectOnHost
      _ = await both.mac.open(path, await both.mac.window(restoring: true))
      #expect(macKnows(both).contains(path))
      let loop = try Loop(both.rig)
      _ = await loop.ask(.openProject(path: path))
      #expect(waitsFor(await loop.ask(post("mine", in: path))) == nil)
      #expect(await room(both.mac, path).isEmpty)
    }
  }

  @Test
  func whatALoopSentBeforeItHungUpReachesTheMac() async throws {
    try await withMachines { both in
      let path = try await folderOfTheMac(both)
      let gone = UUID()
      await both.host.registry.handle(post("sent and gone", in: path), connectionID: gone)
      #expect(await settles { await room(both.mac, path) == ["sent and gone"] })
    }
  }

  /// Opening creates, and the list the host remembers may be older than the Mac's.
  @Test
  func anOldListDoesNotBringAForgottenFolderBack() async throws {
    try await withMachines { both in
      let path = try await folderOfTheMac(both)
      #expect(isGraph(await (try Loop(both.rig)).ask(.openProject(path: path)), of: path))
      let window = await both.mac.window(restoring: true)
      let session = try #require(both.rig.sessions.last)
      kill(session, SIGSTOP)
      defer { kill(session, SIGCONT) }
      await both.mac.registry.handle(.forgetProject(path: path), connectionID: window.id)
      #expect(!macKnows(both).contains(path))

      guard
        case .graphChanged(let graph)? = await (try Loop(both.rig)).ask(.openProject(path: path))
      else {
        Issue.record("the last known graph was not shown")
        return
      }
      #expect(graph.project.name.contains("not connected"))
      kill(session, SIGCONT)
      try await Task.sleep(for: .seconds(2))
      #expect(!macKnows(both).contains(path))
    }
  }

}

extension HubPassageTests {
  @Test(arguments: ["graphcode://global", "the Mac's name", "the folder", "a link to it"])
  func aLoopWorksOnWhatTheMacOwns(spelling: String) async throws {
    try await withMachines { both in
      let (named, path) =
        switch spelling {
        case "the folder": (both.otherFolder, both.other)
        case "a link to it": (both.rig.home + "/other-link", both.other)
        case "the Mac's name": (both.other, both.other)
        default: (spelling, spelling)
        }
      try FileManager.default.createSymbolicLink(
        atPath: both.rig.home + "/other-link", withDestinationPath: both.otherFolder)
      let loop = try Loop(both.rig)
      #expect(isGraph(await loop.ask(.openProject(path: named)), of: path))

      let made = UUID()
      #expect(isGraph(await loop.ask(create(made, in: named)), of: path, with: made))

      let posted = await loop.ask(post("hello", in: named))
      #expect(isGraph(posted, of: path))
      #expect(waitsFor(posted) == nil)
      #expect(await room(both.mac, path) == ["hello"])
      let mail = await loop.ask(
        .mailbox(projectPath: named, query: MailboxQuery(selection: .board)))
      guard case .mailbox(path, let mailbox)? = mail else {
        Issue.record("no mail: \(String(describing: mail))")
        return
      }
      #expect(mailbox.posts.map(\.body) == ["hello"])
    }
  }

  @Test
  func itsOwnProjectNeverLeavesTheHost() async throws {
    try await withMachines { both in
      let before = both.macDaemon.commands
      let loop = try Loop(both.rig)
      let made = UUID()
      _ = await loop.ask(.openProject(path: both.rig.projectOnHost))
      let answer = await loop.ask(create(made, in: both.rig.projectOnHost))
      #expect(isGraph(answer, of: both.rig.projectOnHost, with: made))
      #expect(both.macDaemon.commands == before)
    }
  }

  @Test
  func postsWaitForTheMacAndArriveOnceInOrder() async throws {
    try await withMachines { both in
      _ = await (try Loop(both.rig)).ask(.openProject(path: both.other))
      both.macDaemon.stop()

      for text in ["one", "two"] {
        let loop = try Loop(both.rig)
        let opened = await loop.ask(.openProject(path: both.other))
        guard case .graphChanged(let graph)? = opened else {
          Issue.record("a project seen before did not open: \(String(describing: opened))")
          return
        }
        #expect(graph.project.name.contains("not connected"))
        let started = ContinuousClock.now
        let posted = await loop.ask(post(text, in: both.other))
        #expect(isGraph(posted, of: both.other))
        #expect(waitsFor(posted) == "the Mac")
        #expect(ContinuousClock.now - started < .seconds(3))
        let edit = await loop.ask(create(UUID(), in: both.other))
        #expect(isError(edit, "is not connected") || isError(edit, "did not answer"))
      }
      #expect(await room(both.mac, both.other).isEmpty)

      let back = try HostDaemon(
        at: both.rig.macSocket, registry: both.mac.registry, isServing: true)
      defer { back.stop() }
      await both.host.registry.recoverSessions()
      #expect(await settles { await room(both.mac, both.other) == ["one", "two"] })
      await both.host.registry.recoverSessions()
      try await Task.sleep(for: .seconds(1))
      #expect(await room(both.mac, both.other) == ["one", "two"])
    }
  }

  /// Nothing here ever opened the project or asked for the list.
  @Test
  func aFirstPostWaitsForAMacThatIsAway() async throws {
    try await withMachines { both in
      let known = hostDirectory(both.rig).appendingPathComponent("hub-recents.json")
      await both.host.registry.recoverSessions()
      _ = await settles { FileManager.default.fileExists(atPath: known.path) }
      both.macDaemon.stop()

      let loop = try Loop(both.rig)
      #expect(isGraph(await loop.ask(.openProject(path: both.other)), of: both.other))
      #expect(waitsFor(await loop.ask(post("first", in: both.other))) == "the Mac")

      let back = try HostDaemon(
        at: both.rig.macSocket, registry: both.mac.registry, isServing: true)
      defer { back.stop() }
      await both.host.registry.recoverSessions()
      #expect(await settles { await room(both.mac, both.other) == ["first"] })
    }
  }

  private func replies(
    _ registry: ProjectRegistry, _ window: Window, _ command: DaemonCommand
  ) async -> [OwnReply] {
    let id = UUID()
    await registry.handle(command, connectionID: window.id, replyID: id)
    // On the Mac a command for a host runs apart from the client's others.
    _ = await settles { await window.replies(to: id).contains { $0 != .received } }
    return await window.replies(to: id)
  }

  private func memo(_ node: UUID, in path: String) -> DaemonCommand {
    .graphCommand(projectPath: path, command: .memoNode(node, text: "x", from: nil))
  }

  /// Both ways: the Mac's project asked for on the host, and the host's on the Mac.
  @Test
  func aCommandThatGoesToTheOtherMachineIsAnsweredOnceToo() async throws {
    try await withMachines { both in
      let missing = UUID()
      let accepted = OwnReply.accepted(waitsForHost: nil)
      let hub = await both.host.registry
      let loop = Window()
      await hub.addConnection(id: loop.id, connection: loop)
      #expect(await replies(hub, loop, .openProject(path: both.other)) == [.received, accepted])
      let window = await both.mac.window()
      #expect(
        await replies(both.mac.registry, window, .openProject(path: both.mac.remote))
          == [.received, accepted])
      for (registry, client, path) in [
        (hub, loop, both.other), (both.mac.registry, window, both.mac.remote),
      ] {
        #expect(await replies(registry, client, post("news", in: path)) == [accepted])
        let refused = await replies(registry, client, memo(missing, in: path))
        #expect(refused.count == 1 && refused.first?.reason?.contains("no loop") == true)
      }

      both.macDaemon.stop()
      #expect(
        await settles {
          await replies(hub, loop, post("later", in: both.other))
            == [.accepted(waitsForHost: "the Mac")]
        })
      let away = await replies(
        hub, loop,
        .graphCommand(projectPath: both.other, command: .renameNode(missing, title: "x")))
      #expect(away.count == 1 && away.first?.reason?.contains("the Mac") == true, "\(away)")
    }
  }

  @Test
  func aProjectNobodyKnowsIsRefusedAndMakesNothing() async throws {
    try await withMachines { both in
      let folder = both.rig.home + "/stray"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      let loop = try Loop(both.rig)
      #expect(isError(await loop.ask(.openProject(path: folder)), "knows no project"))
      let unknown = "ssh://elsewhere.example/srv/app"
      #expect(isError(await loop.ask(.openProject(path: unknown)), "doesn't know"))
      let opened = ProjectPersistence(baseDirectory: hostDirectory(both.rig)).loadOpenProjects()
      #expect(opened == [both.rig.projectOnHost])
    }
  }

  @Test
  func theListOfProjectsHoldsBothMachinesAlsoWhileTheMacIsAway() async throws {
    try await withMachines { both in
      for isAway in [false, true] {
        if isAway { both.macDaemon.stop() }
        guard
          case .recentProjectsListed(let listed)? = await (try Loop(both.rig)).ask(
            .listRecentProjects)
        else {
          Issue.record("no list")
          return
        }
        let paths = listed.map(\.path)
        #expect(paths.contains(both.rig.projectOnHost))
        #expect(paths.contains(both.other))
      }
    }
  }

  /// A client gives up after 10 seconds, whatever has to be looked up first.
  @Test(arguments: [false, true], [false, true])
  func aMacThatHangsIsReportedInTime(namesTheFolder: Bool, isPost: Bool) async throws {
    try await withMachines { both in
      let loop = try Loop(both.rig)
      let path = namesTheFolder ? both.otherFolder : both.other
      try #require(await loop.open(path))
      kill(try #require(both.rig.sessions.last), SIGSTOP)

      let started = ContinuousClock.now
      let answer = await loop.ask(isPost ? post("late", in: path) : create(UUID(), in: path))

      #expect(ContinuousClock.now - started < .milliseconds(9500))
      if isPost {
        #expect(isGraph(answer, of: both.other))
        #expect(waitsFor(answer) == "the Mac")
      } else {
        #expect(isError(answer, "may still have been applied") || isError(answer, "not connected"))
      }
    }
  }

  @Test
  func whatAMacMayHaveDoneIsNotRefused() async throws {
    try await withMachines { both in
      let hub = await both.host.registry
      let loop = Window()
      await hub.addConnection(id: loop.id, connection: loop)
      _ = await replies(hub, loop, .openProject(path: both.other))
      kill(try #require(both.rig.sessions.last), SIGSTOP)
      let answer = await replies(hub, loop, create(UUID(), in: both.other))
      #expect(answer.count == 1 && answer.first?.isUnknown == true, "\(answer)")
      #expect(answer.first?.reason?.contains("may still have been applied") == true)
    }
  }

  @Test
  func aFolderIsNotCalledUnknownWhenTheMacCannotBeAsked() async throws {
    try await withMachines { both in
      both.macDaemon.stop()
      let loop = try Loop(both.rig)
      let answer = await loop.ask(.openProject(path: both.otherFolder))
      #expect(isError(answer, "is not connected"))
      #expect(!isError(answer, "knows no project"))
    }
  }

  /// The host must not take the old name for its own once the project went back.
  @Test
  func theLastProjectTakenOffTheListTakesItsNameWithIt() async throws {
    try await withMachines { both in
      try both.rig.list.remove(macName: both.mac.remote)
      await both.mac.registry.followHosts()
      #expect(
        await settles { HubNames(directory: hostDirectory(both.rig)).names.pairs.isEmpty })
    }
  }

  @Test
  func aMachineThatIsNoHostKeepsItsOwnGlobalGraph() async throws {
    let rig = try LoopbackSSH()
    defer { rig.stop() }
    let daemon = try HostDaemon(rig)
    defer { daemon.stop() }
    let loop = try Loop(rig)
    let global = LoopGraphScope.globalPath
    _ = await loop.ask(.openProject(path: global))
    let made = UUID()
    #expect(isGraph(await loop.ask(create(made, in: global)), of: global, with: made))
    let files = try FileManager.default.contentsOfDirectory(atPath: hostDirectory(rig).path)
    #expect(!files.contains { $0.hasPrefix("hub") || $0 == "hosted" || $0 == "relay" })
  }
}
