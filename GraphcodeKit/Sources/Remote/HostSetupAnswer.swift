import Foundation

/// What `HostSetupScript` answered. It comes from another machine, so nothing in it is
/// trusted: only `gc:key=value` lines count, and only printable characters survive.
public struct HostSetupAnswer: Equatable, Sendable {
  static let marker = "gc:"
  static let longestValue = 500

  public private(set) var values: [String: String] = [:]

  init(_ output: Data) {
    for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
      guard line.hasPrefix(Self.marker), values.count < 100 else { continue }
      let pair = line.dropFirst(Self.marker.count)
        .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2, Self.isKey(pair[0]) else { continue }
      values[String(pair[0])] = Self.printable(pair[1])
    }
  }

  public subscript(key: String) -> String? {
    values[key].flatMap { $0.isEmpty ? nil : $0 }
  }

  func number(_ key: String) -> Int? {
    self[key].flatMap { Int($0) }.flatMap { $0 >= 0 ? $0 : nil }
  }

  var isDone: Bool { self["done"] == "yes" && self["error"] == nil }

  private static func isKey(_ text: Substring) -> Bool {
    (1...32).contains(text.utf8.count)
      && text.utf8.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || $0 == 95 }
  }

  private static func printable(_ text: Substring) -> String {
    let hidden = CharacterSet.controlCharacters.union(.illegalCharacters)
    let scalars = text.unicodeScalars.filter { !hidden.contains($0) }.prefix(longestValue)
    return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
  }
}

/// Why this machine cannot run its own daemon. Decided from the check alone, before
/// anything on it changed.
public enum HostRefusal: Equatable, Sendable {
  case notLinux(String)
  case unsupportedMachine(String)
  case glibcMissing
  case glibcTooOld(String)
  case missingTools([String])
  case homeNotWritable
  case diskFull(neededMB: Int, freeMB: Int)
  case zmxBroken(String)
  case foreignDaemon(pid: String)
  case foreignService

  /// Nothing a person would do for GraphCode changes it, unlike a full disk or a missing tool.
  var isForGood: Bool {
    switch self {
    case .notLinux, .unsupportedMachine, .glibcMissing, .glibcTooOld: return true
    case .missingTools, .homeNotWritable, .diskFull, .zmxBroken, .foreignDaemon, .foreignService:
      return false
    }
  }

  public var explanation: String {
    switch self {
    case .notLinux(let system):
      return "It runs \(system). GraphCode can set up its daemon only on Linux."
    case .unsupportedMachine(let machine):
      return "Its processor is \(machine). GraphCode supports x86_64 and arm64."
    case .glibcMissing:
      return "It has no glibc, so the Linux files cannot run there."
    case .glibcTooOld(let version):
      return "It has glibc \(version). GraphCode needs 2.35 or newer, as in Ubuntu 22.04."
    case .missingTools(let tools):
      return "Install these on it first: \(tools.joined(separator: ", "))."
    case .homeNotWritable:
      return "Your home directory on it cannot be written to."
    case .diskFull(let needed, let free):
      return "Your home directory on it has \(free) MB free. Setup needs \(needed) MB."
    case .zmxBroken(let path):
      return "zmx is installed at \(path) but does not answer. Repair or remove it first."
    case .foreignDaemon(let pid):
      return "A graphcoded that GraphCode did not install runs there (process \(pid)). Stop it."
    case .foreignService:
      return "It already has a graphcoded service that GraphCode did not install. Remove it first."
    }
  }
}

/// What the check found out. `refusal` is nil when the host can run its own daemon.
public struct HostCheck: Equatable, Sendable {
  public enum Machine: String, Sendable {
    case x8664 = "x86_64"
    case arm64
  }

  /// Two versions side by side, the archive and what unpacks from it.
  static let neededMB = 1000

  public let answer: HostSetupAnswer
  public let machine: Machine?
  public let refusal: HostRefusal?

  init(_ answer: HostSetupAnswer) {
    self.answer = answer
    switch answer["machine"] {
    case "x86_64", "amd64": machine = .x8664
    case "aarch64", "arm64": machine = .arm64
    default: machine = nil
    }
    refusal = Self.refusal(answer, machine: machine)
  }

  /// Whether the service can come back by itself after the host restarts.
  public var hasUserServices: Bool { answer["systemd"] == "yes" }
  /// Whether a version that GraphCode set up is this host's daemon, running or not.
  public var hasOurDaemon: Bool { answer["marked"] == "yes" && answer["healthy"] != nil }
  public var sessionCount: Int { answer.number("sessions") ?? 0 }

  private static func refusal(_ answer: HostSetupAnswer, machine: Machine?) -> HostRefusal? {
    guard answer["system"] == "Linux" else { return .notLinux(answer["system"] ?? "unknown") }
    guard machine != nil else { return .unsupportedMachine(answer["machine"] ?? "unknown") }
    guard let glibc = answer["glibc"] else { return .glibcMissing }
    guard isAtLeast235(glibc) else { return .glibcTooOld(glibc) }
    if let missing = answer["missing"] {
      return .missingTools(missing.split(separator: " ").map(String.init))
    }
    guard answer["writable"] == "yes" else { return .homeNotWritable }
    let freeMB = (answer.number("free_kb") ?? 0) / 1024
    guard freeMB >= neededMB else { return .diskFull(neededMB: neededMB, freeMB: freeMB) }
    if let zmx = answer["zmx"], answer["zmx_works"] != "yes" { return .zmxBroken(zmx) }
    if let pid = answer["foreign_daemon"] { return .foreignDaemon(pid: pid) }
    if answer["foreign_unit"] == "yes" { return .foreignService }
    return nil
  }

  private static func isAtLeast235(_ version: String) -> Bool {
    let parts = version.split(separator: ".").map { Int($0) }
    guard parts.count >= 2, let major = parts[0], let minor = parts[1] else { return false }
    return (major, minor) >= (2, 35)
  }
}
