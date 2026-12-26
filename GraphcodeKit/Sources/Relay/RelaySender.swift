import Foundation

/// Sends messages and posts to one other machine: each is saved first, goes out in order,
/// and its sender hears what became of it if that is known soon enough.
actor RelaySender {
  enum Answer: Equatable, Sendable {
    case done
    /// On this machine's disk. It goes out when the other one can take it.
    case saved
    case failed(String)
  }

  private enum Outcome: Sendable {
    case applied
    case refused(String)
    case none
  }

  private let host: String
  private let directory: URL
  private let isReachable: @Sendable () async -> Bool
  private let transmit: @Sendable (RelayedCommand) async -> RelayReply
  private let onRefused: @Sendable (GraphCommand, String) async -> Void
  private var outbox: RelayOutbox?
  private var waiting: [UUID: CheckedContinuation<Outcome, Never>] = [:]
  /// Commands on the disk whose sender is still waiting.
  private var saved: Set<UUID> = []
  private var pass: Task<Void, Never>?
  private var again = false

  /// `directory` is the support directory. `onRefused` hears of a command that will never
  /// be applied once its sender has stopped waiting.
  init(
    to host: String, directory: URL, isReachable: @escaping @Sendable () async -> Bool,
    transmit: @escaping @Sendable (RelayedCommand) async -> RelayReply,
    onRefused: @escaping @Sendable (GraphCommand, String) async -> Void
  ) {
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
    // Waiting starts before the save: a pass that is already running may send it at once.
    let outcome = await wait(for: relayed.id, limit: limit) { await self.saveAndSend(relayed) }
    let isSaved = saved.remove(relayed.id) != nil
    switch outcome {
    case .applied: return .done
    case .refused(let reason): return .failed(reason)
    case .none:
      return isSaved
        ? .saved : .failed("the message for \(host) is not saved yet. It may still go out")
    }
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
        let reply = await transmit(command)
        switch reply {
        case .applied: await self?.finish(command.id, .applied)
        case .retryLater, .unreachable: await self?.finish(command.id, .none)
        case .refused: break
        }
        return reply
      },
      onRefused: { [weak self] command, reason in await self?.refused(command, reason) })
  }

  private func saveAndSend(_ relayed: RelayedCommand) async {
    do {
      try await open().save(relayed)
    } catch let error as RelayOutbox.SaveError {
      finish(relayed.id, .refused(error.description))
      return
    } catch {
      finish(relayed.id, .refused("not sent: the message could not be saved: \(error)"))
      return
    }
    if waiting[relayed.id] != nil { saved.insert(relayed.id) }
    guard await isReachable() else {
      finish(relayed.id, .none)
      return
    }
    await drain()
    finish(relayed.id, .none)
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
    for id: UUID, limit: Duration, _ start: @escaping @Sendable () async -> Void
  ) async -> Outcome {
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      await self?.finish(id, .none)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { continuation in
      waiting[id] = continuation
      Task { await start() }
    }
  }

  /// Whether anyone was still waiting for it.
  @discardableResult
  private func finish(_ id: UUID, _ outcome: Outcome) -> Bool {
    guard let continuation = waiting.removeValue(forKey: id) else { return false }
    continuation.resume(returning: outcome)
    return true
  }
}
