import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit

protocol HostArrivalTesting: HostLinkTesting {}

extension HostArrivalTesting {
  typealias Host = HostHandoverTests.Host
  var macName: String { "ssh://dev@box/srv/app" }

  func serving(_ body: (Host) async throws -> Void) async throws {
    let host = try Host()
    defer { host.remove() }
    try await RemoteDaemons.$servingOverride.withValue(true) { try await body(host) }
  }

  func client(_ registry: ProjectRegistry, _ mode: DaemonProtocolMode) async -> Window {
    let window = Window()
    await registry.addConnection(id: window.id, connection: window, mode: mode)
    return window
  }

  func post(_ text: String, in project: String) -> DaemonCommand {
    .graphCommand(
      projectPath: project, command: .mailroomPost(text: text, topic: nil, from: nil))
  }

  func posts(_ host: Host) -> [String] {
    host.persistence.loadGraph(path: host.project)?.mailroom.map(\.body) ?? []
  }

  func waiting(_ host: Host) async throws -> [RelayedCommand] {
    try await RelayOutbox(
      host: HubRelay.peer, directory: host.support.appendingPathComponent("relay")
    ).waiting
  }

  func heldMessages(_ host: Host) throws -> URL {
    let held = host.support.appendingPathComponent("handover/held")
    try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
    let name = GraphcodeSHA256.hex(Data(host.project.utf8))
    return held.appendingPathComponent("outbox-\(name).log")
  }

  /// Moves the start of the ownership, which is when its record was written.
  func written(_ host: Host, secondsAgo: TimeInterval) throws {
    let path = try #require(ProjectOwnership.realPath(host.project))
    let file = ProjectOwnership.directory(in: host.support)
      .appendingPathComponent(ProjectOwnership.fileName(forRealPath: path))
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: file.path)
  }

  func arrived(_ host: Host) throws -> HandoverArrivals {
    let arrivals = HandoverArrivals(supportDirectory: host.support)
    try arrivals.expect(host.project, macName: macName)
    return arrivals
  }

  func delivered(_ registry: ProjectRegistry, _ host: Host) async -> String? {
    let mac = await client(registry, .v2(version: 2))
    return await registry.apply(
      .hostHandover(.init(action: .delivered, projectPath: host.project, limit: 5)),
      connectionID: mac.id)?.error
  }

  func fromTheMac(_ text: String, _ host: Host, id: UUID = UUID()) -> DaemonCommand {
    .relayedCommand(
      RelayedCommand(
        id: id, origin: "mac", projectPath: host.project,
        command: .mailroomPost(text: text, topic: nil, from: nil)))
  }
}

/// A host that has just been given a project, by what it knows itself: the Mac is not there.
@Suite(.timeLimit(.minutes(1)))
struct HostArrivalTests: HostArrivalTesting {
  /// What the Mac held, what waited here for the Mac, and then what is new.
  @Test
  func messagesComeInTheOrderTheyWereSent() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("2 saved for the Mac", in: macName), connectionID: loop.id)
      try host.own("host", 2)
      await registry.handle(post("3 new", in: macName), connectionID: loop.id)
      let mac = await client(registry, .v2(version: 2))
      _ = await registry.apply(
        .hostHandover(.init(action: .start, projectPath: host.project, limit: 5)),
        connectionID: mac.id)
      await registry.handle(post("4 new", in: host.project), connectionID: loop.id)
      _ = await registry.apply(.openProject(path: host.project), connectionID: mac.id)
      let made = await registry.apply(create(UUID(), in: host.project), connectionID: mac.id)
      #expect(made?.succeeded == true)
      #expect(await registry.apply(fromTheMac("1 held", host), connectionID: mac.id)?.error == nil)
      #expect(await settles { posts(host) == ["1 held"] })
      await registry.recoverSessions()
      // Long enough for the outbox, which the pass empties beside it.
      try await Task.sleep(for: .milliseconds(300))
      #expect(posts(host) == ["1 held"])

      let order = ["1 held", "2 saved for the Mac", "3 new", "4 new"]
      for _ in 0..<2 {
        #expect(await delivered(registry, host) == nil)
        #expect(await settles { posts(host) == order })
      }
      #expect(await settles { arrivals.load(host.project)?.stage == .settled })
      await registry.handle(post("5 late", in: macName), connectionID: loop.id)
      _ = await registry.apply(fromTheMac("6 later still", host), connectionID: mac.id)
      #expect(await settles { posts(host) == order + ["5 late", "6 later still"] })
      #expect(await loop.errors.isEmpty)
      // A record written again begins no new wait.
      try host.own("host", 3)
      await registry.handle(post("7", in: macName), connectionID: loop.id)
      #expect(await settles { posts(host).last == "7" })
    }
  }

  @Test
  func theWaitCountsFromTheStartOfTheOwnership() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("host", 2)
      let first = await host.registry()
      let loop = await client(first, .v1)
      await first.handle(post("a", in: macName), connectionID: loop.id)
      try written(host, secondsAgo: 50)
      #expect(!arrivals.hasWaitedLongEnough(host.project))
      // Not a whole pass: what that leaves running beside it would go on after the restart,
      // and this first daemon could then apply "a" in place of the second.
      await first.followArrivals()
      #expect(posts(host).isEmpty)
      // Also over a restart, and with a clock that was set back.
      #expect(arrivals.hasWaitedLongEnough(host.project, now: Date(timeIntervalSinceNow: 10)))
      #expect(arrivals.hasWaitedLongEnough(host.project, now: Date(timeIntervalSinceNow: -99)))
      try written(host, secondsAgo: 60)
      let restarted = try host.killed()
      let second = await restarted.registry()
      let again = await client(second, .v1)
      await second.handle(post("b", in: macName), connectionID: again.id)
      await second.recoverSessions()
      #expect(await settles { posts(restarted) == ["a", "b"] })
    }
  }

  /// By this daemon's own time too, when the file is always from just now.
  @Test
  func aWrongClockDoesNotMakeTheWaitLonger() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("a", in: macName), connectionID: loop.id)
      let start = ContinuousClock.now
      try written(host, secondsAgo: 0)
      await registry.followArrivals(now: start.advanced(by: .seconds(50)))
      try await Task.sleep(for: .milliseconds(200))
      #expect(posts(host).isEmpty)
      await registry.followArrivals(now: start.advanced(by: .seconds(61)))
      #expect(await settles { posts(host) == ["a"] })
    }
  }

  /// The Mac owns the project again, and what was held for it has not left yet.
  @Test(arguments: [true, false])
  func aMessageSentWhileTheProjectLeavesDoesNotOvertake(_ byMacName: Bool) async throws {
    try await serving { host in
      let name = byMacName ? macName : host.project
      let arrivals = try arrived(host)
      try host.own("host", 2)
      try arrivals.reach(.settled, for: host.project)
      let registry = await host.registry()
      let mac = await client(registry, .v2(version: 2))
      let loop = await client(registry, .v1)
      try host.freezes.freeze(host.project, attempt: UUID())
      _ = await registry.apply(
        .hostHandover(.init(action: .freeze, projectPath: host.project, limit: 5)),
        connectionID: mac.id)
      await registry.handle(post("1", in: name), connectionID: loop.id)
      try host.own("mac", 3)
      await registry.handle(post("2", in: name), connectionID: loop.id)
      let gone = await registry.apply(
        .hostHandover(.init(action: .letGo, projectPath: host.project, limit: 5)),
        connectionID: mac.id)
      #expect(gone?.error == nil)
      await registry.handle(post("3", in: macName), connectionID: loop.id)
      let texts = try await waiting(host).map { relayed in
        if case .mailroomPost(let text, _, _) = relayed.command { text } else { "?" }
      }
      #expect(texts == ["1", "2", "3"])
      #expect(await loop.errors.isEmpty)
    }
  }

  @Test
  func aMessageForTheAbsentMacDoesNotBlockTheOthers() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      let elsewhere = "ssh://dev@box/srv/elsewhere"
      await registry.handle(post("for the Mac", in: elsewhere), connectionID: loop.id)
      await registry.handle(post("1", in: macName), connectionID: loop.id)
      try host.own("host", 2)
      try written(host, secondsAgo: 61)
      await registry.recoverSessions()
      #expect(await settles { posts(host) == ["1"] })
      // It leaves the outbox only after it has been applied.
      #expect(await settles { (try? await waiting(host).map(\.projectPath)) == [elsewhere] })
    }
  }

  /// The wait for older messages has an end of its own, and says why it lasts.
  @Test
  func anOlderMessageThatCannotBeAppliedDoesNotHoldTheNewOnesForEver() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("mac", 1)
      // What stands for the host's outbox does not take part any more.
      let registry = await RemoteDaemons.$servingOverride.withValue(false) {
        let registry = await host.registry()
        await registry.recoverSessions()
        return registry
      }
      let loop = await client(registry, .v1)
      await registry.handle(post("old", in: macName), connectionID: loop.id)
      try host.own("host", 2)
      try written(host, secondsAgo: 61)
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }
      let start = ContinuousClock.now
      await registry.handle(post("new", in: macName), connectionID: loop.id)
      for seconds in [0, 290] {
        await registry.followArrivals(now: start.advanced(by: .seconds(seconds)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(posts(host).isEmpty)
      }
      let told = lines.value.filter {
        $0.contains("event=arrival-waits") && $0.contains(host.project)
      }
      #expect(told.count == 1 && told.allSatisfy { $0.contains("older=1 held=1") })
      await registry.followArrivals(now: start.advanced(by: .seconds(301)))
      #expect(await settles { posts(host) == ["new"] })
      #expect(try await waiting(host).count == 1)
    }
  }

  /// Two passes meet, and the second finds the first at work.
  @Test
  func handingOnIsNotLoggedAsAWait() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      let texts = (0..<20).map(String.init)
      for text in texts { await registry.handle(post(text, in: macName), connectionID: loop.id) }
      let lines = LockIsolated<[String]>([])
      let tap = DaemonLog.shared.tap { line in lines.withValue { $0.append(line) } }
      defer { DaemonLog.shared.untap(tap) }
      try written(host, secondsAgo: 61)
      for _ in 0..<5 { await registry.followArrivals() }
      #expect(await settles { posts(host) == texts })
      #expect(
        !lines.value.contains { $0.contains("event=arrival-waits") && $0.contains(host.project) })
    }
  }

  @Test
  func aProjectThatHasJustArrivedIsFoundByStatus() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(.openProject(path: macName), connectionID: loop.id)
      #expect(await loop.errors.isEmpty)
      #expect(await loop.nodes(host.project) == [host.node.id])
    }
  }

  @Test
  func takingTheProjectBackDuringTheWaitLosesNothing() async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("1", in: macName), connectionID: loop.id)
      try host.own("host", 2)
      await registry.handle(post("2", in: macName), connectionID: loop.id)
      let mac = await client(registry, .v2(version: 2))
      let frozen = await registry.apply(
        .hostHandover(.init(action: .freeze, projectPath: host.project, limit: 5)),
        connectionID: mac.id)
      #expect(frozen?.error == nil)
      #expect(posts(host) == ["1", "2"])
      #expect(arrivals.load(host.project)?.stage == .settled)
      #expect(try await waiting(host).isEmpty)
    }
  }

  /// Killed at the two places where one queue is empty and the next is not.
  @Test(arguments: [HandoverArrivals.Stage.waiting, .delivered])
  func aHostKilledWhileItBringsThemInOrderGoesOn(_ stage: HandoverArrivals.Stage) async throws {
    try await serving { host in
      let arrivals = try arrived(host)
      try host.own("mac", 1)
      let first = await host.registry()
      let loop = await client(first, .v1)
      for text in ["1", "2"] {
        await first.handle(post(text, in: macName), connectionID: loop.id)
      }
      try host.own("host", 2)
      for text in ["3", "4"] {
        await first.handle(post(text, in: macName), connectionID: loop.id)
      }
      if stage == .delivered {
        // The first of the outbox is applied, and the daemon dies before the outbox knows.
        let done = try #require(try await waiting(host).first)
        let mac = await client(first, .v2(version: 2))
        _ = await first.apply(
          .hostHandover(.init(action: .start, projectPath: host.project, limit: 5)),
          connectionID: mac.id)
        let names = ProjectNames([.init(macName: macName, hostName: host.project)])
        _ = await first.apply(
          try names.translate(.relayedCommand(done), to: .host), connectionID: mac.id)
        #expect(await settles { posts(host) == ["1"] })
      }
      try arrivals.reach(stage, for: host.project)
      if stage == .waiting { try written(host, secondsAgo: 61) }
      let restarted = try host.killed()
      await restarted.registry().recoverSessions()
      #expect(await settles { posts(restarted) == ["1", "2", "3", "4"] })
      let after = HandoverArrivals(supportDirectory: restarted.support)
      #expect(await settles { after.load(host.project)?.stage == .settled })
    }
  }

  /// Loops from before the handover use the Mac's name, and the Mac has not told it yet.
  @Test
  func theHostKnowsTheMacsNameFromTheMomentItOwnsTheProject() async throws {
    try await serving { host in
      let arrivals = HandoverArrivals(supportDirectory: host.support)
      try arrivals.expect(host.project, macName: macName)
      try host.own("mac", 1)
      let registry = await host.registry()
      let loop = await client(registry, .v1)
      await registry.handle(post("before", in: macName), connectionID: loop.id)
      #expect(try await waiting(host).map(\.projectPath) == [macName])
      #expect(posts(host).isEmpty)

      try host.own("host", 2)
      await registry.handle(post("by the Mac's name", in: macName), connectionID: loop.id)
      await registry.handle(post("by its own", in: host.project), connectionID: loop.id)
      #expect(await loop.errors.isEmpty)
      try written(host, secondsAgo: 61)
      await registry.recoverSessions()
      #expect(
        await settles { posts(host) == ["before", "by the Mac's name", "by its own"] })
      #expect(try await waiting(host).isEmpty)
      #expect(host.persistence.loadOpenProjects() == [host.project])

      // The Mac's list, sent once more before the project is in it.
      let mac = await client(registry, .v2(version: 2))
      let other = ProjectNamePair(macName: "ssh://dev@box/srv/other", hostName: "/srv/other")
      _ = await registry.apply(.nameProjects([other]), connectionID: mac.id)
      await registry.handle(post("later", in: macName), connectionID: loop.id)
      #expect(await settles { posts(host).last == "later" })
      _ = await registry.apply(.deleteProjectGraph(path: host.project), connectionID: mac.id)
      #expect(arrivals.load(host.project) == nil)
    }
  }

  /// The Mac's list no longer has the project by then, so only the host can know its name.
  @Test
  func aHostStartedAgainWhileItLetsGoPassesOnWhatItHeld() async throws {
    try await serving { host in
      let arrivals = HandoverArrivals(supportDirectory: host.support)
      try arrivals.expect(host.project, macName: macName)
      try host.own("host", 2)
      try host.freezes.freeze(host.project, attempt: UUID())
      let held = await host.registry()
      let loop = await client(held, .v1)
      await held.handle(post("held", in: macName), connectionID: loop.id)
      #expect(posts(host).isEmpty)

      try host.own("mac", 3)
      let registry = await host.registry()
      let mac = await client(registry, .v2(version: 2))
      for _ in 0..<2 {
        let answer = await registry.apply(
          .hostHandover(.init(action: .letGo, projectPath: host.project, limit: 5)),
          connectionID: mac.id)
        #expect(answer?.error == nil)
      }
      #expect(try await waiting(host).map(\.projectPath) == [macName])
      #expect(arrivals.load(host.project) == nil)
    }
  }

  @Test
  func theNameComesWithTheCopyAndGoesWithAnUndo() throws {
    let host = try Host()
    defer { host.remove() }
    let arrivals = HandoverArrivals(supportDirectory: host.support)
    let graph = try JSONEncoder().encode(
      LoopGraph(project: ProjectRef(path: host.project, name: "app"), nodes: [host.node]))
    let runner = HandoverCallRunner(
      supportDirectory: host.support, daemon: HostDaemonCaller(), expire: {})
    let id = UUID()
    func call(_ name: HandoverCall.Name, _ step: Int) throws -> HandoverAnswer.Refusal? {
      let request = HandoverCall(
        name: name, id: id, position: .init(round: 0, step: step), project: host.project,
        macName: macName, limit: 240)
      return try HandoverAnswer.read(
        runner.answer(request.encoded(), started: Date()))?.answer.refusal
    }
    try HandoverFiles(supportDirectory: host.support, project: host.project, id: id)
      .stage(HandoverBundle(files: [HandoverFiles.graphName: graph]))
    #expect(try call(.install, 6) == nil)
    #expect(arrivals.load(host.project)?.macName == macName)
    #expect(arrivals.owned(macName: macName) == nil)
    #expect(try call(.putBack, 7) == nil)
    #expect(arrivals.load(host.project) == nil)
  }
}

extension HostArrivalTests {
  @Test
  func moreMessagesThanFitAreRefusedAndTheRestIsKept() async throws {
    try await serving { host in
      _ = try arrived(host)
      try host.own("host", 2)
      let numbers = 1...RelayOutbox.maxItems
      let lines = try numbers.map { number in
        try RelayOutbox.line(
          saving: RelayedCommand(
            origin: "handover", projectPath: host.project,
            command: .mailroomPost(text: "\(number)", topic: nil, from: nil)))
      }
      try Data(lines.joined()).write(to: heldMessages(host))
      let first = await host.registry()
      let refused = await client(first, .v1)
      await first.handle(post("too many", in: macName), connectionID: refused.id)
      #expect(await refused.errors.first?.contains("not sent: 1000 messages already wait") == true)
      let kept = RelayOutbox.waiting(in: try Data(contentsOf: heldMessages(host)))
      let texts = kept.commands.map { command in
        if case .mailroomPost(let text, _, _) = command.command { text } else { "?" }
      }
      #expect(texts == numbers.map(String.init))
      #expect(kept.unreadable == 0)

      // Each one handed on is flushed to the disk several times, so only the last few are.
      let restarted = try host.killed()
      try Data(lines.suffix(3).joined()).write(to: heldMessages(restarted))
      try written(restarted, secondsAgo: 61)
      let registry = await restarted.registry()
      let loop = await client(registry, .v1)
      await registry.recoverSessions()
      #expect(
        await settles {
          HandoverArrivals(supportDirectory: restarted.support).load(host.project)?.stage
            == .settled
        })
      await registry.handle(post("fits", in: macName), connectionID: loop.id)
      #expect(await settles { posts(restarted) == ["998", "999", "1000", "fits"] })
    }
  }
}
