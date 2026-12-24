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

  var boot = ""
  var live: [String: Date] = [:]
  var pending: [String: Pending] = [:]

  /// Moves everything the previous boot had running to `pending`. A daemon restart within
  /// one boot changes nothing: its sessions are still there.
  mutating func adopt(boot current: String) {
    guard boot != current else { return }
    if !boot.isEmpty {
      for id in live.keys { pending[id] = Pending() }
    }
    live = [:]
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

  mutating func settle(_ id: UUID) {
    pending.removeValue(forKey: id.uuidString)
  }

  mutating func observe(_ observations: [UUID: Observation], now: Date = Date()) {
    for (id, observation) in observations {
      let key = id.uuidString
      switch observation {
      case .alive:
        live[key] = now
        if let launchedAt = pending[key]?.launchedAt,
          now.timeIntervalSince(launchedAt) < Self.provenAfter
        {
          continue
        }
        pending.removeValue(forKey: key)
      case .unknown:
        if live[key] != nil { live[key] = now }
      case .gone:
        if let seen = live[key], now.timeIntervalSince(seen) > Self.forgetAfter {
          live.removeValue(forKey: key)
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

/// The loops `ZmxSessionLauncher.start` is working on right now. The recovery pass leaves
/// them alone: a second launch beside one still settling is how a launch command gets
/// typed into a live agent.
actor LaunchesInFlight {
  static let shared = LaunchesInFlight()

  private var counts: [UUID: Int] = [:]

  func begin(_ id: UUID) { counts[id, default: 0] += 1 }

  func end(_ id: UUID) {
    counts[id, default: 1] -= 1
    if counts[id] == 0 { counts.removeValue(forKey: id) }
  }

  func contains(_ id: UUID) -> Bool { counts[id] != nil }
}
