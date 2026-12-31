import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The chat pane's only line to a running Nod: records out of `events.jsonl`, commands into
/// `control.sock` (NodRuntime/PROTOCOL.md). A dependency so a reducer test, a preview and
/// a headless render can feed the pane a scripted log without a runtime.
struct NodClient: Sendable {
  /// Every record already in the log as the first element, then each batch appended after.
  /// Ends when the consuming task is cancelled.
  var events: @Sendable (_ stateDirectory: URL) -> AsyncStream<[NodEventRecord]>
  /// Throws when the runtime cannot be reached or answers `{"ok":false}`.
  var send: @Sendable (_ stateDirectory: URL, _ command: NodCommand) async throws -> Void
  /// Whether the chat is running, and on another Nod than the installed one.
  var runsEarlierNod: @Sendable (_ stateDirectory: URL, _ program: String?) async -> Bool = {
    _, _ in false
  }
  /// The process of a chat that may be started again before a message, `nil` when it may not.
  var processToRenew: @Sendable (_ stateDirectory: URL) async -> Int32? = { _ in nil }
  /// The process that answers for the chat now.
  var process: @Sendable (_ stateDirectory: URL) async -> Int32? = { _ in nil }
  /// graphcoded leaves a chat alone while something is in its box.
  var setWriting: @MainActor @Sendable (_ stateDirectory: URL, _ isWriting: Bool) -> Void = {
    _, _ in
  }
}

/// Splits appended bytes into records, holding a torn final line back until the rest of
/// it arrives. Pure, so the tail's edge cases are testable without a file.
struct NodEventTail: Equatable {
  private(set) var offset: UInt64 = 0
  private var partial = Data()
  /// Bytes of a record whose end has not come yet.
  var held: Int { partial.count }

  /// The file was replaced or truncated under the tail (a fresh run's log): start over.
  mutating func reset() {
    offset = 0
    partial = Data()
  }

  /// What was appended to the file since the last read, or `nil` when nothing was.
  mutating func read(from url: URL) -> [NodEventRecord]? {
    let size =
      ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
      .uint64Value
    if let size, size < offset { reset() }
    guard let size, size > offset, let handle = try? FileHandle(forReadingFrom: url) else {
      return nil
    }
    defer { try? handle.close() }
    try? handle.seek(toOffset: offset)
    return consume((try? handle.readToEnd()) ?? Data())
  }

  mutating func consume(_ data: Data) -> [NodEventRecord] {
    offset += UInt64(data.count)
    partial.append(data)
    guard let lastNewline = partial.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
    let complete = partial[partial.startIndex...lastNewline]
    partial = Data(partial[partial.index(after: lastNewline)...])
    return NodProtocol.records(fromJSONLines: Data(complete))
  }
}

enum NodControlError: Error, Equatable, LocalizedError {
  /// Nothing was carried out.
  case unreachable(String)
  /// It got the command, and is still there. Nobody knows what became of it.
  case unanswered
  case rejected(String)

  var errorDescription: String? {
    switch self {
    case .unreachable(let detail): return "Nod isn't running (\(detail))."
    case .unanswered:
      return
        "Nod did not answer. It may have got this, so look at the chat before you send it again."
    case .rejected(let message): return message
    }
  }
}

/// One command, one connection: connect, write the line, read the one-line reply. Bounded
/// both ways so a wedged runtime fails the send instead of hanging the pane.
enum NodControlSocket {
  static let timeoutSeconds = 5
  /// Stays the same while one command is tried again, so that Nod carries it out once.
  @TaskLocal static var commandID: UUID?

  static func send(_ command: NodCommand, id: UUID? = nil, to socketPath: String) throws {
    let line = try command.line(id: id)
    let fd = try connected(to: socketPath)
    defer { close(fd) }

    let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard written == line.count else { throw NodControlError.unreachable("write: \(errno)") }

    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while !reply.contains(UInt8(ascii: "\n")) {
      let count = read(fd, &buffer, buffer.count)
      if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { throw NodControlError.unanswered }
      guard count > 0 else { break }
      reply.append(contentsOf: buffer[0..<count])
    }
    let firstLine = reply.split(separator: UInt8(ascii: "\n")).first.map { Data($0) } ?? Data()
    guard let answer = try? JSONDecoder().decode(Reply.self, from: firstLine) else {
      throw NodControlError.unreachable("no reply")
    }
    guard answer.ok else { throw NodControlError.rejected(answer.error ?? "Nod refused that.") }
  }

  /// Whether a runtime is there. The socket of one that was killed stays, and refuses.
  static func isAnswering(at socketPath: String) -> Bool {
    guard let fd = try? connected(to: socketPath) else { return false }
    close(fd)
    return true
  }

  private static func connected(to socketPath: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NodControlError.unreachable("socket: \(errno)") }
    var isConnected = false
    defer { if !isConnected { close(fd) } }
    var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      throw NodControlError.unreachable("socket path too long")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: pathBytes)
    }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else { throw NodControlError.unreachable("connect: \(errno)") }
    isConnected = true
    return fd
  }

  private struct Reply: Decodable {
    var ok: Bool
    var error: String?
  }
}

extension NodClient: DependencyKey {
  static let pollInterval: Duration = .milliseconds(200)

  static let liveValue = NodClient(
    events: { directory in
      AsyncStream { continuation in
        let task = Task.detached(priority: .utility) {
          let url = directory.appendingPathComponent("events.jsonl")
          var tail = NodEventTail()
          var isFirst = true
          while !Task.isCancelled {
            let records = tail.read(from: url) ?? []
            if !records.isEmpty || isFirst { continuation.yield(records) }
            isFirst = false
            try? await Task.sleep(for: pollInterval)
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
      }
    },
    send: { directory, command in
      let path = directory.appendingPathComponent("control.sock").path
      let id = NodControlSocket.commandID
      try await Task.detached(priority: .userInitiated) {
        do {
          try NodControlSocket.send(command, id: id, to: path)
        } catch NodControlError.unreachable where NodRenewal.waitForHandOver(at: path) {
          try NodControlSocket.send(command, id: id, to: path)
        }
      }.value
    },
    runsEarlierNod: { directory, program in
      let installed = await NodInstalledProgram.shared.name()
      guard NodProgram.isAnother(program, than: installed) else { return false }
      let path = directory.appendingPathComponent("control.sock").path
      return await Task.detached { NodControlSocket.isAnswering(at: path) }.value
    },
    processToRenew: { await NodRenewal.processToRenew(in: $0) },
    process: { directory in
      let path = directory.appendingPathComponent("control.sock").path
      return await Task.detached { NodRenewal.process(behind: path) }.value
    },
    setWriting: { directory, isWriting in NodRenewal.setWriting(isWriting, in: directory) })

  static let testValue = NodClient(
    events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })

  /// A fixed log and a sink that accepts everything — for previews and headless renders.
  static func replaying(_ records: [NodEventRecord]) -> NodClient {
    NodClient(
      events: { _ in
        AsyncStream { continuation in
          continuation.yield(records)
        }
      },
      send: { _, _ in })
  }
}

extension DependencyValues {
  var nodClient: NodClient {
    get { self[NodClient.self] }
    set { self[NodClient.self] = newValue }
  }
}

/// The slice of Settings › Agents › Nod the chat reads and writes, through NodSetup's own
/// `NodSettings` methods so the pane and the settings editor never disagree.
struct NodSettingsClient: Sendable {
  var current: @Sendable () -> NodSettings
  /// "Always in <project>": the runtime keeps it for the session only; the shell allowlist
  /// is what makes it outlive the run. `nil` when it was on the list already.
  var addAllowlistPattern:
    @Sendable (_ pattern: String, _ project: String?) async -> NodRuleReceipt?
  /// Whether the entry is off the list. It stays when somebody else added it too.
  var takeBackPattern: @Sendable (NodRuleReceipt) async -> Bool = { _ in true }
  /// The composer's edit-policy chip, kept for every Nod loop after this one.
  var setEditPolicy: @Sendable (NodSettings.EditPolicy) async -> Void
  /// Whether this engine has a key or a login to use.
  var isSignedIn: @Sendable (NodEngine) async -> Bool = { _ in true }
  /// The service one chat goes on with, whatever Settings says for the others.
  var chooseEngine:
    @Sendable (_ engine: NodEngine, _ model: String?, _ level: NodEffort?, _ stateDirectory: URL)
      async throws -> Void = {
        engine, model, level, directory in
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(engine.rawValue.utf8)
          .write(to: directory.appendingPathComponent("engine"), options: .atomic)
        for (name, words) in [("engine-model", model), ("engine-level", level?.rawValue)] {
          let chosen = directory.appendingPathComponent(name)
          if let words {
            try Data(words.utf8).write(to: chosen, options: .atomic)
          } else {
            try? FileManager.default.removeItem(at: chosen)
          }
        }
      }
  /// A pick starts later loops only while nobody chose a default (`NodSettings.start`).
  var rememberPick: @Sendable (NodPick) async -> Void = { _ in }
  /// "Use for new chats".
  var setDefault:
    @Sendable (_ engine: NodEngine, _ model: String, _ level: NodEffort?, _ loopType: LoopType)
      async -> Void = { _, _, _, _ in }
  /// What the model menu lists: at once as it was last known, then as it is.
  var engineOffers: @Sendable () -> AsyncStream<[NodEngineOffer]> = { AsyncStream { $0.finish() } }
  var favorites: @Sendable () -> [NodModelChoice] = { [] }
  var setFavorites: @Sendable ([NodModelChoice]) async -> Void = { _ in }
  var lookForUpdate: @Sendable () async -> Void = {}
  /// Sign in again, raise the spend cap: both live on Settings › Agents › Nod.
  var openNodSettings: @Sendable () async -> Void
}

extension NodSettingsClient: DependencyKey {
  static let liveValue = NodSettingsClient(
    current: { GraphcodeSettingsStore.load().nod },
    addAllowlistPattern: { pattern, project in
      await MainActor.run { SettingsModel.shared.allowInNod(pattern, project: project) }
    },
    takeBackPattern: { receipt in
      await MainActor.run { SettingsModel.shared.takeBackInNod(receipt) }
    },
    setEditPolicy: { policy in
      await MainActor.run { SettingsModel.shared.settings.nod.editsInWorktree = policy }
    },
    isSignedIn: { engine in await NodEngineOffers.isSignedIn(engine) },
    rememberPick: { pick in
      await MainActor.run {
        SettingsModel.shared.settings.nod.rememberPick(
          pick.model, level: pick.level, on: pick.engine)
      }
    },
    setDefault: { engine, model, level, loopType in
      await MainActor.run {
        SettingsModel.shared.settings.nod.setDefault(
          model, level: level, on: engine, for: loopType)
      }
    },
    engineOffers: { NodEngineOffers.all() },
    favorites: { NodFavorites.load() },
    setFavorites: { NodFavorites.save($0) },
    lookForUpdate: { await MainActor.run { _ = GraphcodeApp.store.send(.checkForUpdatesTapped) } },
    openNodSettings: {
      await MainActor.run { SettingsModel.shared.requestedPane = .agent(.nod) }
    })

  static let testValue = NodSettingsClient(
    current: { NodSettings() }, addAllowlistPattern: { _, _ in nil }, setEditPolicy: { _ in },
    openNodSettings: {})
}

extension DependencyValues {
  var nodSettings: NodSettingsClient {
    get { self[NodSettingsClient.self] }
    set { self[NodSettingsClient.self] = newValue }
  }
}
