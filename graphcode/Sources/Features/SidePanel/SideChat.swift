import Dependencies
import Foundation
import GraphcodeKit

/// What a side chat starts with: the main chat it was opened beside.
struct SideChatLaunch: Equatable, Sendable {
  var id: UUID
  /// The loop, whose name the side chat acts under when it reads the graph.
  var parentID: UUID
  var workingDirectory: String
  var projectPath: String
  var engine: NodEngine
  var model: String?
  var context: NodContext?
  /// The main chat's conversation, once it has one worth copying.
  var conversationID: String?
  /// The main chat in words, for an engine that cannot copy a conversation.
  var history: String

  func brief() -> NodBrief {
    NodBrief(
      kind: .sideChat, fromNodeID: parentID, text: history,
      fork: conversationID.map { .init(conversationID: $0, messageID: "") },
      context: .init(engine: engine, size: context))
  }

  /// `previous` is the side chat's own earlier run, which it then continues.
  func arguments(briefPath: String, previous: SideChatRun?) -> [String] {
    var arguments = [
      "--node", parentID.uuidString, "--cwd", workingDirectory,
      "--engine", (previous?.engine ?? engine).rawValue, "--loop-type", "main",
      "--side-chat", briefPath,
    ]
    // "default" is what the Copilot engine calls a model it was never given.
    if let model = previous?.model ?? model, model != "default" {
      arguments += ["--model", model]
    }
    if let previous { arguments += ["--resume", previous.conversationID] }
    return arguments
  }
}

/// `conversation.json`, as the runtime leaves it.
struct SideChatRun: Codable, Equatable, Sendable {
  var engine: NodEngine
  var model: String?
  var conversationID: String

  /// `nil` for a side chat that never had a turn: no engine kept that conversation.
  static func previous(in directory: URL) -> SideChatRun? {
    let events = directory.appendingPathComponent(NodProtocol.eventsFileName)
    guard let log = try? Data(contentsOf: events),
      log.range(of: Data("\"turnStarted\"".utf8)) != nil,
      let saved = try? Data(contentsOf: directory.appendingPathComponent("conversation.json"))
    else { return nil }
    return try? JSONDecoder().decode(SideChatRun.self, from: saved)
  }
}

/// Side chats run as children of the app, not as sessions of their own: they end with it, and
/// continue the same conversation the next time they are shown.
final class SideChatProcesses: @unchecked Sendable {
  static let shared = SideChatProcesses()

  private struct Running {
    let process: Process
    /// Held open for as long as the side chat may run. The runtime ends when it closes, also
    /// when the app crashed and nobody asked it to.
    let lifeline: FileHandle
  }

  private let lock = NSLock()
  private var running: [UUID: Running] = [:]
  /// Side chats that stop once their work is done. Starting one again takes it off.
  private var finishing: [UUID: UUID] = [:]

  func start(_ launch: SideChatLaunch) throws {
    lock.lock()
    defer { lock.unlock() }
    finishing[launch.id] = nil
    if running[launch.id]?.process.isRunning == true { return }

    let directory = NodRuntimeLocator.stateDirectory(forNodeID: launch.id)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let brief = directory.appendingPathComponent("side-chat.json")
    let previous = SideChatRun.previous(in: directory)
    // Its context is the main chat as it was when the side chat began.
    if previous == nil {
      try NodProtocol.makeEncoder().encode(launch.brief()).write(to: brief, options: .atomic)
    }
    guard let binary = NodRuntimeLocator.binaryURL() else {
      throw NodControlError.unreachable("Nod is not installed")
    }

    let process = Process()
    process.executableURL = binary
    process.arguments = launch.arguments(briefPath: brief.path, previous: previous)
    process.currentDirectoryURL = URL(fileURLWithPath: launch.workingDirectory)
    var environment = ProcessInfo.processInfo.environment
    // An app started from inside a loop would pass that loop's session on, and the side chat
    // would then report its own state as that loop's.
    environment["ZMX_SESSION"] = nil
    environment[NodProtocol.contextVariable] = nil
    environment.merge(
      NodRuntimeLocator.environment(forNodeID: launch.id, projectPath: launch.projectPath)
    ) { $1 }
    environment[NodProtocol.nodeIDVariable] = launch.parentID.uuidString
    process.environment = NodRuntimeLocator.directEnvironment(for: environment)

    let lifeline = Pipe()
    let handle = lifeline.fileHandleForWriting
    _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC)
    process.standardInput = lifeline
    process.standardOutput = FileHandle.nullDevice
    let errors = directory.appendingPathComponent("stderr.log")
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    process.standardError = (try? FileHandle(forWritingTo: errors)) ?? FileHandle.nullDevice
    try process.run()
    running[launch.id] = Running(process: process, lifeline: handle)
  }

  func stop(_ ids: [UUID]) {
    lock.lock()
    let ended = ids.compactMap { id in
      finishing[id] = nil
      return running.removeValue(forKey: id)
    }
    lock.unlock()
    end(ended)
  }

  /// Stops each one after the turn it is in and the messages waiting behind it.
  func finish(_ ids: [UUID], checkingEvery interval: Duration = .milliseconds(500)) {
    lock.lock()
    defer { lock.unlock() }
    for id in ids where running[id] != nil && finishing[id] == nil {
      let token = UUID()
      finishing[id] = token
      Task.detached(priority: .utility) { [self] in
        let log = NodRuntimeLocator.stateDirectory(forNodeID: id)
          .appendingPathComponent(NodProtocol.eventsFileName)
        var tail = NodEventTail()
        var transcript = NodTranscript()
        // One quiet look can fall between the end of a turn and the start of the next.
        var quietLooks = 0
        while quietLooks < 2, isFinishing(id, token) {
          for record in tail.read(from: log) ?? [] { transcript.apply(record) }
          quietLooks = transcript.hasWork ? 0 : quietLooks + 1
          try? await Task.sleep(for: interval)
        }
        stop(id, token)
      }
    }
  }

  private func isFinishing(_ id: UUID, _ token: UUID) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return finishing[id] == token && running[id]?.process.isRunning == true
  }

  private func stop(_ id: UUID, _ token: UUID) {
    lock.lock()
    guard finishing[id] == token else {
      lock.unlock()
      return
    }
    finishing[id] = nil
    let ended = running.removeValue(forKey: id)
    lock.unlock()
    end([ended].compactMap(\.self))
  }

  private func end(_ ended: [Running]) {
    for item in ended {
      try? item.lifeline.close()
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
        if item.process.isRunning { item.process.terminate() }
      }
    }
  }

  /// Returns once the runtime listens. A runtime that ended instead says why.
  func waitUntilListening(_ id: UUID, timeout: Duration = .seconds(30)) async throws {
    let directory = NodRuntimeLocator.stateDirectory(forNodeID: id)
    let socket = directory.appendingPathComponent(NodProtocol.controlSocketName).path
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
      switch exitStatus(id) {
      case .stopped: return
      case .running where FileManager.default.fileExists(atPath: socket): return
      case .running: try await Task.sleep(for: .milliseconds(200))
      case .ended:
        let log = directory.appendingPathComponent("stderr.log")
        let reason = (try? String(contentsOf: log, encoding: .utf8))?
          .split(separator: "\n").last.map(String.init)
        throw NodControlError.unreachable(reason ?? "it ended as soon as it started")
      }
    }
  }

  private enum Status { case running, ended, stopped }

  private func exitStatus(_ id: UUID) -> Status {
    lock.lock()
    defer { lock.unlock() }
    guard let item = running[id] else { return .stopped }
    return item.process.isRunning ? .running : .ended
  }

  /// Two looks apart, because a side chat closed at once may still be starting.
  func waitForEnd(_ id: UUID, checkingEvery interval: Duration = .seconds(2)) async {
    var missing = 0
    while missing < 2, !Task.isCancelled {
      missing = isRunning(id) ? 0 : missing + 1
      try? await Task.sleep(for: interval)
    }
  }

  func isRunning(_ id: UUID) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return running[id]?.process.isRunning == true
  }
}

struct SideChatClient: Sendable {
  /// Does nothing while that side chat already runs.
  var start: @Sendable (SideChatLaunch) async throws -> Void
  var stop: @Sendable ([UUID]) -> Void
  /// Lets each one end its turn and its queue, and then stops it.
  var finish: @Sendable ([UUID]) -> Void
  var isRunning: @Sendable (UUID) -> Bool
  /// Returns once that side chat's runtime is gone and its last words are in the log.
  var waitForEnd: @Sendable (UUID) async -> Void = { _ in
    try? await Task.sleep(for: .seconds(86_400))
  }
  /// Forgets a side chat nothing was ever said in.
  var discard: @Sendable (UUID) -> Void
}

extension SideChatClient: DependencyKey {
  static let liveValue = SideChatClient(
    start: {
      try SideChatProcesses.shared.start($0)
      try await SideChatProcesses.shared.waitUntilListening($0.id)
    },
    stop: { SideChatProcesses.shared.stop($0) },
    finish: { SideChatProcesses.shared.finish($0) },
    isRunning: { SideChatProcesses.shared.isRunning($0) },
    waitForEnd: { await SideChatProcesses.shared.waitForEnd($0) },
    discard: { id in
      SideChatProcesses.shared.stop([id])
      let directory = NodRuntimeLocator.stateDirectory(forNodeID: id)
      guard SideChatRun.previous(in: directory) == nil else { return }
      try? FileManager.default.removeItem(at: directory)
    })

  static let testValue = SideChatClient(
    start: { _ in }, stop: { _ in }, finish: { _ in }, isRunning: { _ in false },
    discard: { _ in })
}

extension DependencyValues {
  var sideChatClient: SideChatClient {
    get { self[SideChatClient.self] }
    set { self[SideChatClient.self] = newValue }
  }
}

extension NodTranscript {
  /// What was said, newest turns kept when it is longer than `limit`.
  func history(goal: String?, limit: Int = 24_000) -> String {
    var kept: [String] = []
    var length = 0
    for turn in turns.reversed() {
      var said: [String] = []
      if let prompt = turn.prompt { said.append("Person: \(prompt.text)") }
      for item in turn.items {
        if case .text(let message) = item { said.append("Nod: \(message.text)") }
      }
      let text = said.joined(separator: "\n\n")
      guard !text.isEmpty else { continue }
      if length + text.count > limit {
        if kept.isEmpty { kept.append(String(text.suffix(limit))) }
        kept.append("(Earlier turns are left out.)")
        break
      }
      length += text.count
      kept.append(text)
    }
    if let goal { kept.append("The loop's goal: \(goal)") }
    return kept.reversed().joined(separator: "\n\n")
  }

  /// Questions and answers, as a person counts them.
  var messageCount: Int {
    turns.reduce(0) { count, turn in
      let hasAnswer = turn.items.contains {
        if case .text(let message) = $0 { return !message.text.isEmpty }
        return false
      }
      return count + (turn.prompt == nil ? 0 : 1) + (hasAnswer ? 1 : 0)
    }
  }

  var hasTurns: Bool { !turns.isEmpty || !queued.isEmpty }
  var hasWork: Bool { isRunning || !queued.isEmpty }
}

extension NodChatFeature.State: Identifiable {
  var id: UUID { nodeID }
}
