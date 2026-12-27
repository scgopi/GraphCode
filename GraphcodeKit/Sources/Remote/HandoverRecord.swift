import Foundation

/// How far one handover or rollback has got: `<support directory>/handover/<hash>.json`.
///
/// It names a step before that step starts, so what it says is "this step may have run".
/// See `investigation/contracts/remote-daemons-handover.md`.
struct HandoverRecord: Codable, Equatable, Sendable {
  enum Direction: String, Codable, Sendable {
    case toHost
    case toMac

    var newOwner: ProjectOwnership.Owner { self == .toHost ? .host : .mac }
    var oldOwner: ProjectOwnership.Owner { self == .toHost ? .mac : .host }
  }

  enum Step: String, Codable, Sendable {
    case check, hold, hostFiles, freeze, fence, copy, compare, install, service, settings, own
    case take, start, deliver, letGo, finish, close

    static func order(_ direction: Direction) -> [Step] {
      switch direction {
      case .toHost:
        return [
          .check, .hostFiles, .freeze, .fence, .copy, .compare, .install, .service, .settings,
          .own, .take, .start, .deliver, .finish, .close,
        ]
      case .toMac:
        return [
          .check, .hold, .freeze, .copy, .compare, .install, .own, .take, .start, .deliver,
          .letGo, .finish, .close,
        ]
      }
    }
  }

  /// In the order they run. A direction skips those that do not concern it.
  enum UndoStep: String, Codable, Sendable, CaseIterable {
    /// Makes sure that an `own` which may still be on its way can no longer win.
    case settle
    /// The old owner works again.
    case thaw
    /// The files go before the service: without it nothing of ours is there to remove them.
    case putBack, discard, settings, service, unfence, close
  }

  struct Undo: Codable, Equatable, Sendable {
    var reason: String
    var step = UndoStep.settle
  }

  /// How far a call belongs. It only ever rises, so a machine can tell a call that comes after
  /// its step is over, and leaves it without effect. The same position again is a repeat.
  struct Position: Codable, Comparable, Sendable {
    var round: Int
    var step: Int

    static func < (one: Position, other: Position) -> Bool {
      (one.round, one.step) < (other.round, other.step)
    }
  }

  let version: Int
  /// Names the staging folders on both machines.
  let id: UUID
  let direction: Direction
  /// As `ProjectRegistry.canonicalize` spells it.
  let macName: String
  /// The projects the host already runs which the person was shown: this Mac's settings will
  /// apply to them too.
  let confirmedProjects: [String]
  var step = Step.check
  var undo: Undo?
  /// Goes up each time the steps do not simply go on: into an undo, out of one, or back to an
  /// earlier step.
  var round = 0

  /// The project's real path on the host, once the host has said it.
  var hostPath: String?
  /// The ownership number found by the check, 0 without a record.
  var firstNumber: Int?
  var hostHadDaemon = true

  var fence: UUID?
  /// More than one means that a copy of the request may still be on its way.
  var fenceRequests = 0
  var fencedNumber: Int?

  /// Set before the request goes out, and cleared once it is certain that it did not win.
  var own: UUID?
  var ownWasRequested = false
  var ownedNumber: Int?

  /// Takes the number an `own` counts on away from it.
  var raise: UUID?
  var raisedNumber: Int?

  var manifest: String?
  /// What stopped the last pass, for a person.
  var trouble: String?
  /// When the host was first out of reach, in this step.
  var waitingSince: Date?

  static let currentVersion = 1

  init(
    direction: Direction, macName: String, confirmedProjects: [String] = [], id: UUID = UUID()
  ) {
    version = Self.currentVersion
    self.id = id
    self.direction = direction
    self.macName = macName
    self.confirmedProjects = confirmedProjects
  }

  /// The number an `own` of this handover has to find.
  var numberToOwn: Int? { direction == .toHost ? fencedNumber : firstNumber }

  var nextStep: Step? {
    let order = Step.order(direction)
    guard let index = order.firstIndex(of: step), index + 1 < order.count else { return nil }
    return order[index + 1]
  }

  var position: Position {
    let index =
      if let undo { UndoStep.allCases.firstIndex(of: undo.step) } else {
        Step.order(direction).firstIndex(of: step)
      }
    return Position(round: round, step: index ?? 0)
  }

  func hasReached(_ other: Step) -> Bool {
    let order = Step.order(direction)
    guard let here = order.firstIndex(of: step), let there = order.firstIndex(of: other) else {
      return false
    }
    return here >= there
  }

  /// Whether the Mac's daemon must hold commands for the project. Its loops stay alone as
  /// long, except that a rollback opens them again with `start`.
  var macHoldsProject: Bool {
    if let undo { return undo.step == .settle || undo.step == .thaw }
    return hasReached(direction == .toHost ? .freeze : .hold)
      && (step == .deliver || !hasReached(.deliver))
  }

  /// Whether the host has to stay connected although the delegated list may not name it.
  var needsHostConnection: Bool { direction == .toMac || hasReached(.service) }

  /// Whether a person may still call it off. The answer to an `own` can be outstanding, and
  /// then calling it off may find that it is done.
  var mayCancel: Bool { undo == nil && !(hasReached(.own) && step != .own) }

  /// What is going on, for a person who finds the project standing still.
  var explanation: String {
    let what: String
    if undo != nil {
      let undone = direction == .toHost ? "The handover" : "Taking the project back"
      what =
        macHoldsProject
        ? "\(undone) is being undone. The project waits until it is certain who owns it."
        : "\(undone) is being undone. The project works as before."
    } else if !hasReached(.own) {
      switch direction {
      case .toHost:
        what = "The project is being handed to its host. You can call this off."
      case .toMac where step == .check:
        what =
          "The project will be taken back once its host can be reached. It keeps working there. "
          + "You can call this off."
      case .toMac: what = "The project is being taken back from its host. You can call this off."
      }
    } else if step == .own {
      what =
        "The project changes owner. Until its host has confirmed that, neither side runs it. "
        + "You can call this off, but the host has to be reached for it."
    } else {
      what =
        direction == .toHost
        ? "The host owns the project. The last steps are being finished."
        : "This Mac owns the project. The last steps are being finished."
    }
    return trouble.map { "\(what) Waiting: \($0)" } ?? what
  }
}

/// The records of every handover under way. A record that cannot be read exactly is left as
/// it is and refuses every change: the project it names stays still until a person has looked.
struct HandoverRecords: Sendable {
  enum RecordError: Error, Equatable {
    case damaged(String)
  }

  /// Called with the record before and after it is written, nil when it is removed. In tests,
  /// throwing stands for a daemon that dies there.
  typealias Probe = @Sendable (_ record: HandoverRecord?, _ isWritten: Bool) throws -> Void

  let directory: URL
  var probe: Probe?
  /// Off only for tests in which a daemon dies and the machine does not: they write thousands of
  /// records, and nearly all of their time was the drive's.
  var flushes = true

  init(directory: URL = SupportDirectory.url, probe: Probe? = nil) {
    self.directory = directory.appendingPathComponent("handover", isDirectory: true)
    self.probe = probe
  }

  func url(forMacName macName: String) -> URL {
    let name = GraphcodeSHA256.hex(Data(ProjectRegistry.canonicalize(macName).utf8))
    return directory.appendingPathComponent("\(name).json")
  }

  func load(_ macName: String) throws -> HandoverRecord? {
    let url = url(forMacName: macName)
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    } catch {
      throw RecordError.damaged(url.lastPathComponent)
    }
    guard let record = try? JSONDecoder().decode(HandoverRecord.self, from: data),
      record.version == HandoverRecord.currentVersion,
      record.macName == ProjectRegistry.canonicalize(macName),
      HandoverRecord.Step.order(record.direction).contains(record.step)
    else { throw RecordError.damaged(url.lastPathComponent) }
    return record
  }

  /// Whether the Mac may run the project as far as handovers go. A record that cannot be read
  /// answers no.
  func macHolds(_ macName: String) -> Bool {
    do {
      return try load(macName)?.macHoldsProject ?? false
    } catch {
      return true
    }
  }

  /// Every record that reads, and the names of the files that do not.
  func all() -> (records: [HandoverRecord], damaged: [String]) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    var records: [HandoverRecord] = []
    var damaged: [String] = []
    for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
      guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
        let macName = (try? JSONDecoder().decode(HandoverRecord.self, from: data))?.macName,
        url(forMacName: macName).lastPathComponent == name,
        let record = try? load(macName)
      else {
        damaged.append(name)
        continue
      }
      records.append(record)
    }
    return (records, damaged)
  }

  func save(_ record: HandoverRecord) throws {
    try probe?(record, false)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(record)
    if flushes {
      try DurableFile.createDirectory(directory)
      try DurableFile.replace(url(forMacName: record.macName), with: data)
    } else {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: url(forMacName: record.macName), options: .atomic)
    }
    try probe?(record, true)
  }

  func remove(_ macName: String) throws {
    try probe?(nil, false)
    let url = url(forMacName: macName)
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
      if flushes { try DurableFile.syncDirectory(directory) }
    }
    try probe?(nil, true)
  }
}
