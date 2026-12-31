import Foundation

/// What does the work behind the app's requests: the handover engine, or a fake in tests.
/// Paths arrive as `ProjectRegistry.canonicalize` spells them.
public protocol HandoverService: Sendable {
  /// What was interrupted and goes on.
  func underWay() async -> [HandoverProgress]
  func offer(_ projectPath: String) async throws -> HandoverOffer
  /// These three return once it is certain that the work was taken up, not when it is done.
  /// The rest is told through the `HandoverDesk.Report` the service was made with.
  func handOver(_ projectPath: String, confirmedProjects: [String]) async throws
  func takeBack(_ projectPath: String) async throws
  func cancel(_ projectPath: String) async throws
  /// Returns when the daemon is off the host.
  func removeFromHost(_ projectPath: String) async throws
  /// Returns when the host runs this Mac's version.
  func updateHost(_ projectPath: String) async throws
  /// A host answered, and runs `version` if it says so. Also one that is then refused.
  func hostAnswered(_ host: String, version: String?) async
  func hostWentAway(_ host: String) async
  /// Asked again and again: Nod may have been turned on since a host answered.
  func bringNod() async
}

extension HandoverService {
  public func hostAnswered(_ host: String, version: String?) async {}
  public func hostWentAway(_ host: String) async {}
  public func bringNod() async {}
}

/// Stands between the apps connected to this daemon and the one `HandoverService`.
actor HandoverDesk {
  typealias Report = @Sendable (HandoverProgress) async -> Void
  /// False when the connection is gone.
  typealias Send = @Sendable (HandoverEvent, UUID) async -> Bool

  private let send: Send
  private let limit: Duration
  private var service: (any HandoverService)?
  private var windows: Set<UUID> = []
  private var underWay: [String: HandoverProgress] = [:]
  /// What the service told is newer than its answer to `underWay()`, also when it is over.
  private var reported: Set<String> = []
  /// Projects with a request that has no answer yet.
  private var asking: Set<String> = []
  private var lastSend: Task<Void, Never>?
  /// The hosts that are there, with what each runs. Kept for a service that comes later.
  private var hosts: [String: String?] = [:]

  init(limit: Duration = .seconds(120), send: @escaping Send) {
    self.limit = limit
    self.send = send
  }

  func connect(_ make: @Sendable (@escaping Report) -> any HandoverService) async {
    let service = make { [weak self] in await self?.report($0) }
    let known = await withDeadline(limit) { await service.underWay() } ?? []
    for progress in known where !reported.contains(progress.projectPath) {
      underWay[progress.projectPath] = progress
    }
    reported = []
    self.service = service
    for window in windows { tell(window, .underWay(all)) }
    for (host, version) in hosts { await service.hostAnswered(host, version: version) }
  }

  func hostAnswered(_ host: String, version: String?) async {
    hosts.updateValue(version, forKey: host)
    await service?.hostAnswered(host, version: version)
  }

  func hostWentAway(_ host: String) async {
    guard hosts.removeValue(forKey: host) != nil else { return }
    await service?.hostWentAway(host)
  }

  func bringNod() async { await service?.bringNod() }

  func announced(_ capabilities: Set<String>, by window: UUID) {
    guard capabilities.contains(ClientCapability.handoverV1.rawValue), RemoteDaemons.isServing
    else {
      windows.remove(window)
      return
    }
    windows.insert(window)
    if service != nil { tell(window, .underWay(all)) }
  }

  /// Returns at once: asking a host takes time, and the connection has other work. The error
  /// is for a client that could not read an answer.
  func take(_ request: HandoverRequest, from window: UUID) -> String? {
    guard RemoteDaemons.isServing, windows.contains(window) else {
      return DaemonWireProtocol.unrecognizedCommandMessage
    }
    let path = ProjectRegistry.canonicalize(request.projectPath)
    if let reason = refusal(of: request, path) {
      tell(window, Self.refused(request, path, reason))
      return nil
    }
    guard let service else { return nil }
    if case .cancel = request {
      Task { await answer(request, path, service, to: window) }
    } else {
      asking.insert(path)
      Task {
        await answer(request, path, service, to: window)
        asking.remove(path)
      }
    }
    return nil
  }

  private func refusal(of request: HandoverRequest, _ path: String) -> String? {
    guard service != nil else { return "This version of GraphCode cannot hand a project over." }
    if request.needsFeature, !RemoteDaemons.isRampedOn {
      return "Remote daemons are turned off on this Mac. You can still take a project back."
    }
    guard let location = RemoteProjectLocation.parse(projectPath: path) else {
      return "Only a project on another machine can be handed over."
    }
    if request.needsFeature, location.isCodespace {
      return "GraphCode cannot set up its own daemon in a codespace."
    }
    if case .cancel = request { return nil }
    return asking.contains(path) ? "The last request for this project has no answer yet." : nil
  }

  private static func refused(
    _ request: HandoverRequest, _ path: String, _ reason: String
  ) -> HandoverEvent {
    switch request {
    case .removeFromHost: return .removal(projectPath: path, refusal: reason)
    case .updateHost: return .hostUpdate(projectPath: path, refusal: reason)
    default: return .refused(projectPath: path, reason: reason)
    }
  }

  private func answer(
    _ request: HandoverRequest, _ path: String, _ service: any HandoverService, to window: UUID
  ) async {
    var limit = limit
    switch request {
    // It stops a service on the host, which may take four minutes by itself.
    case .removeFromHost: limit *= 3
    // Two downloads, a copy to the host and a start, each with a limit of its own.
    case .updateHost: limit *= 24
    default: break
    }
    let event = await withDeadline(limit) { () -> HandoverEvent? in
      do {
        switch request {
        case .preview: return .offer(try await service.offer(path))
        case .handOver(_, let confirmed):
          try await service.handOver(path, confirmedProjects: confirmed)
        case .takeBack: try await service.takeBack(path)
        case .cancel: try await service.cancel(path)
        case .removeFromHost:
          try await service.removeFromHost(path)
          return .removal(projectPath: path, refusal: nil)
        case .updateHost:
          try await service.updateHost(path)
          return .hostUpdate(projectPath: path, refusal: nil)
        }
        return nil
      } catch {
        let reason = (error as? any LocalizedError)?.errorDescription ?? "\(error)"
        return Self.refused(request, path, reason)
      }
    }
    switch event {
    case .some(.some(let event)): tell(window, event)
    case .some(.none): break
    case .none:
      let reason =
        switch request {
        case .removeFromHost: "There was no answer in time. The daemon may still be removed."
        case .updateHost: "There was no answer in time. The host may still be updated."
        default: "There was no answer in time. If it still begins, it is shown here."
        }
      tell(window, Self.refused(request, path, reason))
    }
  }

  private var all: [HandoverProgress] { underWay.values.sorted { $0.projectPath < $1.projectPath } }

  private func report(_ progress: HandoverProgress) {
    if service == nil { reported.insert(progress.projectPath) }
    underWay[progress.projectPath] = progress.outcome == nil ? progress : nil
    for window in windows { tell(window, .changed(progress)) }
  }

  /// One after another, so that no window sees an older state last.
  private func tell(_ window: UUID, _ event: HandoverEvent) {
    lastSend = Task { [lastSend, send] in
      await lastSend?.value
      if await withDeadline(.seconds(10), { await send(event, window) }) != true {
        windows.remove(window)
      }
    }
  }
}
