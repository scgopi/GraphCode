import Foundation

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

// One side of a relay, run by relay_crash.py. The process kills itself with SIGKILL the
// nth time it reaches the point named in KILL_AT ("point:n").

let environment = ProcessInfo.processInfo.environment
let arguments = CommandLine.arguments
guard arguments.count == 5 else {
  print("usage: relay-crash <sender|receiver> <directory> <socket> <count|kind>")
  exit(64)
}
guard environment["GRAPHCODE_SUPPORT_DIR"] == arguments[2] else {
  print("refusing to run: GRAPHCODE_SUPPORT_DIR is not the run's own directory")
  exit(64)
}
let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
let socketPath = arguments[3]
let projectPath = "/srv/crash"

final class KillPoint: @unchecked Sendable {
  private let lock = NSLock()
  private var name = ""
  private var left = 0

  init(_ spec: String?) {
    let parts = (spec ?? "").split(separator: ":").map(String.init)
    if parts.count == 2, let count = Int(parts[1]) { (name, left) = (parts[0], count) }
  }

  func reach(_ point: String) {
    let dies = lock.withLock {
      guard point == name else { return false }
      left -= 1
      return left == 0
    }
    if dies {
      kill(getpid(), SIGKILL)
      while true { pause() }
    }
  }
}
let points = KillPoint(environment["KILL_AT"])

/// A line in the page cache outlives SIGKILL, which is all these logs have to do.
@Sendable func log(_ line: String, to name: String) {
  let descriptor = open(
    directory.appendingPathComponent(name).path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
  let bytes = Array((line + "\n").utf8)
  guard descriptor >= 0, write(descriptor, bytes, bytes.count) == bytes.count else {
    fatalError("log")
  }
  close(descriptor)
}

@Sendable func lines(_ name: String) -> [String] {
  let text =
    (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
  return text.split(separator: "\n").map(String.init)
}

@Sendable func address() -> sockaddr_un {
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
  return address
}

@Sendable func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
  var unix = address()
  return withUnsafePointer(to: &unix) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
}

@Sendable func readLine(from descriptor: Int32) -> Data? {
  var data = Data()
  var byte: UInt8 = 0
  while true {
    let count = read(descriptor, &byte, 1)
    if count < 0, errno == EINTR { continue }
    guard count == 1 else { return nil }
    if byte == 10 { return data }
    data.append(byte)
  }
}

@Sendable func send(_ data: Data, to descriptor: Int32) -> Bool {
  let bytes = Array(data) + [10]
  return write(descriptor, bytes, bytes.count) == bytes.count
}

struct Reply: Codable {
  var kind: String
  var reason: String?

  init(_ reply: RelayReply) {
    switch reply {
    case .applied: kind = "applied"
    case .refused(let reason): (kind, self.reason) = ("refused", reason)
    case .retryLater(let reason): (kind, self.reason) = ("retryLater", reason)
    case .unreachable: kind = "unreachable"
    }
  }

  var reply: RelayReply {
    switch kind {
    case "applied": .applied
    case "refused": .refused(reason ?? "")
    case "retryLater": .retryLater(reason ?? "")
    default: .unreachable
    }
  }
}

let target = LoopNode(
  id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Target",
  loopType: .turnBased, checkDescription: "?")
let inner = LoopNode(
  id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, title: "Inner",
  loopType: .turnBased, checkDescription: "?")
let composite = LoopNode(
  id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, title: "Composite",
  loopType: .composite,
  subGraph: LoopGraph(project: ProjectRef(path: "sub", name: "sub"), nodes: [inner]),
  pilotState: .piloted)

@Sendable func command(_ kind: String, _ text: String) -> GraphCommand {
  switch kind {
  case "send": .messageNode(target.id, text: text, from: nil, followUp: false)
  case "followUp": .messageNode(target.id, text: text, from: nil, followUp: true)
  case "post": .mailroomPost(text: text, topic: nil, from: nil)
  case "broadcast": .broadcastMessage(text: text, from: nil)
  case "inner":
    .subGraphCommand(
      nodeID: composite.id,
      command: .messageNode(inner.id, text: text, from: nil, followUp: false))
  default: fatalError("kind \(kind)")
  }
}

@Sendable func runReceiver() async throws {
  let persistence = ProjectPersistence(baseDirectory: directory)
  let writer = GraphWriter(persistence: persistence)
  let owed = persistence.loadGraph(path: projectPath)?.savedMail
  for text in (owed?.followUps.map(\.text) ?? []) + (owed?.sends.map(\.text) ?? []) {
    log("restart \(text)", to: "typed.log")
  }
  let store = GraphStore(
    graph: persistence.loadGraph(path: projectPath)
      ?? LoopGraph(
        project: ProjectRef(path: projectPath, name: "crash"), nodes: [target, composite]),
    onGraphChanged: { writer.save($0) },
    onSaveDurably: { graph, completion in
      points.reach("r.saving")
      writer.saveDurably(graph) { saved in
        points.reach("r.saved")
        completion(saved)
      }
    },
    onDeliverMessage: { node, text, _ in
      points.reach("r.typing")
      log("\(node.id.uuidString.suffix(1)) \(text)", to: "typed.log")
      points.reach("r.typed")
      return true
    },
    onReadPresence: { _, _ in
      let isBusy = FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("busy").path)
      return PresenceReading(presence: isBusy ? .busy : .idle, confidence: .reported)
    },
    onSessionAlive: { _, _ in true },
    onMailroomEnabled: { true },
    followUpPollInterval: .milliseconds(30))
  let ledger = try RelayLedger(directory: directory.appendingPathComponent("relay"))
  let receiver = RelayReceiver(ledger: ledger) { _ in
    points.reach("r.applying")
    return .store(store)
  }

  unlink(socketPath)
  let listener = socket(AF_UNIX, Int32(SOCK_STREAM_VALUE), 0)
  guard withAddress({ bind(listener, $0, $1) }) == 0, listen(listener, 8) == 0 else {
    fatalError("listen: \(errno)")
  }
  while true {
    let connection = await Task.detached { accept(listener, nil, nil) }.value
    guard connection >= 0 else { continue }
    Task.detached {
      defer { close(connection) }
      while let line = readLine(from: connection) {
        guard let relayed = try? JSONDecoder().decode(RelayedCommand.self, from: line) else {
          return
        }
        points.reach("r.received")
        let reply = await receiver.receive(relayed)
        // The ledger has it and the sender does not know yet.
        points.reach("r.recorded")
        guard let data = try? JSONEncoder().encode(Reply(reply)), send(data, to: connection)
        else { return }
        points.reach("r.answered")
      }
    }
  }
}

@Sendable func ask(_ relayed: RelayedCommand) -> RelayReply {
  let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM_VALUE), 0)
  defer { close(descriptor) }
  guard withAddress({ connect(descriptor, $0, $1) }) == 0,
    let data = try? JSONEncoder().encode(relayed)
  else { return .unreachable }
  points.reach("s.sending")
  guard send(data, to: descriptor) else { return .unreachable }
  points.reach("s.sent")
  guard let line = readLine(from: descriptor),
    let reply = try? JSONDecoder().decode(Reply.self, from: line)
  else { return .unreachable }
  points.reach("s.answered")
  return reply.reply
}

@Sendable func runSender(count: Int) async throws {
  let kind = environment["KIND"] ?? "send"
  let outbox = try RelayOutbox(
    host: "receiver", directory: directory.appendingPathComponent("relay"),
    append: { data, url in
      let settles = data.range(of: Data("settled".utf8)) != nil
      points.reach(settles ? "s.settling" : "s.saving")
      try DurableFile.append(data, to: url)
      points.reach(settles ? "s.settled" : "s.saved")
    }, replace: nil)
  // A number is used up before its save, so a restart never writes the same text twice.
  var next = (lines("attempted.log").compactMap(Int.init).max() ?? 0) + 1
  while next <= count {
    log("\(next)", to: "attempted.log")
    try await outbox.save(
      RelayedCommand(
        origin: "sender", projectPath: projectPath, command: command(kind, "message-\(next).")))
    log("\(next)", to: "accepted.log")
    next += 1
    if next % 3 == 0 { await drain(outbox) }
  }
  while await !outbox.waiting.isEmpty {
    await drain(outbox)
    try await Task.sleep(for: .milliseconds(20))
  }
}

@Sendable func drain(_ outbox: RelayOutbox) async {
  await outbox.drain(
    deadline: .seconds(5),
    send: { relayed in await Task.detached { ask(relayed) }.value },
    onRefused: { _, reason in log(reason, to: "refused.log") })
}

#if canImport(Darwin)
  let SOCK_STREAM_VALUE = SOCK_STREAM
#else
  let SOCK_STREAM_VALUE = SOCK_STREAM.rawValue
#endif

signal(SIGPIPE, SIG_IGN)
switch arguments[1] {
case "receiver": try await runReceiver()
case "sender": try await runSender(count: Int(arguments[4]) ?? 6)
default: exit(64)
}
