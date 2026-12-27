import Foundation

/// Sends messages and posts to one other machine: each is saved first, goes out in order,
/// and its sender hears what became of it if that is known soon enough.
actor RelaySender {
  enum Answer: Equatable, Sendable {
    case done
    /// On this machine's disk. It goes out when the other one can take it.
    case saved
    /// On the disk of the machine it was sent to, which passes it on to the named one.
    case waitsFor(String)
    case failed(String)
    /// It may still go out.
    case unknown(String)
  }

  /// What the other machine said, and the machine it now waits for there, if any.
  struct Transmitted: Sendable {
    var reply: RelayReply
    var waitsFor: String?
  }

  private enum Outcome: Sendable {
    case applied(waitsFor: String?)
    case refused(String)
    /// It is not on the disk, for a reason that may pass.
    case notSaved(String)
    case mayBeSaved(String)
    case none
  }

  private let host: String
  private let directory: URL
  private let isReachable: @Sendable () async -> Bool
  private let transmit: @Sendable (RelayedCommand) async -> Transmitted
  private let onRefused: @Sendable (GraphCommand, String) async -> Void
  private var outbox: RelayOutbox?
  /// By command. `wait` tells two copies of one command apart: the first may still be
  /// finishing when the second one starts to wait.
  private var waiting: [UUID: (wait: UUID, sender: CheckedContinuation<Outcome, Never>)] = [:]
  /// Commands on the disk whose sender is still waiting.
  private var saved: Set<UUID> = []
  private var pass: Task<Void, Never>?
  private var again = false

  /// `directory` is the support directory. `onRefused` hears of a command that will never
  /// be applied once its sender has stopped waiting.
  init(
    to host: String, directory: URL, isReachable: @escaping @Sendable () async -> Bool,
    transmit: @escaping @Sendable (RelayedCommand) async -> Transmitted,
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void,
    outbox: RelayOutbox? = nil
  ) {
    self.outbox = outbox
    self.host = host
    self.directory = directory
    self.isReachable = isReachable
    self.transmit = transmit
    self.onRefused = onRefused
  }

  /// Returns within `limit`.
  func send(_ command: GraphCommand, in path: String, limit: Duration) async -> Answer {
    let relayed: RelayedCommand
    do {
      relayed = RelayedCommand(
        origin: try HostTunnel.hubID(in: directory).uuidString, projectPath: path,
        command: command)
    } catch {
      return .failed("not sent: this machine has no name to send it under: \(error)")
    }
    let (outcome, isSaved) = await pass(relayed, limit: limit)
    switch outcome {
    case .applied(let host?): return .waitsFor(host)
    case .applied: return .done
    case .refused(let reason), .notSaved(let reason): return .failed(reason)
    case .mayBeSaved(let reason): return .unknown(reason)
    case .none: return isSaved ? .saved : .unknown(unsaved)
    }
  }

  /// Passes on what a third machine sent, with its id. `.applied` means that it is on this
  /// machine's disk; `isWaiting` that it has not gone further yet.
  func forward(
    _ relayed: RelayedCommand, limit: Duration
  ) async -> (reply: RelayReply, isWaiting: Bool) {
    guard waiting[relayed.id] == nil else {
      return (.retryLater("an earlier copy of this message is on its way"), false)
    }
    let (outcome, isSaved) = await pass(relayed, limit: limit)
    switch outcome {
    case .applied: return (.applied, false)
    case .refused(let reason): return (.refused(reason), false)
    case .notSaved(let reason), .mayBeSaved(let reason): return (.retryLater(reason), false)
    case .none: return isSaved ? (.applied, true) : (.retryLater(unsaved), false)
    }
  }

  private var unsaved: String { "the message for \(host) is not saved yet. It may still go out" }

  private func pass(
    _ relayed: RelayedCommand, limit: Duration
  ) async -> (outcome: Outcome, isSaved: Bool) {
    // Waiting starts before the save: a pass that is already running may send it at once.
    let outcome = await wait(for: relayed.id, limit: limit) { wait in
      await self.saveAndSend(relayed, wait)
    }
    return (outcome, saved.remove(relayed.id) != nil)
  }

  /// How many commands are on this machine's disk until the other one takes them.
  func waitingCount() async -> Int {
    guard let outbox = try? open() else { return 0 }
    return await outbox.waiting.count
  }

  /// Whether a command for `path` is still on this machine's disk. Unknown counts as yes.
  func isWaiting(for path: String) async -> Bool { await waitingCount(for: path) != 0 }

  /// Nil when the disk cannot be read.
  func waitingCount(for path: String) async -> Int? {
    guard let outbox = try? open() else { return nil }
    return await outbox.waiting.filter { $0.projectPath == path }.count
  }

  /// Sends what is waiting, if the other machine can be reached. Whatever was saved before
  /// this is called has been tried, or is behind something that was, when it returns.
  func drain() async {
    if let pass {
      again = true
      return await pass.value
    }
    let task = Task {
      repeat {
        again = false
        await drainOnce()
      } while again
      pass = nil
    }
    pass = task
    await task.value
  }

  /// Drops what waits for one project. Its senders are told `reason`.
  func discard(projectPath: String, because reason: String) async {
    do {
      try await open().discard(projectPath: projectPath) { [weak self] command in
        await self?.refused(command, reason)
      }
    } catch {
      DaemonLog.shared.record("relay-outbox-unusable", [("error", "\(error)")])
    }
  }

  private func drainOnce() async {
    guard await isReachable() else { return }
    let outbox: RelayOutbox
    do {
      outbox = try open()
    } catch {
      DaemonLog.shared.record("relay-outbox-unusable", [("error", "\(error)")])
      return
    }
    await outbox.drain(
      send: { [weak self, transmit] command in
        let sent = await transmit(command)
        switch sent.reply {
        case .applied: await self?.finish(command.id, .applied(waitsFor: sent.waitsFor))
        case .retryLater, .unreachable: await self?.finish(command.id, .none)
        case .refused: break
        }
        return sent.reply
      },
      onRefused: { [weak self] command, reason in await self?.refused(command, reason) })
  }

  private func saveAndSend(_ relayed: RelayedCommand, _ wait: UUID) async {
    do {
      try await open().save(relayed)
    } catch let error as RelayOutbox.SaveError {
      if case .mayBeWritten = error {
        finish(relayed.id, .mayBeSaved("\(error)"))
      } else {
        finish(relayed.id, error.mayPass ? .notSaved("\(error)") : .refused("\(error)"))
      }
      return
    } catch let error as RelayedCommand.ValidationError {
      finish(relayed.id, .refused("\(error)"))
      return
    } catch {
      finish(relayed.id, .notSaved("not sent: the message could not be saved: \(error)"))
      return
    }
    if waiting[relayed.id] != nil { saved.insert(relayed.id) }
    guard await isReachable() else {
      finish(relayed.id, .none, of: wait)
      return
    }
    await drain()
    finish(relayed.id, .none, of: wait)
  }

  private func open() throws -> RelayOutbox {
    if let outbox { return outbox }
    let opened = try RelayOutbox(
      host: host, directory: directory.appendingPathComponent("relay", isDirectory: true))
    outbox = opened
    return opened
  }

  /// The sender may be long gone, and then it has to be told another way.
  private func refused(_ relayed: RelayedCommand, _ reason: String) async {
    guard !finish(relayed.id, .refused(reason)) else { return }
    DaemonLog.shared.record(
      "relay-refused", [("id", relayed.id.uuidString), ("reason", reason)])
    await onRefused(relayed.command, reason)
  }

  private func wait(
    for id: UUID, limit: Duration, _ start: @escaping @Sendable (UUID) async -> Void
  ) async -> Outcome {
    let wait = UUID()
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      await self?.finish(id, .none, of: wait)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { continuation in
      waiting[id] = (wait, continuation)
      Task { await start(wait) }
    }
  }

  /// Whether anyone was still waiting for it.
  @discardableResult
  private func finish(_ id: UUID, _ outcome: Outcome, of wait: UUID? = nil) -> Bool {
    guard let current = waiting[id], wait == nil || current.wait == wait else { return false }
    waiting.removeValue(forKey: id)
    current.sender.resume(returning: outcome)
    return true
  }
}

extension RelayOutbox.SaveError {
  fileprivate var mayPass: Bool {
    switch self {
    case .notSaveable, .tooLarge: return false
    case .full, .notWritten, .mayBeWritten: return true
    }
  }
}
