import Foundation
import Testing

@testable import GraphcodeKit

/// Stops a handover and a rollback at every point where they can stop: each call to either
/// machine and each write of the record.
@Suite struct HandoverEngineTests {
  typealias Direction = HandoverRecord.Direction
  private let project = HandoverWorld.macName

  /// Generous: a handover has about 45 points. `theFaultsReachEveryPoint` proves it is enough.
  private static let points = 80

  private func world(readyFor direction: Direction) async throws -> HandoverWorld {
    let world = HandoverWorld()
    if direction == .toMac {
      #expect(try await begin(world, .toHost) == .finished)
      world.work("on the host")
    }
    _ = world.countPoints()
    return world
  }

  private func begin(_ world: HandoverWorld, _ direction: Direction) async throws
    -> HandoverEngine.Outcome
  {
    switch direction {
    case .toHost: return try await world.engine().handOver(project, confirmed: [])
    case .toMac: return try await world.engine().takeBack(project)
    }
  }

  /// Resumes with a fresh engine each time, as restarted daemons do, until nothing is left.
  @discardableResult
  private func settle(_ world: HandoverWorld, cancelling: Bool = false) async throws
    -> HandoverEngine.Outcome?
  {
    var last: HandoverEngine.Outcome?
    for _ in 0..<10 {
      world.restartMac()
      let engine = world.engine()
      let outcome = try await cancelling ? engine.cancel(project) : engine.resume(project)
      guard let outcome else { return last }
      last = outcome
      if case .waiting = outcome { continue }
      return outcome
    }
    Issue.record("still waiting: \(String(describing: last))")
    return last
  }

  private func expectOneOwner(
    _ world: HandoverWorld, _ owner: ProjectOwnership.Owner, _ note: Comment
  ) {
    #expect(world.violations.isEmpty, note)
    #expect(world.macMayLaunch == (owner == .mac), note)
    #expect(world.hostMayAct == (owner == .host), note)
    #expect(world.isDelegated == (owner == .host), note)
    #expect(world.mac.staged.isEmpty && world.host.staged.isEmpty, note)
    #expect((try? HandoverRecords(directory: world.directory).load(project)) == .some(nil), note)
    #expect(!world.hostFrozen, note)
    if owner == .host { #expect(world.opened == .host, note) }
  }

  private func expectDeliveredOnce(_ messages: [UUID], _ world: HandoverWorld, _ note: Comment) {
    world.followOutbox()
    for message in messages { #expect(world.delivered[message] == 1, note) }
    #expect(world.mac.held.isEmpty && world.host.held.isEmpty && world.outbox.isEmpty, note)
  }

  // MARK: - Without faults

  @Test
  func aProjectGoesToItsHostAndComesBackWithEverything() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    #expect(try await begin(world, .toHost) == .finished)
    expectOneOwner(world, .host, "handover")
    #expect(world.host.live?.edits == ["start"])
    #expect(world.pauses == [.seconds(30)])
    #expect(world.hostKnowsMacName)

    world.work("on the host")
    #expect(try await begin(world, .toMac) == .finished)
    expectOneOwner(world, .mac, "rollback")
    #expect(world.mac.live?.edits == ["start", "on the host"])
    #expect(!world.hostKnowsMacName)
    #expect(world.hostRuns)

    #expect(try await begin(world, .toHost) == .finished)
    expectOneOwner(world, .host, "second handover")
  }

  @Test(arguments: [true, false])
  func theHostHearsOfTheEndOfDeliverOnlyWhenEverythingIsThere(_ isUnderWay: Bool) async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    world.heldIsUnderWay = isUnderWay
    #expect(try await begin(world, .toHost) == .finished)
    #expect(world.calls.contains("host delivered") != isUnderWay)
  }

  @Test(arguments: [Direction.toHost, .toMac])
  func theFaultsReachEveryPoint(_ direction: Direction) async throws {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    _ = try await begin(world, direction)
    let count = world.countPoints()
    #expect(count > 20)
    #expect(count < Self.points)
  }

  // MARK: - Stopped at every point

  @Test(arguments: [Direction.toHost, .toMac], HandoverWorld.Fault.allCases)
  func stoppedAnywhereItGoesOn(_ direction: Direction, _ fault: HandoverWorld.Fault) async throws {
    var isPast = false
    for point in 0..<Self.points where !isPast {
      let world = try await world(readyFor: direction)
      defer { world.remove() }
      world.fail(at: point, fault)
      _ = try? await begin(world, direction)
      let note: Comment = "\(direction) \(fault) at \(point), \(world.calls.last ?? "")"

      let worked = world.work("while stopped")
      var messages = [world.sendFromMac()]
      if world.hostMayAct || world.hostFrozen { messages.append(world.sendFromHost()) }
      let outcome = try await settle(world)
      isPast = !world.isStruck
      // Dead before the record was first written, it never began.
      let began = outcome != nil || world.owner.owner == direction.newOwner
      if began { #expect(outcome == nil || outcome == .finished, note) }
      let owner = began ? direction.newOwner : direction.oldOwner
      expectOneOwner(world, owner, note)
      expectDeliveredOnce(messages, world, note)
      let live = owner == .host ? world.host.live : world.mac.live
      let before = direction == .toHost ? ["start"] : ["start", "on the host"]
      #expect(live?.edits == before + (worked ? ["while stopped"] : []), note)
    }
  }

  @Test(arguments: [Direction.toHost, .toMac], HandoverWorld.Fault.allCases)
  func stoppedAnywhereItCanBeCalledOff(
    _ direction: Direction, _ fault: HandoverWorld.Fault
  ) async throws {
    var isPast = false
    for point in 0..<Self.points where !isPast {
      let world = try await world(readyFor: direction)
      defer { world.remove() }
      let macBefore = world.mac.live
      let hostBefore = world.host.live
      world.fail(at: point, fault)
      _ = try? await begin(world, direction)
      let note: Comment = "\(direction) \(fault) at \(point), \(world.calls.last ?? "")"
      let worked = world.work("while stopped") ? ["while stopped"] : []
      let messages = [world.sendFromMac()]
      try await settle(world, cancelling: true)
      isPast = !world.isStruck

      let owner = world.owner.owner ?? .mac
      expectOneOwner(world, owner, note)
      expectDeliveredOnce(messages, world, note)
      guard owner == direction.oldOwner else { continue }
      let macWorked = direction == .toHost ? worked : []
      let hostWorked = direction == .toMac ? worked : []
      #expect(world.mac.live?.edits == macBefore.map { $0.edits + macWorked }, note)
      #expect(world.host.live?.edits == hostBefore.map { $0.edits + hostWorked }, note)
      #expect(world.hostRuns == (direction == .toMac), note)
      #expect(world.hostSettings == (direction == .toMac ? "the Mac's" : "its own"), note)
    }
  }

  /// The undo is itself stopped at every point.
  @Test(arguments: [Direction.toHost, .toMac], HandoverWorld.Fault.allCases)
  func anUndoStoppedAnywhereIsFinished(
    _ direction: Direction, _ fault: HandoverWorld.Fault
  ) async throws {
    var isPast = false
    for point in 0..<40 where !isPast {
      let world = try await world(readyFor: direction)
      defer { world.remove() }
      // Out of reach with `own` asked for: the longest undo there is.
      world.delaysOwn = direction.newOwner
      guard case .waiting = try await begin(world, direction) else {
        Issue.record("it did not wait")
        return
      }
      let messages = [world.sendFromMac()]
      world.fail(at: point, fault)
      _ = try? await world.engine().cancel(project)
      let note: Comment = "\(direction) \(fault) at \(point), \(world.calls.last ?? "")"
      try await settle(world, cancelling: true)
      isPast = !world.isStruck
      world.arrive()

      expectOneOwner(world, direction.oldOwner, note)
      expectDeliveredOnce(messages, world, note)
    }
  }

  /// There is nothing to call off, so nothing may be remembered that stops the next one.
  @Test
  func callingOffNothingDoesNotStopTheNextHandover() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let engine = world.engine()
    #expect(try await engine.cancel(project) == nil)
    #expect(try await engine.handOver(project, confirmed: []) == .finished)
    // Just after a pass has ended.
    #expect(try await engine.cancel(project) == nil)
    #expect(try await engine.takeBack(project) == .finished)
  }

  @Test
  func callingOffADamagedRecordDoesNotStopTheNextHandover() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let engine = world.engine()
    let records = HandoverRecords(directory: world.directory)
    try records.save(HandoverRecord(direction: .toHost, macName: project))
    let url = records.url(forMacName: project)
    try Data("{".utf8).write(to: url)
    await #expect(throws: HandoverRecords.RecordError.self) { try await engine.cancel(project) }
    try FileManager.default.removeItem(at: url)
    #expect(try await engine.handOver(project, confirmed: []) == .finished)
  }

  /// While a pass runs, on the same engine, from inside one of its steps.
  @Test
  func aRunningHandoverStopsAtItsNextStep() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let asked = Asked()
    let engine = HandoverEngine(
      records: world.records, mac: HandoverWorld.Mac(world: world),
      host: HandoverWorld.Host(world: world), isEnabled: { true },
      pause: { _ in try await asked.cancel() })
    await asked.use { [project] in _ = try await engine.cancel(project) }
    #expect(
      try await engine.handOver(project, confirmed: []) == .undone("it was called off"))
    expectOneOwner(world, .mac, "called off")
    #expect(try await engine.handOver(project, confirmed: []) == .undone("it was called off"))
  }

  private actor Asked {
    private var call: (@Sendable () async throws -> Void)?
    func use(_ call: @escaping @Sendable () async throws -> Void) { self.call = call }
    func cancel() async throws { try await call?() }
  }

  // MARK: - Calls that were given up on

  /// Each call in turn gets to its work only later: after so many more calls, or when all is
  /// over.
  @Test(arguments: [Direction.toHost, .toMac], [false, true])
  func aLateCallChangesNothing(_ direction: Direction, _ isCalledOff: Bool) async throws {
    var ignored = Set<String>()
    for lateBy in [1, 2, 4, 7, nil] {
      var isPast = false
      for point in 0..<Self.points where !isPast {
        let world = try await world(readyFor: direction)
        defer { world.remove() }
        let macBefore = world.mac.live
        let hostBefore = world.host.live
        world.lateBy = lateBy
        world.fail(at: point, .late)
        _ = try await begin(world, direction)
        let note: Comment = "\(direction) late at \(point) by \(lateBy ?? -1)"
        let messages = [world.sendFromMac()]
        try await settle(world, cancelling: isCalledOff)
        isPast = !world.isStruck
        world.arrive()
        ignored.formUnion(world.ignored)

        let owner = world.owner.owner ?? .mac
        if !isCalledOff { #expect(owner == direction.newOwner, note) }
        expectOneOwner(world, owner, note)
        expectDeliveredOnce(messages, world, note)
        guard owner == direction.oldOwner else { continue }
        #expect(world.mac.live?.edits == macBefore?.edits, note)
        #expect(world.host.live?.edits == hostBefore?.edits, note)
        #expect(world.hostRuns == (direction == .toMac), note)
        #expect(world.hostSettings == (direction == .toMac ? "the Mac's" : "its own"), note)
      }
    }
    // Otherwise the calls were never late enough to matter.
    #expect(ignored.contains(direction == .toHost ? "mac freeze" : "host freeze"))
    #expect(ignored.contains(direction == .toHost ? "host install" : "mac install"))
  }

  /// The host has then seen a call of the undo, and must still take the steps after `own`.
  @Test(arguments: [Direction.toHost, .toMac])
  func calledOffAfterAWonOwnEveryLaterStepStillCounts(_ direction: Direction) async throws {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    world.fail(at: try await pointOf("host own", in: direction), .cutAfter)
    guard case .waiting = try await begin(world, direction) else {
      Issue.record("it did not wait")
      return
    }
    let message = world.sendFromMac()
    let before = world.calls.count
    #expect(try await world.engine().cancel(project) == .finished)
    #expect(world.calls[before...].contains("host owner"))
    #expect(world.ignored.isEmpty)
    #expect(world.opened == direction.newOwner)
    expectOneOwner(world, direction.newOwner, "it had won")
    expectDeliveredOnce([message], world, "it had won")
  }

  @Test(arguments: [Direction.toHost, .toMac])
  func theHostIsToldThatAnAttemptIsOver(_ direction: Direction) async throws {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    let before = world.closed.count
    world.delaysOwn = direction.newOwner
    _ = try await begin(world, direction)
    _ = try await world.engine().cancel(project)
    #expect(world.closed.count == before + 1)
    world.delaysOwn = nil
    #expect(try await begin(world, direction) == .finished)
    #expect(world.closed.count == before + 2)
  }

  // MARK: - Condition A: an `own` that arrives late

  @Test(arguments: [Direction.toHost, .toMac])
  func anOwnThatArrivesAfterTheUndoLoses(_ direction: Direction) async throws {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    // Without one of its own the undo removes the daemon, and that alone refuses the request.
    world.startHostDaemon()
    world.delaysOwn = direction.newOwner
    let number = world.owner.number
    _ = try await begin(world, direction)
    #expect(!world.macMayLaunch && !world.hostMayAct)

    guard case .undone = try await world.engine().cancel(project) else {
      Issue.record("it was not undone")
      return
    }
    world.arrive()
    #expect(world.owner.owner == direction.oldOwner)
    #expect(world.owner.number > number)
    expectOneOwner(world, direction.oldOwner, "after the late own")
  }

  @Test(arguments: [Direction.toHost, .toMac])
  func anOwnThatArrivesBeforeTheUndoWins(_ direction: Direction) async throws {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    world.delaysOwn = direction.newOwner
    _ = try await begin(world, direction)
    world.arrive()
    #expect(try await world.engine().cancel(project) == .finished)
    expectOneOwner(world, direction.newOwner, "the own had won")
  }

  // MARK: - Condition B: a fence without an answer

  @Test(arguments: [HandoverWorld.Fault.cutBefore, .cutAfter])
  func theMacThawsWithoutKnowingWhetherTheFenceWasSet(_ fault: HandoverWorld.Fault) async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let fence = try await pointOf("host fence", in: .toHost)
    world.fail(at: fence, fault)
    _ = try await begin(world, .toHost)
    let message = world.sendFromMac()
    world.isLinked = false
    world.pass(HandoverEngine.undoesAfter)

    guard case .waiting = try await world.engine().resume(project) else {
      Issue.record("the host's part of the undo cannot be done yet")
      return
    }
    #expect(world.macMayEdit)
    #expect(world.delivered[message] == 1)
    #expect(world.seen == 0)

    world.isLinked = true
    try await settle(world)
    expectOneOwner(world, .mac, "\(fault)")
  }

  @Test
  func aFirstHandoverThatIsUndoneLeavesNoRecord() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    // Something else on the Mac may have read the fence's number in the meantime.
    world.macSees(1)
    world.damagesCopies = true
    guard case .undone(let reason) = try await begin(world, .toHost) else {
      Issue.record("it was not undone")
      return
    }
    #expect(reason.contains("not the same"))
    #expect(world.owner == HandoverOwner(number: 0))
    #expect(world.seen == 0)
    expectOneOwner(world, .mac, "undone")
  }

}

// MARK: - Refusals and waiting

extension HandoverEngineTests {
  @Test
  func aHandoverIsRefusedBeforeAnythingChanges() async throws {
    let changes: [(String, (HandoverWorld) -> Void)] = [
      ("769 KiB", { $0.graphBytes = HandoverEngine.largestGraphBytes + 1_024 }),
      ("3 loops", { $0.foreignGraph = "3 loops" }),
      ("Update it there first", { $0.takesSettings = false }),
      ("Second", { $0.otherWorkspace = "Second" }),
      ("/srv/other", { $0.otherProjects = ["/srv/other"] }),
    ]
    for (words, change) in changes {
      let world = try await world(readyFor: .toHost)
      defer { world.remove() }
      change(world)
      guard case .undone(let reason) = try await begin(world, .toHost) else {
        Issue.record("it was not refused")
        return
      }
      #expect(reason.contains(words))
      #expect(world.owner.number == 0)
      #expect(!world.calls.contains("mac freeze"))
      expectOneOwner(world, .mac, "refused")
    }
  }

  @Test
  func aPersonIsShownWhichOtherProjectsGetTheSettings() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    world.otherProjects = ["/srv/other"]
    let preview = try await world.engine().preview(project)
    #expect(preview == HandoverPreview(refusal: nil, otherProjects: ["/srv/other"]))
    #expect(try HandoverRecords(directory: world.directory).load(project) == nil)
    let outcome = try await world.engine().handOver(project, confirmed: preview.otherProjects)
    #expect(outcome == .finished)
    #expect(world.hostSettings == "the Mac's")
  }

  @Test
  func onlyAHandoverNeedsTheRamp() async throws {
    let world = try await world(readyFor: .toMac)
    defer { world.remove() }
    world.isEnabled = false
    await #expect(throws: HandoverEngine.StartError.notEnabled) {
      try await begin(world, .toHost)
    }
    #expect(try await begin(world, .toMac) == .finished)
    expectOneOwner(world, .mac, "taken back")
  }

  /// With the ramp off the host refuses to be made the owner, so nothing can finish it.
  @Test
  func turningTheRampOffHalfwayUndoesOrGoesOn() async throws {
    var isPast = false
    for point in 0..<Self.points where !isPast {
      let world = try await world(readyFor: .toHost)
      defer { world.remove() }
      world.fail(at: point, .cutAfter)
      _ = try await begin(world, .toHost)
      let hadWon = world.owner.owner == .host
      world.isEnabled = false
      try await settle(world)
      isPast = !world.isStruck
      expectOneOwner(world, hadWon ? .host : .mac, "off after \(point)")
    }
  }

  @Test
  func aRollbackWaitsForAHostThatIsAwayAndLeavesItAlone() async throws {
    let world = try await world(readyFor: .toMac)
    defer { world.remove() }
    world.isLinked = false
    guard case .waiting = try await begin(world, .toMac) else {
      Issue.record("it did not wait")
      return
    }
    world.pass(86_400)
    world.work("while the Mac was away")
    #expect(try await world.engine().resume(project) == .waiting("offline"))
    let record = try #require(try HandoverRecords(directory: world.directory).load(project))
    #expect(record.explanation.contains("once its host can be reached"))
    #expect(record.mayCancel)
    world.isLinked = true
    #expect(try await world.engine().resume(project) == .finished)
    #expect(world.mac.live?.edits == ["start", "on the host", "while the Mac was away"])
    expectOneOwner(world, .mac, "taken back")
  }

  /// Only the host's own tidying is left, and it stays recorded until the host is back.
  @Test
  func aHostThatNeverComesBackDoesNotHoldUpTheMac() async throws {
    let world = try await world(readyFor: .toMac)
    defer { world.remove() }
    let letGo = try await pointOf("host let go", in: .toMac)
    world.fail(at: letGo, .killBefore)
    _ = try? await begin(world, .toMac)
    world.isLinked = false
    for _ in 0..<5 {
      world.restartMac()
      world.pass(86_400)
      guard case .waiting = try await world.engine().resume(project) else {
        Issue.record("it gave the last step up")
        return
      }
      #expect(world.macMayEdit)
      let message = world.sendFromMac()
      #expect(world.delivered[message] == 1)
      let record = try #require(try HandoverRecords(directory: world.directory).load(project))
      #expect(record.step == .letGo)
      #expect(!record.mayCancel && record.needsHostConnection)
      #expect(record.explanation.contains("This Mac owns the project"))
    }
    #expect(world.hostKnowsMacName)
    world.isLinked = true
    #expect(try await world.engine().resume(project) == .finished)
    #expect(!world.hostKnowsMacName)
    expectOneOwner(world, .mac, "the host came back")
  }

  @Test
  func aHostThatThawedItselfIsCopiedAgain() async throws {
    let world = try await world(readyFor: .toMac)
    defer { world.remove() }
    let install = try await pointOf("mac install", in: .toMac)
    world.fail(at: install, .killAfter)
    _ = try? await begin(world, .toMac)
    #expect(world.hostFrozen)
    world.hostThawsItself()
    world.work("after the thaw")
    try await settle(world)
    #expect(world.mac.live?.edits == ["start", "on the host", "after the thaw"])
    expectOneOwner(world, .mac, "taken back")
  }

  /// It can end its own freeze at any time until the owner changes.
  @Test(arguments: ["host bundle", "mac stage", "mac manifest", "mac install"])
  func aHostThatThawedItselfIsCopiedAgain(whenMacDiesBefore call: String) async throws {
    let world = try await world(readyFor: .toMac)
    defer { world.remove() }
    world.fail(at: try await pointOf(call, in: .toMac), .killBefore)
    _ = try? await begin(world, .toMac)
    #expect(world.hostFrozen)
    world.hostThawsItself()
    world.work("after the thaw")
    try await settle(world)
    #expect(world.mac.live?.edits == ["start", "on the host", "after the thaw"])
    expectOneOwner(world, .mac, "taken back")
  }

  @Test
  func theHostHasTheSettingsRightBeforeItBecomesTheOwner() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    world.fail(at: try await pointOf("pause", in: .toHost), .killBefore)
    _ = try? await begin(world, .toHost)
    let before = world.calls.count
    #expect(try await settle(world) == .finished)
    let after = world.calls[before...].filter { $0.hasPrefix("host ") }
    #expect(after.prefix(2) == ["host send settings", "host own"])
  }

  /// The program that removes the copy goes with the service.
  @Test
  func anUndoRemovesTheCopyBeforeTheProgramThatDoesIt() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    world.fail(at: try await pointOf("host start service", in: .toHost), .killAfter)
    _ = try? await begin(world, .toHost)
    try await settle(world, cancelling: true)
    let undo = world.calls.filter {
      ["host put back", "host discard", "host remove service"].contains($0)
    }
    #expect(undo == ["host put back", "host discard", "host remove service"])
    expectOneOwner(world, .mac, "undone")
  }

  @Test
  func anotherMacsHandoverIsNotOverruled() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let service = try await pointOf("host start service", in: .toHost)
    world.fail(at: service, .killAfter)
    _ = try? await begin(world, .toHost)
    world.anotherMacTakesOver()
    let number = world.owner.number
    guard case .undone = try await settle(world) else {
      Issue.record("it was not undone")
      return
    }
    #expect(world.owner.number == number)
    #expect(!world.macMayLaunch && !world.hostMayAct)
  }

  @Test
  func aDamagedRecordIsKeptAndStopsTheProject() async throws {
    let world = try await world(readyFor: .toHost)
    defer { world.remove() }
    let records = HandoverRecords(directory: world.directory)
    try records.save(HandoverRecord(direction: .toHost, macName: project))
    let url = records.url(forMacName: project)
    try Data("{".utf8).write(to: url)
    #expect(records.macHolds(project))
    #expect(records.all().damaged == [url.lastPathComponent])
    await #expect(throws: HandoverRecords.RecordError.self) { try await begin(world, .toHost) }
    #expect(try Data(contentsOf: url) == Data("{".utf8))
  }

  func pointOf(_ call: String, in direction: Direction) async throws -> Int {
    let world = try await world(readyFor: direction)
    defer { world.remove() }
    let before = world.calls.count
    _ = try await begin(world, direction)
    return try #require(world.calls[before...].firstIndex(of: call)) - before
  }
}
