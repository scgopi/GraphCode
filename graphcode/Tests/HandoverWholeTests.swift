import Foundation
import Testing

@testable import GraphcodeKit

/// A project goes to its host and comes back, through everything but the setup script: two
/// registries, two sockets, and the link between them over real ssh.
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: LoopbackSSH.isAvailable))
struct HandoverWholeTests: ProjectHubTesting {
  private struct Files: HostFiles {
    var version = "0.1.92"
    private static let archive = Data("archive".utf8)

    func contents(of name: String) async throws -> Data {
      name == "SHA256SUMS"
        ? Data("\(GraphcodeSHA256.hex(Self.archive))  graphcode-linux-arm64.tar.gz\n".utf8)
        : Self.archive
    }
  }

  private actor Told {
    private(set) var all: [HandoverProgress] = []
    func add(_ progress: HandoverProgress) { all.append(progress) }
    var outcome: HandoverProgress.Outcome? { all.last?.outcome }
    func clear() { all = [] }
  }

  private struct World {
    let mac: Mac
    let host: HostMachine
    let director: HandoverDirector
    let told: Told
    let node: LoopNode
    let hostLaunches: Counter
    let hostRegistry: ProjectRegistry
    var project: String { mac.remote }

    /// A loop's program on the host.
    func hostWindow() async -> Window {
      let window = Window()
      await hostRegistry.addConnection(id: window.id, connection: window, mode: .v1)
      return window
    }

    func ended(isUndone: Bool = false) async -> HandoverProgress.Outcome? {
      for _ in 0..<600 {
        if let outcome = await told.outcome {
          if outcome != .finished, !isUndone {
            Issue.record("ended with \(outcome) after \(host.steps)")
          }
          await told.clear()
          return outcome
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
      let last = await told.all.last
      Issue.record("not over at \(String(describing: last)) after \(host.steps)")
      return nil
    }
  }

  private func withWorld(
    version: String = "0.1.92", _ body: (World) async throws -> Void
  ) async throws {
    let node = LoopNode(title: "Runs", loopType: .goalBased, state: .running)
    try await RemoteDaemons.$rampOverride.withValue(true) {
      try await withMac(handedOver: false, kept: node) { mac in
        let rig = mac.rig
        try Data().write(to: rig.directory.appendingPathComponent("remote-daemons.on"))
        let launches = Counter()
        let hostRegistry = await hostRegistry(rig, launches)
        let host = HostMachine(rig) {
          try HostDaemon(
            at: rig.hostSocket, registry: hostRegistry,
            capabilities: [
              ClientCapability.relayV1.rawValue, ClientCapability.settingsV1.rawValue,
              ClientCapability.templatesV1.rawValue,
            ], isServing: true)
        }
        defer { host.daemon?.stop() }
        let told = Told()
        let director = HandoverDirector(
          registry: mac.registry, supportDirectory: rig.directory, files: Files(version: version),
          runner: host, workspaces: HostWorkspaces(besides: rig.directory, among: []),
          retry: .milliseconds(200), pause: { _ in }, report: { await told.add($0) })
        try await body(
          World(
            mac: mac, host: host, director: director, told: told, node: node,
            hostLaunches: launches, hostRegistry: hostRegistry))
      }
    }
  }

  private func hostRegistry(_ rig: LoopbackSSH, _ launches: Counter) async -> ProjectRegistry {
    let registry = ProjectRegistry(
      persistenceDirectory: URL(fileURLWithPath: rig.home + "/.graphcode", isDirectory: true),
      ensureSession: { _, _ in launches.add() }, restoreRebootedSessions: nil,
      terminateSession: { _, _ in launches.add() }, restartSession: nil,
      evaluatePredicate: { _ in false }, checkPredicate: nil, deliverMessage: nil,
      awaitRenameWindow: nil, captureScript: nil, readUsage: nil, readGoalVerdict: nil,
      readActivity: nil, readSummary: nil, readSessionTitle: nil, readCurrentSessionTitle: nil,
      readPresence: nil, sessionAlive: nil, sessionLiveness: nil, composeBoard: nil,
      startQuickChat: { _, _ in .failure(.unavailable("test")) },
      terminateQuickChat: { _, _ in .success(()) }, quickChatExists: { _, _ in false },
      enumerateQuickChatSessions: { [] }, releaseRemoteHost: nil, admitRemoteHost: nil)
    await registry.setRecoveryHooks(recover: { _, _, _ in .settled }, observe: { _ in [:] })
    return registry
  }

  @Test
  func aProjectGoesToItsHostAndComesBack() async throws {
    try await withWorld { world in
      let window = await world.mac.window()
      _ = await world.mac.open(world.project, window)
      let offer = try await world.director.offer(world.project)
      #expect(offer.obstacle == nil)
      #expect(offer.otherProjects.isEmpty && offer.warnings == [HandoverOffer.olderMacs])

      try await world.director.handOver(world.project, confirmedProjects: [])
      #expect(await world.ended() == .finished)
      #expect(try world.host.owner()?.owner == .host)
      let arrivals = HandoverArrivals(supportDirectory: world.host.support)
      #expect(await settles { arrivals.allOwned().map(\.stage) == [.settled] })
      #expect(
        try SeenOwnership(directory: world.mac.rig.directory).number(ofMacName: world.project)
          == world.host.owner()?.number)
      #expect(world.mac.rig.list.isRunByHost(world.project) == true)
      let there = ProjectPersistence(baseDirectory: world.host.support)
      let path = ProjectRegistry.canonicalize(world.mac.rig.projectOnHost)
      #expect(await settles { there.loadOpenProjects().contains(path) })
      #expect(await settles { world.hostLaunches.value > 0 })
      let macLaunches = world.mac.launches.value

      // Made on the Mac, it runs on the host.
      let made = UUID()
      let answer = await world.mac.registry.apply(
        create(made, in: world.project), connectionID: window.id)
      #expect(answer?.error == nil)
      #expect(await settles { there.loadGraph(path: path)?.nodes[id: made] != nil })
      #expect(world.mac.launches.value == macLaunches)

      try await world.director.takeBack(world.project)
      #expect(await world.ended() == .finished)
      #expect(try world.host.owner()?.owner == .mac)
      #expect(
        try SeenOwnership(directory: world.mac.rig.directory).number(ofMacName: world.project)
          == world.host.owner()?.number)
      #expect(world.mac.rig.list.isRunByHost(world.project) == false)
      let here = ProjectPersistence(baseDirectory: world.mac.rig.directory)
      #expect(
        here.loadGraph(path: world.project)?.nodes.map(\.id) == [world.node.id, made])
      let last = await world.mac.registry.apply(
        create(UUID(), in: world.project), connectionID: window.id)
      #expect(last?.error == nil)

      // The daemon stays until a person removes it.
      #expect(world.host.daemon != nil)
      try await world.director.removeFromHost(world.project)
      #expect(world.host.daemon == nil)
      #expect(try world.mac.rig.list.hosts().isEmpty)
    }
  }

  private func handOver(_ world: World) async throws {
    try await world.director.handOver(world.project, confirmedProjects: [])
    #expect(await world.ended() == .finished)
  }

  private func waits(_ world: World, for step: String) async -> Bool {
    await settles { world.host.steps.contains(step) }
  }

  private func expectOnTheMac(_ world: World) async throws {
    #expect(try world.host.owner()?.owner != .host)
    #expect(world.mac.rig.list.isRunByHost(world.project) != true)
    #expect(HandoverRecords(directory: world.mac.rig.directory).all().records.isEmpty)
    for support in [world.mac.rig.directory, world.host.support] {
      let folder = support.appendingPathComponent("handover").path
      let left = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
      #expect(!left.contains { $0.hasSuffix(".applied") || $0.hasSuffix(".learned") })
    }
    let window = await world.mac.window()
    #expect(await world.mac.open(world.project, window)?.error == nil)
    let answer = await world.mac.registry.apply(
      create(UUID(), in: world.project), connectionID: window.id)
    #expect(answer?.error == nil)
  }

  @Test
  func thePersonSeesTheStepsInOrderAndNoneTwice() async throws {
    try await withWorld { world in
      try await world.director.handOver(world.project, confirmedProjects: [])
      #expect(await settles { await world.told.outcome != nil })
      let all = await world.told.all
      let phases = all.map { HandoverProgress.Phase.allCases.firstIndex(of: $0.phase) ?? -1 }
      #expect(phases == phases.sorted() && Set(phases).count == 6)
      #expect(zip(all, all.dropFirst()).allSatisfy { $0 != $1 })
      #expect(all.filter { $0.outcome != nil }.count == 1 && all.last?.outcome == .finished)
    }
  }

  @Test
  func aNewDaemonGoesOnWithWhatTheLastOneBegan() async throws {
    try await withWorld { world in
      try HandoverRecords(directory: world.mac.rig.directory).save(
        HandoverRecord(direction: .toHost, macName: world.project))
      #expect(await world.director.underWay().map(\.projectPath) == [world.project])
      #expect(await world.ended() == .finished)
      #expect(try world.host.owner()?.owner == .host)
    }
  }

  /// Nobody can say so before GraphCode's files are there.
  @Test
  func workThatTheHostAlreadyHadForTheFolderIsKept() async throws {
    try await withWorld { world in
      let there = ProjectPersistence(baseDirectory: world.host.support)
      let path = ProjectRegistry.canonicalize(world.mac.rig.projectOnHost)
      let own = LoopNode(title: "Made there", loopType: .turnBased)
      there.saveGraph(LoopGraph(project: ProjectRef(path: path, name: "app"), nodes: [own]))
      try await world.director.handOver(world.project, confirmedProjects: [])
      let outcome = await world.ended(isUndone: true)
      guard case .undone(let reason)? = outcome else {
        Issue.record("it went over the host's own graph: \(String(describing: outcome))")
        return
      }
      #expect(reason.contains("already has something of its own"))
      #expect(there.loadGraph(path: path)?.nodes.map(\.id) == [own.id])
      #expect(!world.host.steps.contains("call stage"))
      try await expectOnTheMac(world)
    }
  }

  @Test
  func theMacHoldsNewWorkBeforeItTakesTheProjectBack() async throws {
    try await withWorld { world in
      let window = await world.mac.window()
      _ = await world.mac.open(world.project, window)
      try await handOver(world)
      world.host.hold("call freeze")
      try await world.director.takeBack(world.project)
      #expect(await waits(world, for: "call freeze"))
      let answer = await world.mac.registry.apply(
        create(UUID(), in: world.project), connectionID: window.id)
      #expect(answer?.error?.contains("being taken back") == true)
      world.host.letOn()
      #expect(await world.ended() == .finished)
      try await expectOnTheMac(world)
    }
  }

  @Test
  func aHandoverIsCalledOffWhileItWorks() async throws {
    try await withWorld { world in
      world.host.hold("call install")
      try await world.director.handOver(world.project, confirmedProjects: [])
      #expect(await waits(world, for: "call install"))
      try await world.director.cancel(world.project)
      world.host.letOn()
      #expect(await world.ended(isUndone: true) == .undone(reason: "It was called off."))
      try await expectOnTheMac(world)
      let left = try FileManager.default.subpathsOfDirectory(atPath: world.host.support.path)
      #expect(!left.contains { $0.hasPrefix("projects/") && $0.hasSuffix(".json") })
    }
  }

  /// The host's daemon goes again with the undo, and what it had saved for this Mac does not.
  @Test
  func anUndoLeavesNoMessageBehindOnTheHost() async throws {
    try await withWorld { world in
      world.host.hold("start")
      try await world.director.handOver(world.project, confirmedProjects: [])
      #expect(await waits(world, for: "start"))
      try await world.director.cancel(world.project)
      let left = LeftOutbox(world.host.support)
      let outbox = try RelayOutbox(
        host: HubRelay.peer, directory: left.file.deletingLastPathComponent())
      for text in ["one", "two"] {
        try await outbox.save(
          RelayedCommand(
            origin: "the host", projectPath: world.project,
            command: .mailroomPost(text: text, topic: nil, from: nil)))
      }
      world.host.letOn()
      #expect(await world.ended(isUndone: true) == .undone(reason: "It was called off."))
      #expect(world.host.daemon == nil)
      let mac = ProjectPersistence(baseDirectory: world.mac.rig.directory)
      #expect(
        await settles {
          mac.loadGraph(path: world.project)?.mailroom.map(\.body) == ["one", "two"]
        })
      #expect(await settles { left.isTaken })
      #expect(
        await settles { !RemoteDaemons.hasLeftovers(directory: world.mac.rig.directory) })
      let folder = world.host.support.appendingPathComponent("handover")
      let marks = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .filter { $0.hasSuffix(".mark") }
      #expect(marks.count == 1)
      for mark in marks {
        let text = try String(contentsOf: folder.appendingPathComponent(mark), encoding: .utf8)
        #expect(text.contains(#""isClosed":true"#), "\(text)")
      }
    }
  }

  @Test
  func takingBackWaitsForAHostThatIsAwayAndCanBeCalledOff() async throws {
    try await withWorld { world in
      try await handOver(world)
      world.host.setOffline(true)
      try await world.director.takeBack(world.project)
      #expect(await settles { await world.told.all.last?.trouble?.contains("no route") == true })
      try await world.director.cancel(world.project)
      #expect(await world.ended(isUndone: true) == .undone(reason: "It was called off."))
      #expect(world.mac.rig.list.isRunByHost(world.project) == true)

      try await world.director.takeBack(world.project)
      #expect(await settles { await world.told.all.last?.trouble != nil })
      world.host.setOffline(false)
      #expect(await world.ended() == .finished)
      try await expectOnTheMac(world)
    }
  }

  @Test
  func aCallOffThatCannotBeWrittenIsTriedAgainInPeace() async throws {
    try await withWorld { world in
      try await handOver(world)
      world.host.setOffline(true)
      try await world.director.takeBack(world.project)
      #expect(await settles { await world.told.all.last?.trouble != nil })

      let records = world.mac.rig.directory.appendingPathComponent("handover").path
      let mayWrite = { (yes: Bool) in
        try FileManager.default.setAttributes(
          [.posixPermissions: yes ? 0o700 : 0o500], ofItemAtPath: records)
      }
      let stops = Counter()
      let tap = DaemonLog.shared.tap { line in
        if line.contains("event=handover"), line.contains("stopped=") { stops.add() }
      }
      defer { DaemonLog.shared.untap(tap) }
      try mayWrite(false)
      defer { try? mayWrite(true) }
      try await world.director.cancel(world.project)
      #expect(await settles { stops.value > 1 })
      try await Task.sleep(for: .seconds(1))
      #expect(stops.value < 12)

      try mayWrite(true)
      #expect(await world.ended(isUndone: true) == .undone(reason: "It was called off."))
      #expect(world.mac.rig.list.isRunByHost(world.project) == true)
    }
  }
}

extension HandoverWholeTests {
  /// Its daemon goes while messages for this Mac are still there, or went before this Mac's
  /// daemon was started again.
  @Test(arguments: [true, false])
  func messagesLeftOnTheHostAreFetchedAfterARemoval(_ byAPerson: Bool) async throws {
    try await withWorld { world in
      if byAPerson {
        try await handOver(world)
        try await world.director.takeBack(world.project)
        #expect(await world.ended() == .finished)
      }
      let left = LeftOutbox(world.host.support)
      let outbox = try RelayOutbox(
        host: HubRelay.peer, directory: left.file.deletingLastPathComponent())
      try await outbox.save(
        RelayedCommand(
          origin: "the host", projectPath: world.project,
          command: .mailroomPost(text: "left", topic: nil, from: nil)))
      if byAPerson {
        try await world.director.removeFromHost(world.project)
      } else {
        let notes = HandoverLeftovers.directory(in: world.mac.rig.directory)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let since = Date().timeIntervalSinceReferenceDate
        try Data(
          #"{"project":"\#(world.project)","id":"\#(UUID())","since":\#(since)}"#.utf8
        ).write(to: notes.appendingPathComponent("a.json"))
        _ = await world.director.underWay()
      }
      let mac = ProjectPersistence(baseDirectory: world.mac.rig.directory)
      #expect(
        await settles { mac.loadGraph(path: world.project)?.mailroom.map(\.body) == ["left"] })
      #expect(await settles { left.isTaken })
    }
  }

  /// What the Mac held cannot get to the host, and a loop there goes on writing. After the time
  /// the host waits, the new one may go first.
  @Test(arguments: [true, false])
  func aLinkCutInDeliverDoesNotLetNewMessagesPass(_ isBackInTime: Bool) async throws {
    try await withWorld { world in
      let rig = world.mac.rig
      let path = ProjectRegistry.canonicalize(rig.projectOnHost)
      let there = ProjectPersistence(baseDirectory: world.host.support)
      let posts = { there.loadGraph(path: path)?.mailroom.map(\.body) ?? [] }
      world.host.hold("call start")
      try await world.director.handOver(world.project, confirmedProjects: [])
      #expect(await waits(world, for: "call start"))
      let window = await world.mac.window()
      await world.mac.registry.handle(
        .graphCommand(
          projectPath: world.project, command: .mailroomPost(text: "old", topic: nil, from: nil)),
        connectionID: window.id)
      try rig.cut(true)
      let loop = await world.hostWindow()
      await world.hostRegistry.handle(
        .graphCommand(
          projectPath: path, command: .mailroomPost(text: "new", topic: nil, from: nil)),
        connectionID: loop.id)
      world.host.letOn()
      if isBackInTime {
        try await Task.sleep(for: .seconds(2))
        await world.hostRegistry.followArrivals()
        #expect(posts() == [])
        #expect(!world.host.steps.contains("call delivered"))
      } else {
        try world.host.startOwnership(secondsAgo: HandoverArrivals.longestWait + 1)
        await world.hostRegistry.followArrivals()
        #expect(await settles { posts() == ["new"] })
      }
      try rig.cut(false)
      #expect(await world.ended() == .finished)
      #expect(await settles { posts() == (isBackInTime ? ["old", "new"] : ["new", "old"]) })
      #expect(await loop.errors.isEmpty)
      #expect(await window.errors.isEmpty)
    }
  }

  @Test
  func aHostThatOwnsAProjectKeepsItsDaemon() async throws {
    try await withWorld { world in
      try await handOver(world)
      await #expect(throws: HostSetupError.self) {
        try await world.director.removeFromHost(world.project)
      }
      #expect(world.host.daemon != nil)
      #expect(world.mac.rig.list.isRunByHost(world.project) == true)
    }
  }

  @Test
  func theHostGetsThisMacsVersion() async throws {
    try await withWorld { world in
      try await handOver(world)
      let before = world.host.steps.count
      try await world.director.updateHost(world.project)
      #expect(!world.host.steps[before...].contains("receive"))

      world.host.put("healthy", "0.1.91-0badc0de")
      try await world.director.updateHost(world.project)
      #expect(world.host.healthy?.hasPrefix("0.1.92-") == true)
    }
  }

  @Test
  func withTheFeatureOffNothingGoesToAHostButComesBack() async throws {
    try await withWorld { world in
      await RemoteDaemons.$rampOverride.withValue(false) {
        await #expect(throws: HandoverDirector.Refusal.self) {
          try await world.director.handOver(world.project, confirmedProjects: [])
        }
      }
      try await handOver(world)
      try await RemoteDaemons.$rampOverride.withValue(false) {
        try await world.director.takeBack(world.project)
      }
      #expect(await world.ended() == .finished)
      try await expectOnTheMac(world)
    }
  }

  @Test
  func aListThatWasNotShownIsRefusedBeforeAnythingBegins() async throws {
    try await withWorld { world in
      await #expect(throws: HandoverDirector.Refusal.self) {
        try await world.director.handOver(world.project, confirmedProjects: ["/srv/gone"])
      }
      #expect(HandoverRecords(directory: world.mac.rig.directory).all().records.isEmpty)
      #expect(!world.host.steps.contains("own"))
    }
  }

  @Test
  func aHostWithANewerVersionKeepsIt() async throws {
    try await withWorld(version: "0.1.92-beta2") { world in
      world.host.put("healthy", "0.1.92-0badc0de")
      let offer = try await world.director.offer(world.project)
      #expect(offer.obstacle?.contains("Update this Mac first") == true)
      await #expect(throws: HandoverDirector.Refusal.self) {
        try await world.director.updateHost(world.project)
      }
      #expect(!world.host.steps.contains("receive"))
    }
  }

  @Test
  func oneHandoverAtATimeForAHost() async throws {
    try await withWorld { world in
      let other = HandoverRecord(
        direction: .toHost,
        macName: DelegatedProjects.host(of: world.mac.rig.location) + "/srv/other")
      try HandoverRecords(directory: world.mac.rig.directory).save(other)
      let offer = try await world.director.offer(world.project)
      #expect(offer.obstacle?.contains("is under way on this host") == true)
      await #expect(throws: HandoverDirector.Refusal.self) {
        try await world.director.handOver(world.project, confirmedProjects: [])
      }
      await #expect(throws: HandoverDirector.Refusal.self) {
        try await world.director.removeFromHost(world.project)
      }
    }
  }
}

/// A daemon that was killed in a handover and finds its record when it starts again.
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: LoopbackSSH.isAvailable))
struct HandoverRestartTests: ProjectHubTesting {
  @Test
  func aRestartInTheMiddleOfDeliveringLeavesNoMessageBehind() async throws {
    let node = LoopNode(title: "Runs", loopType: .turnBased)
    try await RemoteDaemons.$servingOverride.withValue(true) {
      try await withMac(handedOver: false, kept: node) { mac in
        var record = HandoverRecord(direction: .toMac, macName: mac.remote)
        record.step = .deliver
        try HandoverRecords(directory: mac.rig.directory).save(record)
        let window = await mac.window()
        let answer = await mac.registry.apply(
          .graphCommand(
            projectPath: mac.remote, command: .mailroomPost(text: "held", topic: nil, from: nil)),
          connectionID: window.id)
        #expect(answer?.error == nil)

        let side = HandoverOnMac(
          registry: mac.registry, supportDirectory: mac.rig.directory, workspaces: nil)
        try await side.deliver(record)
        let there = ProjectPersistence(baseDirectory: mac.rig.directory)
        #expect(
          await settles {
            there.loadGraph(path: mac.remote)?.mailroom.map(\.body) == ["held"]
          })
      }
    }
  }

  @Test
  func versionsComeInTheOrderOfTheirRelease() {
    let order = ["0.1.9", "0.1.91-beta9", "0.1.91", "0.1.92-beta1", "0.1.92-beta10", "0.1.92"]
    let versions = order.compactMap { HostVersion($0) }
    #expect(versions.count == order.count && versions == versions.sorted())
    #expect(HostVersion(id: "0.1.92-beta1-0badc0de")?.description == "0.1.92-beta1")
    #expect(HostVersion(id: "0.1.92-beta1") == nil && HostVersion("unversioned") == nil)
  }
}
