import ComposableArchitecture
import Foundation
import GraphcodeKit

/// A Nod loop of a project that another machine runs.
struct NodHostedLoop: Equatable, Hashable, Sendable {
  var projectPath: String
  var nodeID: UUID
  /// The machine, in words for a person.
  var host: String

  /// `nil` for a project of this Mac.
  init?(projectPath: String, nodeID: UUID) {
    guard let location = RemoteProjectLocation.parse(projectPath: projectPath) else { return nil }
    self.projectPath = projectPath
    self.nodeID = nodeID
    host = location.host
  }
}

enum NodHostNews: Equatable, Sendable {
  /// `isWhole` when this is the log from its start, which replaces what is shown.
  case records([NodEventRecord], isWhole: Bool)
  /// Why nothing new comes at the moment, or `nil` once it does again.
  case away(String?)
}

/// What `NodClient` is for a loop on this Mac.
struct NodHostClient: Sendable {
  var news: @Sendable (NodHostedLoop) -> AsyncStream<NodHostNews>
  /// Throws `NodControlError.unreachable` only when it was certainly not carried out.
  var send:
    @Sendable (_ loop: NodHostedLoop, _ command: NodCommand, _ keep: [String]) async throws
      -> Void
  /// Copies a file of this Mac to the host and returns its path there.
  var put: @Sendable (_ loop: NodHostedLoop, _ file: URL) async throws -> String
  /// Whether the chat is on another Nod than the one its host would start now.
  var runsEarlierNod: @Sendable (_ loop: NodHostedLoop, _ program: String?) async -> Bool = {
    _, _ in false
  }
}

/// The log of one chat as it comes from its host, in pieces.
struct NodHostTail: Equatable {
  struct NotALog: Error, Equatable {}

  private(set) var log: Data?
  private var tail = NodEventTail()
  private var gathered: [NodEventRecord] = []
  private var isWhole = true

  var at: Int { Int(tail.offset) }

  /// The news in an answer, and whether there is more to ask for at once. The log from its
  /// start is told in one go.
  mutating func take(log: Data?, at: Int, data: Data, size: Int) throws -> (
    news: NodHostNews?, hasMore: Bool
  ) {
    guard data.count <= NodHostLimits.piece, at == 0 || (log == self.log && at == self.at) else {
      throw NotALog()
    }
    if at == 0, self.at > 0 || log != self.log {
      tail.reset()
      gathered = []
      isWhole = true
    }
    self.log = log
    gathered += tail.consume(data)
    guard tail.held <= NodHostLimits.record else { throw NotALog() }
    if !data.isEmpty, self.at < size { return (nil, true) }
    defer {
      gathered = []
      isWhole = false
    }
    return (gathered.isEmpty && !isWhole ? nil : .records(gathered, isWhole: isWhole), false)
  }
}

extension NodHostClient: DependencyKey {
  static let liveValue = live { HostedNodLine(projectPath: $0.projectPath, nodeID: $0.nodeID) }

  static func live(
    line: @escaping @Sendable (NodHostedLoop) -> HostedNodLine,
    clock: any Clock<Duration> = .continuous
  ) -> NodHostClient {
    NodHostClient(
      news: { loop in
        AsyncStream { continuation in
          let task = Task.detached(priority: .utility) {
            await follow(loop, line(loop), clock) { continuation.yield($0) }
            continuation.finish()
          }
          continuation.onTermination = { _ in task.cancel() }
        }
      },
      send: { loop, command, keep in try await carry(command, keep, to: loop, line(loop), clock) },
      put: { loop, file in try await copy(file, to: loop, line(loop), clock) },
      runsEarlierNod: { loop, program in
        guard NodProgram.isHostCurrent(loop) else { return false }
        return NodProgram.isAnother(program, than: await NodInstalledProgram.shared.name())
      })
  }

  static let testValue = NodHostClient(
    news: { _ in AsyncStream { $0.finish() } }, send: { _, _, _ in }, put: { _, file in file.path })

  private static let soonest: Duration = .milliseconds(400)
  private static let latest: Duration = .seconds(2)

  private static func follow(
    _ loop: NodHostedLoop, _ line: HostedNodLine, _ clock: any Clock<Duration>,
    tell: @Sendable (NodHostNews) -> Void
  ) async {
    var tail = NodHostTail()
    var isAway = false
    var pause = soonest
    while !Task.isCancelled {
      do {
        guard
          case .events(let log, let at, let data, let size) = try await line.ask(
            .events(log: tail.log, at: tail.at))
        else { throw NodHostTail.NotALog() }
        let (news, hasMore) = try tail.take(log: log, at: at, data: data, size: size)
        if isAway { tell(.away(nil)) }
        isAway = false
        if let news { tell(news) }
        if hasMore { continue }
        // A quiet chat is asked about less and less, and at once again when it speaks.
        pause = data.isEmpty ? min(pause * 1.2, latest) : soonest
      } catch let failure as HostedNodLine.Failure {
        isAway = true
        tell(.away(failure.reason))
        pause = latest
      } catch {
        tell(.away("\(loop.host) sent something that is not a chat"))
        break
      }
      try? await clock.sleep(for: pause)
    }
    await line.close()
  }

  private static func carry(
    _ command: NodCommand, _ keep: [String], to loop: NodHostedLoop, _ line: HostedNodLine,
    _ clock: any Clock<Duration>
  ) async throws {
    let id = UUID()
    var mayBeDone = false
    defer { Task { await line.close() } }
    for attempt in 0..<6 {
      if attempt > 0 { try await clock.sleep(for: .seconds(1)) }
      do {
        guard case .command(let outcome) = try await line.ask(.command(id: id, command, keep: keep))
        else { break }
        switch outcome {
        case .done: return
        case .refused(let reason): throw NodControlError.rejected(reason)
        case .notRunning: throw NodControlError.unreachable("on \(loop.host)")
        // The same id again: the host tells what became of it, and does not do it twice.
        case .unknown: mayBeDone = true
        }
      } catch HostedNodLine.Failure.refused(let reason) {
        guard mayBeDone else { throw NodControlError.rejected(reason) }
      } catch HostedNodLine.Failure.unanswered {
        mayBeDone = true
      }
    }
    throw NodControlError.rejected(
      "\(loop.host) may have got this. Look at the chat before you send it again.")
  }

  private static func copy(
    _ file: URL, to loop: NodHostedLoop, _ line: HostedNodLine, _ clock: any Clock<Duration>
  ) async throws -> String {
    defer { Task { await line.close() } }
    let name = file.lastPathComponent
    let facts = try? FileManager.default.attributesOfItem(
      atPath: file.resolvingSymlinksInPath().path)
    guard let facts, facts[.type] as? FileAttributeType == .typeRegular,
      let handle = try? FileHandle(forReadingFrom: file)
    else { throw NodControlError.rejected("\(name) cannot be read, so it was not sent.") }
    defer { try? handle.close() }
    guard let size = (facts[.size] as? NSNumber)?.intValue, size <= NodHostLimits.file else {
      throw NodControlError.rejected(
        "\(name) is over 20 MB, which is the most that can be sent to \(loop.host).")
    }
    let id = UUID()
    var at = 0
    while true {
      let data = try handle.read(upToCount: NodHostLimits.piece) ?? Data()
      let isLast = at + data.count >= size || data.isEmpty
      let request = NodHostRequest.file(id: id, name: name, at: at, data: data, isLast: isLast)
      let answer: NodHostAnswer
      do {
        answer = try await line.ask(request)
      } catch HostedNodLine.Failure.unanswered {
        // A piece that is sent twice lands in the same place.
        try await clock.sleep(for: .seconds(1))
        do { answer = try await line.ask(request) } catch let failure as HostedNodLine.Failure {
          throw NodControlError.rejected("\(name) was not sent: \(failure.reason)")
        }
      } catch HostedNodLine.Failure.refused(let reason) {
        throw NodControlError.rejected("\(name) was not sent: \(reason)")
      }
      guard case .file(let path) = answer else { break }
      if isLast, let path { return path }
      if isLast { break }
      at += data.count
    }
    throw NodControlError.rejected("\(name) was not sent.")
  }
}

extension HostedNodLine.Failure {
  var reason: String {
    switch self {
    case .refused(let reason), .unanswered(let reason): return reason
    }
  }
}

extension DependencyValues {
  var nodHostClient: NodHostClient {
    get { self[NodHostClient.self] }
    set { self[NodHostClient.self] = newValue }
  }
}

extension NodCommand {
  /// Every attachment of a message that is sent or changed.
  var attachments: [NodAttachment] {
    get {
      switch self {
      case .send(let message): return message.attachments
      case .editQueued(let message): return message.attachments
      case .editMessage(let message): return message.attachments
      default: return []
      }
    }
    set {
      switch self {
      case .send(var message):
        message.attachments = newValue
        self = .send(message)
      case .editQueued(var message):
        message.attachments = newValue
        self = .editQueued(message)
      case .editMessage(var message):
        message.attachments = newValue
        self = .editMessage(message)
      default: break
      }
    }
  }
}
