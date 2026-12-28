import Darwin
import Dependencies
import Foundation

/// A program on this Mac that listens for connections, and who started it.
struct SideServer: Equatable, Identifiable, Sendable {
  var port: Int
  var program: String
  /// The loop or panel terminal whose session it runs in.
  var session: UUID?
  /// In seconds.
  var age: Int

  var id: Int { port }
  var url: URL? { URL(string: "http://localhost:\(port)") }

  var ageLabel: String {
    switch age {
    case ..<60: return "Now"
    case ..<3_600: return "\(age / 60)m"
    case ..<86_400: return "\(age / 3_600)h"
    default: return "\(age / 86_400)d"
    }
  }
}

struct SideServersClient: Sendable {
  var running: @Sendable () async -> [SideServer]
}

extension SideServersClient: DependencyKey {
  static let liveValue = SideServersClient {
    let own = ["-a", "-u", String(getuid())]
    async let ports = LocalGit.read(
      "/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"] + own)
    async let programs = LocalGit.read("/bin/ps", ["-xo", "pid=,ppid=,etime=,command="])
    let (listed, running) = await (ports, programs)
    return SideServers.servers(ports: listed ?? "", programs: running ?? "")
  }
  static let testValue = SideServersClient { [] }
}

extension DependencyValues {
  var sideServersClient: SideServersClient {
    get { self[SideServersClient.self] }
    set { self[SideServersClient.self] = newValue }
  }
}

enum SideServers {
  private struct Program {
    var parent: Int
    var age: Int
    var command: Substring
  }

  /// `ports` is `lsof -Fpn`: a line with the process, then one for each address.
  static func servers(ports: String, programs: String) -> [SideServer] {
    let running = read(programs)
    var found: [Int: SideServer] = [:]
    var pid = 0
    for line in ports.split(separator: "\n") {
      if line.hasPrefix("p") {
        pid = Int(line.dropFirst()) ?? 0
      } else if line.hasPrefix("n"), let colon = line.lastIndex(of: ":"),
        let port = Int(line[line.index(after: colon)...]), found[port] == nil,
        let program = running[pid], let name = name(program.command)
      {
        found[port] = SideServer(
          port: port, program: name, session: session(of: pid, in: running), age: program.age)
      }
    }
    return found.values.sorted {
      ($0.session == nil ? 1 : 0, $0.age, $0.port) < ($1.session == nil ? 1 : 0, $1.age, $1.port)
    }
  }

  private static func read(_ programs: String) -> [Int: Program] {
    var running: [Int: Program] = [:]
    for line in programs.split(separator: "\n") {
      let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
      guard parts.count == 4, let pid = Int(parts[0]), let parent = Int(parts[1]) else { continue }
      running[pid] = Program(parent: parent, age: seconds(parts[2]), command: parts[3])
    }
    return running
  }

  /// `[[days-]hours:]minutes:seconds`
  static func seconds(_ time: Substring) -> Int {
    let parts = time.split(separator: "-")
    let days = parts.count > 1 ? Int(parts[0]) ?? 0 : 0
    let clock = (parts.last ?? "").split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
    return days * 86_400 + clock
  }

  /// `nil` for programs that are part of the system or of an app: nobody opens those.
  private static func name(_ command: Substring) -> String? {
    let hidden = ["/System/", "/usr/libexec/", "/usr/sbin/", "/Applications/", "/Library/"]
    if hidden.contains(where: { command.hasPrefix($0) }) || command.contains(".app/Contents/") {
      return nil
    }
    let words = command.split(separator: " ")
    let program = (words.first ?? "").split(separator: "/").last.map(String.init) ?? ""
    if ["zmx", "graphcoded", "ssh", "graphcode-nod"].contains(program) { return nil }
    for tool in ["vite", "next", "webpack", "astro", "wrangler", "jekyll", "rails", "uvicorn"]
    where words.dropFirst().prefix(3).contains(where: {
      $0.split(separator: "/").contains { $0 == tool || $0.hasPrefix(tool + ".") }
    }) {
      return tool.prefix(1).uppercased() + tool.dropFirst()
    }
    return program.isEmpty ? nil : program
  }

  /// Every loop's terminal is a zmx session called `graphcode-` and its number.
  private static func session(of pid: Int, in running: [Int: Program]) -> UUID? {
    var pid = pid
    for _ in 0..<30 {
      guard let program = running[pid] else { return nil }
      if let match = program.command.firstMatch(of: /graphcode-([0-9A-Fa-f-]{36})/),
        let id = UUID(uuidString: String(match.output.1))
      {
        return id
      }
      if let match = program.command.firstMatch(of: /--node ([0-9A-Fa-f-]{36})/),
        let id = UUID(uuidString: String(match.output.1))
      {
        return id
      }
      pid = program.parent
    }
    return nil
  }
}
