import Foundation

@testable import GraphcodeKit

/// Two machines and the link between them, as far as a handover can see them. What is in
/// here is what would be on their disks, so a daemon that dies loses nothing but its place.
final class HandoverWorld: @unchecked Sendable {
  static let macName = "ssh://dev@host/srv/app"
  static let path = "/srv/app"

  enum Fault: Equatable, CaseIterable {
    /// The Mac's daemon dies before or after the call has done its work.
    case killBefore, killAfter
    /// The link is cut before the request arrives, or after the work with the answer lost.
    case cutBefore, cutAfter
    /// The engine gives up on the call, which gets to its work only when `arrive` is called
    /// or after `lateBy` more points.
    case late
  }

  /// What decides whether a call may still have its effect.
  enum Guard {
    case nothing
    case mac(HandoverRecord)
    case host(HandoverRecord)
    /// The ownership number does, and the host has seen the position.
    case number(HandoverRecord)
  }

  struct Killed: Error {}

  /// One machine's copy of the project.
  struct Copy: Equatable {
    var edits: [String]
    var mail: [UUID] = []
  }

  struct Machine {
    var live: Copy?
    var replaced: [UUID: Copy?] = [:]
    var staged: [UUID: HandoverBundle] = [:]
    var held: [UUID] = []
    /// Ids already applied, as `RelayLedger` keeps them.
    var ledger: Set<UUID> = []
  }

  private let lock = NSRecursiveLock()
  let directory: URL

  private(set) var mac = Machine(live: Copy(edits: ["start"]))
  private(set) var host = Machine()
  private(set) var owner = HandoverOwner(number: 0)
  private(set) var seen = 0
  private(set) var isDelegated = false
  private(set) var hostRuns = false
  private(set) var hostFrozen = false
  private(set) var hostKnowsMacName = false
  private(set) var hostSettings = "its own"
  private(set) var outbox: [UUID] = []
  private(set) var delivered: [UUID: Int] = [:]
  private(set) var violations: [String] = []
  private(set) var calls: [String] = []
  private(set) var pauses: [Duration] = []

  var isEnabled = true
  var isLinked = true
  var graphBytes = 1_000
  var foreignGraph: String?
  var takesSettings = true
  var otherProjects: [String] = []
  var otherWorkspace: String?
  var damagesCopies = false
  /// Requests for this owner reach the host only when `arrive` is called.
  var delaysOwn: ProjectOwnership.Owner?
  /// What the Mac held is on its way, and the host does not have it yet.
  var heldIsUnderWay = false
  var lateBy: Int?
  private var late: [() -> Void] = []
  private var lateAt: Int?
  private var lastRecord: HandoverRecord?
  private(set) var macFrozen = false
  private(set) var opened: ProjectOwnership.Owner?
  private(set) var hostHasFiles = false
  private(set) var closed: Set<UUID> = []
  private var hostSaw: [UUID: HandoverRecord.Position] = [:]
  /// Late calls that were left without effect.
  private(set) var ignored: [String] = []

  private var fault: (index: Int, kind: Fault)?
  private var points = 0
  private var isDead = false
  private(set) var clock = Date(timeIntervalSince1970: 1_000_000)

  init() {
    directory = URL(fileURLWithPath: "/tmp/gc-handover-\(UUID().uuidString.prefix(8))")
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func locked<Value>(_ body: () throws -> Value) rethrows -> Value {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }

  // MARK: - Faults

  /// Whether the point given to `fail` was reached. When it was not, no later one is either,
  /// and all of them make the same run without a fault.
  private(set) var isStruck = false

  func fail(at index: Int, _ kind: Fault) {
    locked {
      points = 0
      fault = (index, kind)
      isStruck = false
    }
  }

  /// How many points there were since the last `fail` or `countPoints`.
  func countPoints() -> Int {
    locked {
      defer { points = 0 }
      return points
    }
  }

  func restartMac() {
    locked {
      isDead = false
      fault = nil
    }
  }

  /// For another project, before this one is handed over.
  func startHostDaemon() { locked { hostRuns = true } }

  func macSees(_ number: Int) { locked { seen = number } }

  func pass(_ seconds: TimeInterval) { locked { clock += seconds } }

  private func call<Value>(
    _ name: String, remote: Bool, _ guarded: Guard = .nothing, _ work: @escaping () throws -> Value
  ) throws -> Value {
    try locked {
      if isDead { throw Killed() }
      calls.append(name)
      defer { checkOwners(name) }
      if remote, !isLinked { throw HandoverFailure.unreachable("offline") }
      let index = points
      points += 1
      if let lateAt, index >= lateAt { arrive() }
      let work = { [self] in
        try check(guarded, name)
        return try work()
      }
      guard let fault, fault.index == index else { return try work() }
      isStruck = true
      switch fault.kind {
      case .killBefore:
        isDead = true
        throw Killed()
      case .killAfter:
        _ = try work()
        isDead = true
        throw Killed()
      case .cutBefore:
        guard remote else { return try work() }
        self.fault = nil
        throw HandoverFailure.unreachable("cut")
      case .cutAfter:
        guard remote else { return try work() }
        self.fault = nil
        _ = try work()
        throw HandoverFailure.unreachable("cut")
      case .late:
        if case .nothing = guarded { return try work() }
        self.fault = nil
        late.append { _ = try? work() }
        lateAt = lateBy.map { index + $0 }
        throw HandoverFailure.unreachable("no answer in time")
      }
    }
  }

  private func check(_ guarded: Guard, _ name: String) throws {
    switch guarded {
    case .nothing: return
    case .number(let record):
      hostSaw[record.id] = max(hostSaw[record.id] ?? record.position, record.position)
    case .mac(let record):
      let current = try? plainRecords.load(Self.macName)
      guard let current, current.id == record.id, current.position == record.position else {
        ignored.append(name)
        throw HandoverFailure.refused("this step is over")
      }
    case .host(let record):
      let seen = hostSaw[record.id] ?? record.position
      guard record.position >= seen, !closed.contains(record.id) || name == "host close" else {
        ignored.append(name)
        throw HandoverFailure.refused("this step is over")
      }
      hostSaw[record.id] = record.position
    }
  }

  // MARK: - Who may act

  var records: HandoverRecords {
    var records = HandoverRecords(
      directory: directory,
      probe: { [self] record, isWritten in
        guard !isWritten else {
          if let record { checkPosition(record) }
          return
        }
        try call(
          "save \(record?.undo?.step.rawValue ?? record?.step.rawValue ?? "nothing")",
          remote: false
        ) {}
      })
    records.flushes = false
    return records
  }

  private func checkPosition(_ record: HandoverRecord) {
    locked {
      if let last = lastRecord, last.id == record.id {
        if record.position < last.position { violations.append("the position fell") }
        if record.round == last.round, (record.undo == nil) != (last.undo == nil) {
          violations.append("one round goes both ways")
        }
        if record.round == last.round, !record.hasReached(last.step) {
          violations.append("an earlier step in the same round")
        }
      }
      lastRecord = record
    }
  }

  private var plainRecords: HandoverRecords { HandoverRecords(directory: directory) }

  var macMayEdit: Bool {
    locked { !macFrozen && !isDelegated && !plainRecords.macHolds(Self.macName) && mac.live != nil }
  }

  var macMayLaunch: Bool {
    locked {
      let record = owner.owner.map {
        ProjectOwnership(number: owner.number, owner: $0, path: Self.path)
      }
      return macMayEdit && isLinked && ProjectOwnership.macVerdict(record, lastSeen: seen).mayAct
    }
  }

  var hostMayAct: Bool {
    locked { hostRuns && !hostFrozen && owner.owner == .host && host.live != nil }
  }

  private func checkOwners(_ name: String) {
    if hostMayAct, hostSettings != "the Mac's" {
      violations.append("the host may open the project without settings after \(name)")
    }
    if macMayEdit, hostMayAct { violations.append("both own the project after \(name)") }
  }

  /// Whoever may change the project does, which shows later whether its work got lost.
  /// Returns whether anybody could.
  @discardableResult
  func work(_ name: String) -> Bool {
    locked {
      checkOwners("work")
      defer { checkOwners("work") }
      guard macMayEdit || hostMayAct else { return false }
      if macMayEdit { mac.live?.edits.append(name) }
      if hostMayAct { host.live?.edits.append(name) }
      return true
    }
  }

  // MARK: - Messages

  func sendFromMac() -> UUID {
    locked {
      let id = UUID()
      if plainRecords.macHolds(Self.macName) {
        mac.held.append(id)
      } else if isDelegated {
        outbox.append(id)
      } else {
        apply(id, to: &mac)
      }
      return id
    }
  }

  /// From a loop on the host, once the host's daemon answers there.
  func sendFromHost() -> UUID {
    locked {
      let id = UUID()
      if hostFrozen { host.held.append(id) } else { apply(id, to: &host) }
      return id
    }
  }

  private func apply(_ id: UUID, to machine: inout Machine) {
    guard machine.ledger.insert(id).inserted else { return }
    machine.live?.mail.append(id)
    delivered[id, default: 0] += 1
  }

  private func drainOutbox() throws {
    guard isLinked else { throw HandoverFailure.unreachable("offline") }
    while let id = outbox.first {
      if hostFrozen { host.held.append(id) } else { apply(id, to: &host) }
      outbox.removeFirst()
    }
  }

  /// The link's own work between handovers.
  func followOutbox() { locked { try? drainOutbox() } }

  // MARK: - The host's record

  private func write(
    _ next: ProjectOwnership.Owner, expecting number: Int, attempt: UUID
  ) throws -> Int {
    if owner.by == attempt, owner.owner == next, owner.number == number + 1 { return owner.number }
    guard owner.number == number else { throw HandoverFailure.ownerChanged(owner) }
    if next == .host, !hostRuns { throw HandoverFailure.refused("the host has no daemon") }
    owner = HandoverOwner(number: number + 1, owner: next, by: attempt)
    checkOwners("own \(next)")
    return owner.number
  }

  /// Delivers the requests that were on their way all along.
  func arrive() {
    locked {
      let arrived = late
      late = []
      lateAt = nil
      for request in arrived {
        request()
        checkOwners("a late call")
      }
    }
  }

  func hostThawsItself() {
    locked {
      owner = HandoverOwner(number: owner.number + 1, owner: .host, by: UUID())
      thawHost()
    }
  }

  func anotherMacTakesOver() {
    locked { owner = HandoverOwner(number: owner.number + 1, owner: .mac, by: UUID()) }
  }

  private func thawHost() {
    hostFrozen = false
    let held = host.held
    host.held = []
    for id in held { apply(id, to: &host) }
  }

  // MARK: - Bundles

  private static func bundle(_ copy: Copy?) -> HandoverBundle {
    let copy = copy ?? Copy(edits: [])
    return HandoverBundle(files: [
      "graph": Data(copy.edits.joined(separator: "\n").utf8),
      "mail": Data(copy.mail.map(\.uuidString).joined(separator: "\n").utf8),
    ])
  }

  private static func copy(_ bundle: HandoverBundle) -> Copy {
    func lines(_ name: String) -> [String] {
      String(decoding: bundle.files[name] ?? Data(), as: UTF8.self)
        .split(separator: "\n").map(String.init)
    }
    return Copy(edits: lines("graph"), mail: lines("mail").compactMap(UUID.init(uuidString:)))
  }

  private func stage(_ bundle: HandoverBundle, _ id: UUID, on machine: inout Machine) {
    var bundle = bundle
    if damagesCopies { bundle.files["graph"] = Data("damaged".utf8) }
    machine.staged[id] = bundle
  }

  private func install(_ id: UUID, on machine: inout Machine) throws {
    guard let bundle = machine.staged[id] else {
      throw HandoverFailure.refused("nothing is staged")
    }
    if machine.replaced[id] == nil { machine.replaced[id] = .some(machine.live) }
    machine.live = Self.copy(bundle)
  }

  private func putBack(_ id: UUID, on machine: inout Machine) {
    guard let before = machine.replaced.removeValue(forKey: id) else { return }
    machine.live = before
  }

}

// MARK: - Engine

extension HandoverWorld {
  func engine() -> HandoverEngine {
    HandoverEngine(
      records: records, mac: Mac(world: self), host: Host(world: self),
      isEnabled: { [self] in locked { isEnabled } }, now: { [self] in locked { clock } },
      pause: { [self] duration in
        try call("pause", remote: false) {}
        locked { pauses.append(duration) }
      })
  }

  struct Mac: HandoverMac {
    let world: HandoverWorld

    func freeze(_ record: HandoverRecord) async throws {
      try world.call("mac freeze", remote: false, .mac(record)) { world.macFrozen = true }
    }

    func thaw(_ record: HandoverRecord) async throws {
      try world.call("mac thaw", remote: false, .mac(record)) {
        let held = world.mac.held
        if record.direction == .toHost {
          for id in held { world.apply(id, to: &world.mac) }
        } else {
          world.outbox += held.filter { !world.outbox.contains($0) }
        }
        world.mac.held = []
        world.macFrozen = false
      }
    }

    func bundle(_ record: HandoverRecord) async throws -> HandoverBundle {
      try world.call("mac bundle", remote: false) { HandoverWorld.bundle(world.mac.live) }
    }

    func stage(_ bundle: HandoverBundle, _ record: HandoverRecord) async throws {
      try world.call("mac stage", remote: false, .mac(record)) {
        world.stage(bundle, record.id, on: &world.mac)
      }
    }

    func stagedManifest(_ record: HandoverRecord) async throws -> String? {
      try world.call("mac manifest", remote: false) { world.mac.staged[record.id]?.manifest }
    }

    func install(_ record: HandoverRecord) async throws {
      try world.call("mac install", remote: false, .mac(record)) {
        try world.install(record.id, on: &world.mac)
      }
    }

    func putBack(_ record: HandoverRecord) async throws {
      try world.call("mac put back", remote: false, .mac(record)) {
        world.putBack(record.id, on: &world.mac)
      }
    }

    func discard(_ record: HandoverRecord) async throws {
      try world.call("mac discard", remote: false, .mac(record)) {
        world.mac.staged[record.id] = nil
      }
    }

    func start(_ record: HandoverRecord) async throws {
      try world.call("mac start", remote: false, .mac(record)) {
        world.macFrozen = false
        world.opened = .mac
      }
    }

    func graphBytes(_ record: HandoverRecord) async throws -> Int {
      try world.call("mac size", remote: false) { world.graphBytes }
    }

    func workspaceUsingHost(_ record: HandoverRecord) async throws -> String? {
      try world.call("mac workspaces", remote: false) { world.otherWorkspace }
    }

    func hold(_ record: HandoverRecord) async throws {
      try world.call("mac hold", remote: true, .mac(record)) { try world.drainOutbox() }
    }

    func note(_ number: Int, _ record: HandoverRecord) async throws {
      try world.call("mac note", remote: false, .mac(record)) { world.seen = number }
    }

    func follow(_ owner: ProjectOwnership.Owner, _ record: HandoverRecord) async throws {
      try world.call("mac follow", remote: false, .mac(record)) {
        world.isDelegated = owner == .host
        if owner == .host { world.hostKnowsMacName = true }
      }
    }

    func deliver(_ record: HandoverRecord) async throws -> Bool {
      let toHost = record.direction == .toHost
      while let id = world.locked({ world.mac.held.first }) {
        try world.call("mac deliver", remote: toHost, .mac(record)) {
          if toHost {
            world.apply(id, to: &world.host)
          } else {
            world.apply(id, to: &world.mac)
          }
        }
        world.locked { world.mac.held.removeAll { $0 == id } }
      }
      return !world.heldIsUnderWay
    }
  }

  struct Host: HandoverHost {
    let world: HandoverWorld

    func freeze(_ record: HandoverRecord) async throws {
      try world.call("host freeze", remote: true, .host(record)) { world.hostFrozen = true }
    }

    func thaw(_ record: HandoverRecord) async throws {
      try world.call("host thaw", remote: true, .host(record)) { world.thawHost() }
    }

    func bundle(_ record: HandoverRecord) async throws -> HandoverBundle {
      try world.call("host bundle", remote: true) {
        guard world.hostFrozen else { throw HandoverFailure.ownerChanged(world.owner) }
        return HandoverWorld.bundle(world.host.live)
      }
    }

    func stage(_ bundle: HandoverBundle, _ record: HandoverRecord) async throws {
      try world.call("host stage", remote: true, .host(record)) {
        world.stage(bundle, record.id, on: &world.host)
      }
    }

    func stagedManifest(_ record: HandoverRecord) async throws -> String? {
      try world.call("host manifest", remote: true) { world.host.staged[record.id]?.manifest }
    }

    func install(_ record: HandoverRecord) async throws {
      try world.call("host install", remote: true, .host(record)) {
        try world.install(record.id, on: &world.host)
      }
    }

    func putBack(_ record: HandoverRecord) async throws {
      try world.call("host put back", remote: true, .host(record)) {
        world.putBack(record.id, on: &world.host)
      }
    }

    func discard(_ record: HandoverRecord) async throws {
      try world.call("host discard", remote: true, .host(record)) {
        world.host.staged[record.id] = nil
      }
    }

    func start(_ record: HandoverRecord) async throws {
      try world.call("host start", remote: true, .host(record)) { world.opened = .host }
    }

    func inspect(_ record: HandoverRecord) async throws -> HandoverHostState {
      try world.call("host inspect", remote: true) {
        HandoverHostState(
          path: HandoverWorld.path, owner: world.owner, hasDaemon: world.hostRuns,
          takesSettings: world.takesSettings, otherProjects: world.otherProjects,
          foreignGraph: world.foreignGraph)
      }
    }

    func owner(_ record: HandoverRecord) async throws -> HandoverOwner {
      try world.call("host owner", remote: true, .host(record)) { world.owner }
    }

    func setOwner(
      _ owner: ProjectOwnership.Owner, expecting number: Int, attempt: UUID,
      _ record: HandoverRecord
    ) async throws -> Int {
      let isOwn = record.own == attempt
      return try world.call(isOwn ? "host own" : "host fence", remote: true, .number(record)) {
        if isOwn, world.delaysOwn == owner {
          world.late.append { [world] in
            _ = try? world.write(owner, expecting: number, attempt: attempt)
          }
          throw HandoverFailure.unreachable("no answer yet")
        }
        return try world.write(owner, expecting: number, attempt: attempt)
      }
    }

    func raiseNumber(
      expecting number: Int, attempt: UUID, _ record: HandoverRecord
    ) async throws -> Int {
      try world.call("host raise", remote: true, .number(record)) {
        guard let owner = world.owner.owner else {
          throw HandoverFailure.refused("there is no record to raise")
        }
        return try world.write(owner, expecting: number, attempt: attempt)
      }
    }

    func forgetOwner(attempt: UUID, _ record: HandoverRecord) async throws {
      try world.call("host forget owner", remote: true, .host(record)) {
        guard world.owner.number == 1, world.owner.by == attempt else { return }
        world.owner = HandoverOwner(number: 0)
      }
    }

    func installFiles(_ record: HandoverRecord) async throws {
      try world.call("host install files", remote: true, .host(record)) {
        world.hostHasFiles = true
      }
    }

    func close(_ record: HandoverRecord) async throws {
      try world.call("host close", remote: true, .host(record)) { world.closed.insert(record.id) }
    }

    func startService(_ record: HandoverRecord) async throws {
      try world.call("host start service", remote: true, .host(record)) {
        guard world.hostHasFiles else { throw HandoverFailure.refused("the files are missing") }
        world.hostRuns = true
      }
    }

    func sendSettings(_ record: HandoverRecord) async throws {
      try world.call("host send settings", remote: true, .host(record)) {
        world.hostSettings = "the Mac's"
      }
    }

    func restoreSettings(_ record: HandoverRecord) async throws {
      try world.call("host restore settings", remote: true, .host(record)) {
        world.hostSettings = "its own"
      }
    }

    func removeService(_ record: HandoverRecord) async throws {
      try world.call("host remove service", remote: true, .host(record)) {
        guard world.owner.owner != .host else { return }
        world.hostRuns = false
      }
    }

    func delivered(_ record: HandoverRecord) async throws {
      try world.call("host delivered", remote: true, .host(record)) {}
    }

    func letGo(_ record: HandoverRecord) async throws {
      try world.call("host let go", remote: true, .host(record)) {
        world.hostKnowsMacName = false
        world.hostFrozen = false
        let held = world.host.held
        world.host.held = []
        for id in held { world.apply(id, to: &world.mac) }
      }
    }
  }
}
