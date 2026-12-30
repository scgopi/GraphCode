import Foundation

/// How many loops are started at one moment when a whole graph comes back. A start holds a
/// terminal with two open files and lists every session of the machine, and a daemon under
/// launchd may have 256 files open.
///
/// Only those starts wait. A loop that a person opens or a message starts goes at once.
actor LaunchTurns {
  static let shared = LaunchTurns(limit: 24)

  /// Set around the starts of a whole graph, and read where the store hands a start over. Asked
  /// again when the turn comes: the loop may have been deleted or stopped in the meantime.
  @TaskLocal static var isStillWanted: (@Sendable () async -> Bool)?
  /// The turn the running start holds.
  @TaskLocal private static var current: Turn?

  final class Turn: Sendable {
    fileprivate let id = UUID()
    fileprivate let turns: LaunchTurns

    fileprivate init(_ turns: LaunchTurns) { self.turns = turns }

    fileprivate func giveBack() async { await turns.end(id) }
  }

  private let limit: Int
  private let longest: Duration
  private var running: Set<UUID> = []
  private var waiting: [(id: UUID, begin: CheckedContinuation<Void, Never>)] = []

  /// `longest` is above `ZmxSessionLauncher.launchDeadline`: a start that takes longer hangs,
  /// and the others go on without it.
  init(limit: Int, longest: Duration = .seconds(75)) {
    self.limit = limit
    self.longest = longest
  }

  nonisolated func run(
    if isWanted: @Sendable () async -> Bool = { true }, _ start: @Sendable () async -> Void
  ) async {
    await withTurn { if await isWanted() { await start() } }
  }

  /// Another launch of a start that has given its turn back. One that took none, because a
  /// person or a message asked for it, takes none now.
  static func again(_ launch: @Sendable () async -> Bool) async -> Bool {
    guard let current else { return await launch() }
    await current.giveBack()
    return await current.turns.withTurn(launch)
  }

  private nonisolated func withTurn<Result: Sendable>(
    _ body: @Sendable () async -> Result
  ) async -> Result {
    let turn = Turn(self)
    await begin(turn.id)
    let bound = Task.detached { [longest] in
      try await Task.sleep(for: longest)
      await turn.giveBack()
    }
    let result = await Self.$current.withValue(turn) { await body() }
    bound.cancel()
    await turn.giveBack()
    return result
  }

  /// The terminal is closed. What is left of the start only waits and looks.
  static func terminalIsClosed() async {
    await current?.giveBack()
  }

  private func begin(_ id: UUID) async {
    if running.count < limit {
      running.insert(id)
      return
    }
    await withCheckedContinuation { waiting.append((id, $0)) }
  }

  private func end(_ id: UUID) {
    guard running.remove(id) != nil, !waiting.isEmpty else { return }
    let next = waiting.removeFirst()
    running.insert(next.id)
    next.begin.resume()
  }
}
