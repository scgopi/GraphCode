import Foundation

/// Hands a project to its host, or takes it back, one recorded step at a time.
///
/// The host's ownership record decides who owns the project. Until `own` a handover can be
/// undone; once it has won it only goes forward. While its answer is missing neither side may
/// act, and reading the record is not enough to settle it: the request can still be waiting
/// on the host. See `settle`.
actor HandoverEngine {
  enum Outcome: Equatable, Sendable {
    case finished
    case undone(String)
    /// Nothing more can be done now. `resume` goes on from here.
    case waiting(String)
  }

  enum StartError: Error, Equatable {
    case notEnabled
    case underWay
  }

  /// v2 frames stop at 1 MiB, and the graph has to have room to grow.
  static let largestGraphBytes = 768 * 1_024
  /// A launch that passed its first owner check before the fence has ended by then.
  static let fenceSettles: Duration = .seconds(30)
  static let undoesAfter: TimeInterval = 300
  /// The host may thaw itself during a rollback. More often than this in one pass is a fault.
  static let mostRestarts = 3

  private let records: HandoverRecords
  private let mac: any HandoverMac
  private let host: any HandoverHost
  private let isEnabled: @Sendable () -> Bool
  private let now: @Sendable () -> Date
  private let pause: @Sendable (Duration) async throws -> Void

  private var busy: Set<String> = []
  private var cancelled: Set<String> = []

  init(
    records: HandoverRecords, mac: any HandoverMac, host: any HandoverHost,
    isEnabled: @escaping @Sendable () -> Bool = { RemoteDaemons.isRampedOn },
    now: @escaping @Sendable () -> Date = { Date() },
    pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.records = records
    self.mac = mac
    self.host = host
    self.isEnabled = isEnabled
    self.now = now
    self.pause = pause
  }

  /// What a handover would find, for the question a person is asked first. Changes nothing.
  func preview(_ macName: String) async throws -> HandoverPreview {
    let record = HandoverRecord(
      direction: .toHost, macName: ProjectRegistry.canonicalize(macName))
    let state = try await bounded(limit) { [host] in try await host.inspect(record) }
    return HandoverPreview(
      refusal: try await refusal(of: record, state), otherProjects: state.otherProjects,
      startsAfterReboot: state.startsAfterReboot)
  }

  /// Calling this means that a person confirmed the warning: every other Mac which opened the
  /// project has to be updated first, and this Mac's settings will apply to `otherProjects`,
  /// as `preview` named them.
  func handOver(_ macName: String, confirmed otherProjects: [String]) async throws -> Outcome {
    guard isEnabled() else { throw StartError.notEnabled }
    return try await start(
      HandoverRecord(
        direction: .toHost, macName: ProjectRegistry.canonicalize(macName),
        confirmedProjects: otherProjects))
  }

  /// Never behind the ramp.
  func takeBack(_ macName: String) async throws -> Outcome {
    try await start(
      HandoverRecord(direction: .toMac, macName: ProjectRegistry.canonicalize(macName)))
  }

  private func start(_ record: HandoverRecord) async throws -> Outcome {
    guard !busy.contains(record.macName), try records.load(record.macName) == nil else {
      throw StartError.underWay
    }
    try records.save(record)
    return try await drive(record)
  }

  /// Goes on with what was interrupted. Nil when there is nothing.
  func resume(_ macName: String) async throws -> Outcome? {
    let macName = ProjectRegistry.canonicalize(macName)
    guard !busy.contains(macName) else { return .waiting("it is already being worked on") }
    guard let record = try records.load(macName) else { return nil }
    return try await drive(record)
  }

  /// Calls it off. A pass that is running stops at its next step. A handover whose `own` has
  /// won goes on instead, and says so with its outcome.
  func cancel(_ macName: String) async throws -> Outcome? {
    let macName = ProjectRegistry.canonicalize(macName)
    guard !busy.contains(macName) else {
      cancelled.insert(macName)
      return .waiting("it stops at the next step")
    }
    guard let record = try records.load(macName) else { return nil }
    return try await drive(record, isCalledOff: true)
  }

  /// Whether a pass was at work, which then stops at its next step.
  func markCancelled(_ macName: String) -> Bool {
    let macName = ProjectRegistry.canonicalize(macName)
    guard busy.contains(macName) else { return false }
    cancelled.insert(macName)
    return true
  }

  // MARK: - Passes

  /// `cancelled` names only projects in `busy`: a mark left behind would call off the next
  /// handover.
  private func drive(
    _ start: HandoverRecord, isCalledOff: Bool = false
  ) async throws -> Outcome {
    busy.insert(start.macName)
    if isCalledOff { cancelled.insert(start.macName) }
    defer {
      busy.remove(start.macName)
      cancelled.remove(start.macName)
    }
    var record = start
    var restarts = 0
    while true {
      if record.undo == nil, let reason = reasonToUndo(record) {
        try beginUndo(&record, because: reason)
      }
      do {
        if record.undo != nil {
          if try await undo(&record) {
            try records.remove(record.macName)
            return .undone(record.undo?.reason ?? "")
          }
          continue
        }
        try await perform(&record)
        record.trouble = nil
        record.waitingSince = nil
        guard let next = record.nextStep else {
          try records.remove(record.macName)
          return .finished
        }
        record.step = next
        try records.save(record)
      } catch HandoverFailure.unreachable(let reason) {
        let outcome = try wait(&record, because: reason)
        // Called off while this pass was running: nobody else will come back for it.
        guard record.mayCancel, cancelled.contains(record.macName) else { return outcome }
      } catch HandoverFailure.refused(let reason) {
        guard record.mayCancel else { return try wait(&record, because: reason) }
        try beginUndo(&record, because: reason)
      } catch HandoverFailure.ownerChanged(let owner) {
        guard record.undo == nil else {
          return try wait(&record, because: "the project's owner changed in the meantime")
        }
        // The number has moved on, so no copy of this `own` can win any more.
        record.own = nil
        if record.direction == .toMac, record.hasReached(.copy), !record.hasReached(.take),
          owner.owner == .host
        {
          // The host thawed itself and has worked since, so the copy is old.
          restarts += 1
          record.round += 1
          record.step = .freeze
          record.firstNumber = owner.number
          record.manifest = nil
          try records.save(record)
          guard restarts < Self.mostRestarts else {
            return try wait(&record, because: "the host went on working before the copy was used")
          }
        } else {
          try beginUndo(&record, because: "another Mac changed who owns the project")
        }
      }
    }
  }

  private func reasonToUndo(_ record: HandoverRecord) -> String? {
    guard record.mayCancel else { return nil }
    if cancelled.contains(record.macName) { return "it was called off" }
    guard record.direction == .toHost else { return nil }
    if !isEnabled() { return "remote daemons were turned off" }
    if let since = record.waitingSince, record.own == nil,
      now().timeIntervalSince(since) >= Self.undoesAfter
    {
      return "the host could not be reached"
    }
    return nil
  }

  private func beginUndo(_ record: inout HandoverRecord, because reason: String) throws {
    record.undo = .init(reason: reason)
    record.round += 1
    record.trouble = nil
    record.waitingSince = nil
    try records.save(record)
  }

  private func wait(_ record: inout HandoverRecord, because reason: String) throws -> Outcome {
    record.trouble = reason
    record.waitingSince = record.waitingSince ?? now()
    try records.save(record)
    return .waiting(reason)
  }

  // MARK: - Steps

  private var limit: Duration { .seconds(120) }

  private func perform(_ record: inout HandoverRecord) async throws {
    let toHost = record.direction == .toHost
    let source: any HandoverSide = toHost ? mac : host
    let target: any HandoverSide = toHost ? host : mac
    let current = record
    switch record.step {
    case .check: try await check(&record)
    case .hold: try await bounded(.seconds(600)) { [mac] in try await mac.hold(current) }
    case .hostFiles:
      try await bounded(.seconds(1_500)) { [host] in try await host.installFiles(current) }
    case .freeze: try await bounded(.seconds(300)) { try await source.freeze(current) }
    case .fence: try await fence(&record)
    case .copy:
      let bundle = try await bounded(.seconds(900)) { try await source.bundle(current) }
      record.manifest = bundle.manifest
      try records.save(record)
      let named = record
      try await bounded(.seconds(1_800)) { try await target.stage(bundle, named) }
    case .compare:
      let staged = try await bounded(.seconds(300)) { try await target.stagedManifest(current) }
      let again = try await bounded(.seconds(900)) { try await source.bundle(current) }.manifest
      guard let manifest = record.manifest, staged == manifest, again == manifest else {
        throw HandoverFailure.refused("the copy is not the same as the project")
      }
    case .install: try await bounded(.seconds(300)) { try await target.install(current) }
    case .service:
      try await bounded(.seconds(1_500)) { [host] in try await host.startService(current) }
    case .settings:
      try await bounded(limit) { [host] in try await host.sendSettings(current) }
    case .own: try await own(&record)
    case .take:
      guard let number = record.ownedNumber else {
        throw HandoverFailure.refused("the new owner's number is missing")
      }
      try await bounded(limit) { [mac] in
        try await mac.note(number, current)
        try await mac.follow(current.direction.newOwner, current)
      }
    case .start: try await bounded(.seconds(300)) { try await target.start(current) }
    case .letGo: try await bounded(limit) { [host] in try await host.letGo(current) }
    case .deliver:
      let isThere = try await bounded(.seconds(600)) { [mac] in try await mac.deliver(current) }
      // Without it the host goes on after a while.
      if toHost, isThere {
        try? await bounded(limit) { [host] in try await host.delivered(current) }
      }
    case .finish:
      // The host's daemon stays after the last project too, until a person removes it.
      try await bounded(limit) { try await target.discard(current) }
    case .close: try await bounded(limit) { [host] in try await host.close(current) }
    }
  }

  private func check(_ record: inout HandoverRecord) async throws {
    let current = record
    let state = try await bounded(limit) { [host] in try await host.inspect(current) }
    record.hostPath = state.path
    record.firstNumber = state.owner.number
    record.hostHadDaemon = state.hasDaemon
    guard record.direction == .toHost else {
      guard state.owner.owner == .host else {
        throw HandoverFailure.refused("the host does not own the project")
      }
      return
    }
    if let refusal = try await refusal(of: current, state) {
      throw HandoverFailure.refused(refusal)
    }
    let unseen = state.otherProjects.filter { !record.confirmedProjects.contains($0) }
    guard unseen.isEmpty else {
      throw HandoverFailure.refused(
        "the host also runs \(unseen.joined(separator: ", ")), which this Mac's settings would "
          + "apply to. Confirm that first")
    }
  }

  private func refusal(of record: HandoverRecord, _ state: HandoverHostState) async throws
    -> String?
  {
    if let refusal = state.refusal { return refusal }
    guard state.owner.owner != .host else { return "the host already owns the project" }
    guard state.takesSettings else {
      return "GraphCode on the host is too old to take this Mac's settings. Update it there first"
    }
    if let foreign = state.foreignGraph {
      return "GraphCode on the host already has something of its own for this folder: \(foreign)"
    }
    if let workspace = try await bounded(
      limit,
      { [mac] in
        try await mac.workspaceUsingHost(record)
      })
    {
      return "the workspace \(workspace) on this Mac uses the same host"
    }
    let bytes = try await bounded(limit) { [mac] in try await mac.graphBytes(record) }
    guard bytes <= Self.largestGraphBytes else {
      return "the project's graph is \(bytes / 1_024) KiB, and at most "
        + "\(Self.largestGraphBytes / 1_024) KiB can be handed over"
    }
    return nil
  }

  /// Raises the number while the Mac still owns the project, and does not note it, so that
  /// no launch script started from here on finds itself the owner.
  private func fence(_ record: inout HandoverRecord) async throws {
    guard let first = record.firstNumber else {
      throw HandoverFailure.refused("the owner's number is missing")
    }
    let attempt = record.fence ?? UUID()
    record.fence = attempt
    record.fenceRequests += 1
    try records.save(record)
    let current = record
    record.fencedNumber = try await bounded(limit) { [host] in
      try await host.setOwner(.mac, expecting: first, attempt: attempt, current)
    }
  }

  private func own(_ record: inout HandoverRecord) async throws {
    guard let expected = record.numberToOwn else {
      throw HandoverFailure.refused("the owner's number is missing")
    }
    if record.own == nil {
      // From the start of this step, which is after the fence was answered. A restart waits
      // again.
      if record.direction == .toHost { try await pause(Self.fenceSettles) }
      if let reason = reasonToUndo(record) { throw HandoverFailure.refused(reason) }
      if record.direction == .toHost {
        // Again, because the connection may be another one by now. From here on the host may
        // open the project by itself.
        let current = record
        try await bounded(limit) { [host] in try await host.sendSettings(current) }
      }
      record.own = UUID()
      record.ownWasRequested = true
      try records.save(record)
    }
    guard let attempt = record.own else { return }
    let current = record
    record.ownedNumber = try await bounded(limit) { [host] in
      try await host.setOwner(
        current.direction.newOwner, expecting: expected, attempt: attempt, current)
    }
  }

  // MARK: - Undo

  /// Returns false when `own` turned out to have won: the handover goes on.
  private func undo(_ record: inout HandoverRecord) async throws -> Bool {
    while let undo = record.undo {
      if undo.step == .settle {
        guard try await settle(&record) else { return false }
      } else {
        try await perform(undo.step, &record)
      }
      let steps = HandoverRecord.UndoStep.allCases
      guard let index = steps.firstIndex(of: undo.step), index + 1 < steps.count else { break }
      record.undo?.step = steps[index + 1]
      record.trouble = nil
      record.waitingSince = nil
      try records.save(record)
    }
    return true
  }

  /// Makes a requested `own` impossible by raising the number it counts on. Reading that the
  /// old owner still owns the project proves nothing: the request can be waiting on the host
  /// for its lock.
  private func settle(_ record: inout HandoverRecord) async throws -> Bool {
    guard let attempt = record.own, let expected = record.numberToOwn else { return true }
    while true {
      let current = record
      let found = try await bounded(limit) { [host] in try await host.owner(current) }
      if found.by == attempt, found.number == expected + 1,
        found.owner == record.direction.newOwner
      {
        record.undo = nil
        record.round += 1
        record.step = .own
        record.ownedNumber = found.number
        record.trouble = nil
        record.waitingSince = nil
        guard let next = record.nextStep else { return false }
        record.step = next
        try records.save(record)
        return false
      }
      if found.number != expected {
        if let raise = record.raise, found.by == raise { record.raisedNumber = found.number }
        break
      }
      let raise = record.raise ?? UUID()
      record.raise = raise
      try records.save(record)
      let asking = record
      do {
        record.raisedNumber = try await bounded(limit) { [host] in
          try await host.raiseNumber(expecting: expected, attempt: raise, asking)
        }
        break
      } catch HandoverFailure.ownerChanged {
        continue
      }
    }
    record.own = nil
    return true
  }

  private func perform(
    _ step: HandoverRecord.UndoStep, _ record: inout HandoverRecord
  ) async throws {
    let current = record
    let toHost = record.direction == .toHost
    let target: any HandoverSide = toHost ? host : mac
    switch step {
    case .settle: break
    case .thaw:
      if toHost {
        guard record.hasReached(.freeze) else { return }
        try await bounded(.seconds(300)) { [mac] in try await mac.thaw(current) }
      } else {
        // The Mac first: what it holds may wait for the host like any other message.
        if record.hasReached(.hold) {
          try await bounded(.seconds(300)) { [mac] in try await mac.thaw(current) }
        }
        if record.hasReached(.freeze) {
          try await bounded(.seconds(300)) { [host] in try await host.thaw(current) }
        }
      }
    case .putBack:
      guard record.hasReached(.install) else { return }
      try await bounded(.seconds(300)) { try await target.putBack(current) }
    case .settings:
      guard record.hasReached(.settings), toHost else { return }
      try await bounded(limit) { [host] in try await host.restoreSettings(current) }
    case .service:
      guard toHost, record.hasReached(.service), !record.hostHadDaemon else { return }
      try await bounded(.seconds(300)) { [host] in try await host.removeService(current) }
    case .discard:
      guard record.hasReached(.copy) else { return }
      try await bounded(limit) { try await target.discard(current) }
    case .unfence: try await unfence(&record)
    case .close:
      // Before these the host has changed nothing that matters, and may be away for good.
      guard record.hasReached(toHost ? .fence : .freeze) else { return }
      try await bounded(limit) { [host] in try await host.close(current) }
    }
  }

  private func unfence(_ record: inout HandoverRecord) async throws {
    guard record.direction == .toHost, let attempt = record.fence, let first = record.firstNumber
    else { return }
    if record.fencedNumber == nil {
      // The answer was lost. Asking again settles it, and the same attempt counts once.
      do {
        try await fence(&record)
      } catch HandoverFailure.ownerChanged {
        return
      }
    }
    let current = record
    // A second copy of the request, still on its way, would make a removed record again.
    if first == 0, !record.ownWasRequested, record.fenceRequests == 1 {
      try await bounded(limit) { [host] in
        try await host.forgetOwner(attempt: attempt, current)
      }
      // Without a record there is no number, and one seen earlier would refuse every launch.
      try await bounded(limit) { [mac] in try await mac.note(0, current) }
    } else if let number = record.raisedNumber ?? record.fencedNumber {
      try await bounded(limit) { [mac] in try await mac.note(number, current) }
    }
  }

  /// A call that does not end counts as one without an answer.
  private func bounded<Value: Sendable>(
    _ limit: Duration, _ call: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let limit = HandoverTestLimit.shortened(limit)
    let result = await withDeadline(limit) { () async -> Result<Value, any Error> in
      do { return .success(try await call()) } catch { return .failure(error) }
    }
    guard let result else {
      throw HandoverFailure.unreachable("no answer within \(limit.components.seconds) seconds")
    }
    return try result.get()
  }
}
