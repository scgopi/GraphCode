import Foundation

@testable import GraphcodeKit

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

// The daemon's registry during a freeze and a thaw, run by handover_crash.py. It kills itself
// with SIGKILL at the point named in KILL_AT.

let arguments = CommandLine.arguments
let environment = ProcessInfo.processInfo.environment
guard arguments.count == 5, environment["GRAPHCODE_SUPPORT_DIR"] == arguments[2],
  environment["ZMX_DIR"]?.hasPrefix("/private/tmp/") == true
else {
  print("usage: handover-crash <prepare|freeze> <support directory> <project> <loop>")
  exit(64)
}
let support = URL(fileURLWithPath: arguments[2], isDirectory: true)
let project = ProjectRegistry.canonicalize(arguments[3])
let killAt = environment["KILL_AT"] ?? ""

func die() -> Never {
  kill(getpid(), SIGKILL)
  while true { pause() }
}

func reach(_ point: String) {
  print(point)
  fflush(stdout)
  if point == killAt { die() }
}

if arguments[1] == "prepare" {
  try Data().write(to: RemoteDaemons.hostMark(in: support))
  let path = ProjectOwnership.realPath(project)!
  let directory = ProjectOwnership.directory(in: support)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let record =
    #"{"by":"0F0F0F0F-0000-4000-8000-000000000001","number":2,"owner":"host","path":"\#(path)"}"#
  try Data((record + "\n").utf8).write(
    to: directory.appendingPathComponent(ProjectOwnership.fileName(forRealPath: path)))
  exit(0)
}

actor Client: DaemonConnection {
  nonisolated let id = UUID()
  nonisolated let endpoint: DaemonEndpoint = .loopbackTCP(host: "test", port: 0)
  func receiveFrame() async throws -> Data { throw CancellationError() }
  func sendFrame(_ data: Data) async throws {}
  func close() async throws {}
}

let loop = UUID(uuidString: arguments[4])!
// Types nothing: the session is busy, and only the daemon that comes after may type.
let registry = ProjectRegistry(
  persistenceDirectory: support, ensureSession: nil, restoreRebootedSessions: nil,
  terminateSession: nil, deliverMessage: { _, _, _ in .notTyped },
  readPresence: { _, _ in PresenceReading(presence: .busy, confidence: .reported) })
let client = Client()
await registry.addConnection(id: client.id, connection: client, mode: .v2(version: 2))

func send(_ text: String) async {
  let answer = await registry.apply(
    .graphCommand(
      projectPath: project,
      command: .messageNode(loop, text: text, from: nil, followUp: true)),
    connectionID: client.id)
  print(answer?.error.map { "refused \(text): \($0)" } ?? "accepted \(text)")
  fflush(stdout)
}

func graphFile() -> ino_t? {
  let projects = support.appendingPathComponent("projects").path
  let name = try? FileManager.default.contentsOfDirectory(atPath: projects)
    .first { $0.hasSuffix(".json") && !$0.contains("mailroom") }
  var info = stat()
  guard let name, stat("\(projects)/\(name)", &info) == 0 else { return nil }
  return info.st_ino
}

_ = await registry.apply(.openProject(path: project), connectionID: client.id)
await send("message-2")
let freezes = HandoverFreezes(supportDirectory: support)
let attempt = UUID()
try freezes.freeze(project, attempt: attempt)
if killAt == "saved" {
  registry.flushPersistence()
  let before = graphFile()
  // The save's rename is all that can be seen from outside between the save and the drop.
  Thread.detachNewThread { while true { if graphFile() != before { die() } } }
}
try await registry.freeze(project, because: "It moves.", within: .seconds(10))
reach("frozen")
await send("message-3")
reach("held")
try freezes.thaw(project, attempt: attempt)
reach("opened")
try await registry.start(project)
reach("started")
try await registry.release(project)
registry.flushPersistence()
reach("released")
