import Foundation

/// Tells the clients that announced `ClientCapability.hostsV1` how the Mac stands with its
/// hosts: once after the announcement, then when it changes.
actor HostBoard {
  private let read: @Sendable () async -> [HostStatus]
  /// False when the connection is gone.
  private let send: @Sendable ([HostStatus], UUID) async -> Bool
  private let pause: Duration
  private var windows: Set<UUID> = []
  private var newcomers: Set<UUID> = []
  private var shown: [HostStatus]?
  private var isStale = false
  private var pass: Task<Void, Never>?
  private var nap: Task<Void, Never>?

  init(
    pause: Duration = .seconds(1), read: @escaping @Sendable () async -> [HostStatus],
    send: @escaping @Sendable ([HostStatus], UUID) async -> Bool
  ) {
    self.pause = pause
    self.read = read
    self.send = send
  }

  func announced(_ capabilities: Set<String>, by window: UUID) {
    guard capabilities.contains(ClientCapability.hostsV1.rawValue), RemoteDaemons.isServing else {
      windows.remove(window)
      newcomers.remove(window)
      return
    }
    windows.insert(window)
    newcomers.insert(window)
    nap?.cancel()
    start()
  }

  /// Something may have changed. A burst of changes makes few events, and the last state is
  /// always told.
  func changed() {
    guard !windows.isEmpty else { return }
    isStale = true
    start()
  }

  /// One pass at a time, so that no window sees an older state last.
  private func start() {
    guard pass == nil else { return }
    pass = Task {
      while isStale || !newcomers.isEmpty {
        await tellOnce()
        guard newcomers.isEmpty else { continue }
        // A window that has just come ends this: `graphcode status` waits a second at most.
        let nap = Task { [pause] in _ = try? await Task.sleep(for: pause) }
        self.nap = nap
        await nap.value
        self.nap = nil
      }
      pass = nil
    }
  }

  private func tellOnce() async {
    isStale = false
    let now = await read()
    let new = newcomers
    newcomers = []
    let hearing = now == shown ? new : windows
    shown = now
    for window in hearing { await tell(now, window) }
  }

  private func tell(_ hosts: [HostStatus], _ window: UUID) async {
    guard windows.contains(window) else { return }
    if await withDeadline(.seconds(10), { [send] in await send(hosts, window) }) != true {
      windows.remove(window)
    }
  }
}
