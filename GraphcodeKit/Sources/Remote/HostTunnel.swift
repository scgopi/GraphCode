import Foundation

/// The connection to one host's own daemon: a single ssh, or `gh codespace ssh`, carrying
/// a private socket on this Mac to the host daemon's, and `~/.graphcode/hub.sock` on the
/// host to this Mac's daemon.
///
/// It reconnects for as long as it runs, waiting longer each time up to a minute. Every
/// step has a time limit, and nothing it starts outlives this process (`SupervisedDial`).
/// A codespace is only ever dialed while GitHub says it is running, at the pace
/// `CodespaceDialBreaker` allows.
///
/// It and `RemoteSocketForwarder` go by the same `DelegatedProjects` list, and never serve
/// one host at once: this dials only hosts in the list, once no forwarder for the host is
/// left on this Mac, and ends when the host leaves the list. The socket a forwarder binds
/// leads back to this Mac's own daemon.
public actor HostTunnel {
  public enum Problem: Equatable, Sendable {
    /// ssh's or gh's own words, or empty when it said nothing.
    case unreachable(String)
    case timedOut
    case codespaceStopped
    /// Another Mac, or another workspace on this one, holds the host's `hub.sock`: the hub
    /// with this id, when the host has it on record.
    case hubTaken(by: UUID?)
    /// A path ssh cannot carry as a forward.
    case unusablePath
    /// A `RemoteSocketForwarder` for this host has not ended yet, in this or another process.
    case forwarderRunning
    /// The delegated list cannot be read, so nothing says this host is ours to dial.
    case listUnreadable
  }

  public enum State: Equatable, Sendable {
    case idle
    case connecting
    /// Both forwards are bound; the host's daemon is behind `socket`, if it is running.
    case up(socket: URL)
    case down(since: Date, Problem)
  }

  struct Timing: Sendable {
    var firstWait: Duration = .seconds(1)
    var longestWait: Duration = .seconds(60)
    /// A connection that lasted this long was a good one, and the waits start over.
    var steadyAfter: Duration = .seconds(30)
    var sshLimit: Duration = .seconds(30)
    /// gh opens its own tunnel first.
    var codespaceLimit: Duration = .seconds(90)
    var listCheck: Duration = .seconds(1)
    var answerLimit: Duration = .seconds(10)
  }

  public static let directoryName = "tunnels"

  public nonisolated let location: RemoteProjectLocation
  /// Every change of state, for the one `HostLink` that uses this tunnel.
  public nonisolated let states: AsyncStream<State>
  public private(set) var state: State = .idle

  private let publish: AsyncStream<State>.Continuation
  private let dial: HostTunnelDial
  private let list: DelegatedProjects
  private let timing: Timing
  private let breaker: CodespaceDialBreaker
  private let isCodespaceRunning: @Sendable (RemoteProjectLocation) async -> Bool
  private var worker: Task<Void, Never>?
  private var nap: Task<Void, Never>?
  #if !os(Windows)
    private var current: SupervisedDial?
    private var hung: SupervisedDial?
  #endif

  public init(
    to location: RemoteProjectLocation, hubID: UUID,
    supportDirectory: URL = SupportDirectory.url, daemonSocket: URL = DaemonSocketPath.url
  ) {
    self.init(
      dial: HostTunnelDial(
        location: location, hubID: hubID,
        localSocket: Self.localSocket(for: location, in: supportDirectory).path,
        daemonSocket: daemonSocket.path),
      list: DelegatedProjects(directory: supportDirectory))
  }

  init(
    dial: HostTunnelDial, list: DelegatedProjects, timing: Timing = Timing(),
    breaker: CodespaceDialBreaker = .shared,
    isCodespaceRunning: @escaping @Sendable (RemoteProjectLocation) async -> Bool = {
      await CodespaceRunningCheck.shared.isRunning($0.host)
    }
  ) {
    self.dial = dial
    self.list = list
    location = dial.location
    self.timing = timing
    self.breaker = breaker
    self.isCodespaceRunning = isCodespaceRunning
    (states, publish) = AsyncStream.makeStream()
  }

  /// Names this Mac's daemon in `hub.owner` on every host, and stays the same across restarts,
  /// so a daemon can clear what an earlier run of itself left there.
  public static func hubID(in directory: URL = SupportDirectory.url) throws -> UUID {
    let file = directory.appendingPathComponent("hub-id")
    if let text = try? String(contentsOf: file, encoding: .utf8),
      let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      return id
    }
    let id = UUID()
    try Data(id.uuidString.utf8).write(to: file, options: .atomic)
    return id
  }

  /// Hashed, so it stays short: a socket's path is limited to 104 bytes.
  static func localSocket(for location: RemoteProjectLocation, in directory: URL) -> URL {
    let name = GraphcodeSHA256.hex(Data(DelegatedProjects.host(of: location).utf8)).prefix(16)
    return directory.appendingPathComponent(directoryName, isDirectory: true)
      .appendingPathComponent("\(name).sock")
  }

  /// Does nothing for a host that is not in the delegated list. The `remoteDaemons` ramp only
  /// decides what may be added there: turning it off must not strand what already was.
  public func start() {
    #if !os(Windows)
      guard worker == nil, list.lists(location) != false else {
        return
      }
      worker = Task { await run() }
    #endif
  }

  /// Ends the connection and stays down. Returns once its processes have gone.
  public func stop() async {
    #if !os(Windows)
      guard let worker else { return }
      self.worker = nil
      worker.cancel()
      nap?.cancel()
      await current?.stop()
      await worker.value
      change(to: .idle)
    #endif
  }

  /// For when the host's daemon has gone quiet. Replaces the connection if it is the one
  /// that hangs. One that still answers is kept: loops of projects the Mac owns reach this
  /// daemon through it, and a hung daemon over there is no reason to cut them off.
  public func replaceIfHung() async {
    #if !os(Windows)
      guard case .up = state, let connection = current,
        await !connection.isAnswering(within: timing.answerLimit)
      else { return }
      hung = connection
      await connection.stop()
    #endif
  }

  #if !os(Windows)
    private func run() async {
      var wait = timing.firstWait
      while !Task.isCancelled, list.lists(location) != false {
        let started = ContinuousClock.now
        let problem = await attempt()
        if Task.isCancelled { break }
        if case .up = state, ContinuousClock.now - started >= timing.steadyAfter {
          wait = timing.firstWait
        }
        markDown(problem)
        await sleep(wait)
        wait = min(wait * 2, timing.longestWait)
      }
      guard !Task.isCancelled else { return }
      worker = nil
      change(to: .idle)
    }

    /// One connection from first dial to last breath, and why it ended.
    private func attempt() async -> Problem {
      guard list.lists(location) != nil else { return .listUnreadable }
      let (forwarder, looking) = await run(
        HostTunnelDial.forwarderCheck(for: location), limit: .seconds(10))
      await looking?.stop(grace: .zero)
      guard forwarder == .line("none") else { return .forwarderRunning }
      if location.isCodespace {
        guard await isCodespaceRunning(location) else { return .codespaceStopped }
        guard await breaker.permits(location) else { return lastProblem ?? .timedOut }
      }
      guard !Task.isCancelled else { return .timedOut }
      if case .idle = state { change(to: .connecting) }
      let limit = location.isCodespace ? timing.codespaceLimit : timing.sshLimit

      let (prepared, preparing) = await run(dial.prepareInvocation(), limit: limit)
      await preparing?.stop(grace: .zero)
      let verdict: HostTunnelDial.Preparation?
      if case .line(let line) = prepared {
        verdict = HostTunnelDial.preparation(from: line)
        await breaker.record(location, reached: true)
      } else {
        await breaker.record(location, reached: false)
        return problem(prepared, preparing)
      }
      guard !Task.isCancelled else { return .timedOut }
      let home: String
      switch verdict {
      case .free(let path): home = path
      case .taken(let owner): return .hubTaken(by: owner)
      case nil: return .unusablePath
      }
      guard let forward = dial.forwardInvocation(home: home), clearLocalSocket() else {
        return .unusablePath
      }

      let (answer, connection) = await run(forward, limit: limit)
      guard answer == .line("ready"), let connection else {
        await connection?.stop()
        return problem(answer, connection)
      }
      guard !Task.isCancelled else {
        await connection.stop()
        return .timedOut
      }
      change(to: .up(socket: URL(fileURLWithPath: dial.localSocket)))
      let watch = Task { [list, location, timing] in
        while (try? await Task.sleep(for: timing.listCheck)) != nil {
          if list.lists(location) == false { return await connection.stop() }
        }
      }
      _ = await connection.exit()
      watch.cancel()
      current = nil
      _ = clearLocalSocket()
      defer { hung = nil }
      if hung === connection { return .timedOut }
      return .unreachable(connection.complaint)
    }

    private func run(
      _ invocation: [String], limit: Duration
    ) async -> (SupervisedDial.Ending, SupervisedDial?) {
      guard let process = try? SupervisedDial(invocation) else { return (.exited(127), nil) }
      current = process
      return (await process.answer(within: limit), process)
    }

    private func problem(_ ending: SupervisedDial.Ending, _ process: SupervisedDial?) -> Problem {
      if ending == .timedOut { return .timedOut }
      return .unreachable(process?.complaint ?? "")
    }

    private var lastProblem: Problem? {
      if case .down(_, let problem) = state { return problem }
      return nil
    }

    /// Removes the Mac's end of the last connection, which ssh leaves behind. Only this
    /// daemon makes files in that directory; anything there that is not a socket stays.
    private func clearLocalSocket() -> Bool {
      let path = dial.localSocket
      let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
      let files = FileManager.default
      guard
        (try? files.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])) != nil
      else { return false }
      guard let type = try? files.attributesOfItem(atPath: path)[.type] as? FileAttributeType
      else { return true }
      return type == .typeSocket && (try? files.removeItem(atPath: path)) != nil
    }

    private func sleep(_ duration: Duration) async {
      let nap = Task { _ = try? await Task.sleep(for: duration) }
      self.nap = nap
      await nap.value
      self.nap = nil
    }
  #endif

  private func markDown(_ problem: Problem) {
    if case .down(let since, _) = state {
      change(to: .down(since: since, problem))
    } else {
      change(to: .down(since: Date(), problem))
    }
  }

  private func change(to next: State) {
    guard state != next else { return }
    state = next
    publish.yield(next)
  }
}
