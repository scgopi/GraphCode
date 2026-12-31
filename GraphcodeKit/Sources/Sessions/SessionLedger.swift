import Foundation

/// Which of this workspace's sessions were running, kept on disk so that the daemon that
/// comes up after a reboot knows what the reboot took.
///
/// `zmx` sessions die with the machine and leave nothing behind, and the graph alone
/// cannot say which loops had one: an idle Main loop reads the same whether its session
/// was open a minute ago or closed last month. Only a loop that was live is brought back.
struct SessionLedger: Codable, Equatable {
  struct Pending: Codable, Equatable {
    var attempts = 0
    var launchedAt: Date?
  }

  enum Observation: Equatable {
    case alive
    case gone
    case unknown
  }

  /// A shutdown ends the sessions before it ends the daemon — minutes before, when an app
  /// holds the logout up — so a session is forgotten only after being gone this long.
  static let forgetAfter: TimeInterval = 300

  /// `claude --resume` on a machine that has just booted can take a minute to fail, so a
  /// session seen alive sooner than this has not yet shown that it came back.
  static let provenAfter: TimeInterval = 120

  static let maximumAttempts = 3

  /// What an unattended loop waits after each crash within `crashWindow`. One more is the end:
  /// every start costs a turn, and a loop that crashes so often needs a person.
  static let crashPauses: [TimeInterval] = [0, 60, 300]
  static let crashWindow: TimeInterval = 3600
  /// A crash every half hour would pass the limit above for ever.
  static let crashesADay = 6
  static let crashDay: TimeInterval = 24 * 3600

  enum CrashLimit { case hour, day }

  struct Crashes: Codable, Equatable {
    var times: [Date] = []
    /// When to start the loop again. `nil` once that has happened.
    var due: Date?
  }

  var boot = ""
  /// Every session last known to be running, with when it was first missed, if it was.
  var live: [String: Date?] = [:]
  var pending: [String: Pending] = [:]
  /// Optional, or a ledger from before this field could not be read.
  var crashed: [String: Crashes]?

  /// Moves everything the previous boot had running to `pending`. A daemon restart within
  /// one boot changes nothing: its sessions are still there.
  mutating func adopt(boot current: String) {
    guard boot != current else { return }
    if !boot.isEmpty {
      for id in Set(live.keys).union(pending.keys) { pending[id] = Pending() }
    }
    live = [:]
    crashed = crashed?.mapValues { Crashes(times: $0.times) }
    boot = current
  }

  /// The load-time ensure has just launched this loop; make sure it really came up.
  mutating func expect(_ id: UUID, now: Date = Date()) {
    pending[id.uuidString, default: Pending()].launchedAt = now
  }

  mutating func noteLaunch(_ id: UUID, now: Date = Date()) {
    pending[id.uuidString, default: Pending()].attempts += 1
    pending[id.uuidString]?.launchedAt = now
  }

  /// Whether this loop's session ran and is gone, with nobody bringing it back yet.
  func isMissed(_ id: UUID) -> Bool {
    guard let entry = live[id.uuidString] else { return false }
    return entry != nil && pending[id.uuidString] == nil
  }

  func isDue(_ id: UUID, now: Date = Date()) -> Bool {
    crashed?[id.uuidString]?.due.map { $0 <= now } ?? false
  }

  /// Answers which limit is reached, if it crashed too often to be started again.
  mutating func noteCrash(_ id: UUID, now: Date = Date()) -> CrashLimit? {
    let key = id.uuidString
    live.removeValue(forKey: key)
    var crashes = crashed?[key] ?? Crashes()
    crashes.times.removeAll { now.timeIntervalSince($0) > Self.crashDay }
    let recent = crashes.times.filter { now.timeIntervalSince($0) <= Self.crashWindow }.count
    guard recent < Self.crashPauses.count, crashes.times.count < Self.crashesADay else {
      crashed?.removeValue(forKey: key)
      return recent < Self.crashPauses.count ? .day : .hour
    }
    crashes.due = now.addingTimeInterval(Self.crashPauses[recent])
    crashes.times.append(now)
    let others = (crashed ?? [:]).filter { _, other in
      other.due != nil || other.times.contains { now.timeIntervalSince($0) <= Self.crashDay }
    }
    crashed = others.merging([key: crashes]) { $1 }
    return nil
  }

  /// `isRunning` when it was just started, so that the next crash is seen.
  mutating func endCrash(_ id: UUID, isRunning: Bool) {
    crashed?[id.uuidString]?.due = nil
    if isRunning { noteRunning(id) }
  }

  mutating func noteRunning(_ id: UUID) { live[id.uuidString] = .some(nil) }

  mutating func settle(_ id: UUID) {
    pending.removeValue(forKey: id.uuidString)
  }

  mutating func observe(_ observations: [UUID: Observation], now: Date = Date()) {
    for (id, observation) in observations {
      let key = id.uuidString
      switch observation {
      case .alive:
        live[key] = .some(nil)
        crashed?[key]?.due = nil
        if let launchedAt = pending[key]?.launchedAt,
          now.timeIntervalSince(launchedAt) < Self.provenAfter
        {
          continue
        }
        pending.removeValue(forKey: key)
      case .unknown:
        if live[key] != nil { live[key] = .some(nil) }
      case .gone:
        // From the first miss, not the last sighting: a Mac that slept for an hour and
        // then shut down missed its sessions once, not for an hour.
        guard let entry = live[key] else { continue }
        if let missedSince = entry {
          if now.timeIntervalSince(missedSince) > Self.forgetAfter {
            live.removeValue(forKey: key)
          }
        } else {
          live[key] = .some(now)
        }
      }
    }
  }

  static func load(from url: URL) -> SessionLedger {
    guard let data = try? Data(contentsOf: url),
      let ledger = try? JSONDecoder().decode(SessionLedger.self, from: data)
    else { return SessionLedger() }
    return ledger
  }

  func save(to url: URL) {
    guard let data = try? JSONEncoder().encode(self) else { return }
    try? data.write(to: url, options: .atomic)
  }
}

/// The identity of the running boot — a UUID rather than the boot *time*, for the reason
/// `RemoteBootMarker` gives. `nil` where the platform offers none, which leaves reboot
/// recovery off rather than guessing.
enum BootIdentity {
  static func current() -> String? {
    #if canImport(Darwin)
      var size = 0
      guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else {
        return nil
      }
      var buffer = [CChar](repeating: 0, count: size)
      guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
      let value = String(cString: buffer)
    #else
      let value =
        ((try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    #endif
    return value.isEmpty ? nil : value
  }
}

/// One local `ZmxSessionLauncher.start` per loop at a time: two whose listings both miss
/// both run, and the second types its launch command into the agent the first started.
///
/// A later start waits rather than being dropped, because it may be the one that matters —
/// a restart's relaunch, arriving while the start before it is still settling. Every step
/// of a start is bounded, so the wait is too.
actor LaunchesInFlight {
  static let shared = LaunchesInFlight()

  private var running: Set<UUID> = []
  private var waiting: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  private var endings: [UUID: Int] = [:]
  private var failures: [UUID: (failure: LaunchFailure, untold: Int)] = [:]

  func begin(_ id: UUID) async {
    guard !running.insert(id).inserted else { return }
    await withCheckedContinuation { waiting[id, default: []].append($0) }
  }

  /// `begin`, or how the start this one waited for has failed: it tried long enough for both.
  func beginUnlessFailed(_ id: UUID) async -> LaunchFailure? {
    await begin(id)
    guard let (failure, untold) = failures[id] else { return nil }
    failures[id] = untold > 1 ? (failure, untold - 1) : nil
    end(id)
    return failure
  }

  func fail(_ id: UUID, _ failure: LaunchFailure) {
    let untold = waiting[id]?.count ?? 0
    failures[id] = untold > 0 ? (failure, untold) : nil
    end(id)
  }

  func end(_ id: UUID) {
    guard var queue = waiting[id], !queue.isEmpty else {
      running.remove(id)
      return
    }
    let next = queue.removeFirst()
    waiting[id] = queue.isEmpty ? nil : queue
    next.resume()
  }

  func waiters(of id: UUID) -> Int { waiting[id]?.count ?? 0 }

  func contains(_ id: UUID) -> Bool { running.contains(id) }

  /// Someone ends the session, so a start that waits between two tries has to let go.
  func noteEnding(_ id: UUID) { endings[id, default: 0] += 1 }

  func endings(of id: UUID) -> Int { endings[id, default: 0] }
}
