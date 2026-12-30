import Foundation

/// Whether this daemon may open, launch or change a project, by the project's
/// `ProjectOwnership` record.
///
/// A host reads its own record each time. A Mac's record is on the other machine, so the Mac
/// goes by the host's last answer and asks again now and then: no command waits for a host.
/// It asks only about a project that can have been handed over (`mayBeHandedOver`), so that
/// nobody else's Mac dials more than it did.
///
/// Until a host has answered, the Mac works on the project as it always did, because a host
/// that is away must not stop a project that was never handed over or that came back. Its
/// launches are checked on the host either way.
final class OwnershipCheck: @unchecked Sendable {
  /// Whether the host lets a Mac that last saw `lastSeen` act, or nil without an answer.
  typealias Ask = @Sendable (_ project: RemoteProjectLocation, _ lastSeen: Int?) async -> Bool?

  private struct Answer {
    let mayAct: Bool
    /// The answer is about this number, and says nothing once the Mac has noted another.
    let lastSeen: Int?
  }

  private let directory: URL
  private let seen: SeenOwnership
  private let handovers: HandoverRecords
  private let ask: Ask?
  private let lock = NSLock()
  private var answers: [String: Answer] = [:]
  private var asking: Set<String> = []
  private var toldOutdated: Set<String> = []
  private var postponed: Set<String> = []

  /// Without `ask`, a Mac owns every project the delegated list does not name.
  init(directory: URL, ask: Ask?) {
    self.directory = directory
    self.ask = ask
    seen = SeenOwnership(directory: directory)
    handovers = HandoverRecords(directory: directory)
  }

  /// Why this daemon must leave `path` alone, or nil when it may act.
  func refusal(_ path: String) -> String? {
    guard path != LoopGraphScope.globalPath else { return nil }
    if let location = RemoteProjectLocation.parse(projectPath: path) {
      guard let answer = lock.withLock({ answers[path] }), !answer.mayAct,
        answer.lastSeen == lastSeen(path), !isInHandover(path)
      else { return nil }
      return "\(location.host) says that this Mac no longer runs \(path), so its copy here is "
        + "out of date. Nothing was changed."
    }
    guard RemoteDaemons.isHost(directory: directory) else { return nil }
    switch ProjectOwnership.hostVerdict(path: path, in: directory) {
    case .mine: return nil
    case .theirs, .outdated: return "\(path) is run by a Mac now, not by this machine."
    case .unknown(let reason):
      return "graphcode cannot tell which machine runs \(path), so it leaves it alone: \(reason)"
    }
  }

  /// `refusal` for a save that failed: whether it may be written, by what is certain. A Mac's
  /// own handover counts as open until it is over.
  func right(toWrite path: String) -> GraphWriter.Right {
    if RemoteProjectLocation.parse(projectPath: path) != nil {
      if isInHandover(path) { return .unknown }
      return refusal(path) == nil ? .mine : .gone
    }
    guard path != LoopGraphScope.globalPath, RemoteDaemons.isHost(directory: directory) else {
      return .mine
    }
    switch ProjectOwnership.hostVerdict(path: path, in: directory) {
    case .mine: return .mine
    case .theirs, .outdated: return .gone
    case .unknown: return .unknown
    }
  }

  /// Whether the host still has to say who owns `path`. Only for what can wait.
  func isUnsettled(_ path: String) -> Bool {
    guard isAsked(path), !isInHandover(path) else { return false }
    let answer = lock.withLock { answers[path] }
    return answer == nil || answer?.lastSeen != lastSeen(path)
  }

  /// Returns at once when the same question is already on its way. Keeps the last answer when
  /// the host gives none.
  func askHost(about path: String) async {
    guard let ask, isAsked(path), let location = RemoteProjectLocation.parse(projectPath: path),
      lock.withLock({ asking.insert(path).inserted })
    else { return }
    defer { _ = lock.withLock { asking.remove(path) } }
    guard !postpone(path) else { return }
    let number = lastSeen(path)
    let answer = await ask(location, number)
    guard !postpone(path), let mayAct = answer, number == lastSeen(path) else { return }
    lock.withLock { answers[path] = Answer(mayAct: mayAct, lastSeen: number) }
  }

  /// A launch script on the host found this Mac outdated. That is how a Mac without the
  /// feature learns that another one handed the project over.
  func noteOutdated(_ path: String) {
    guard !isInHandover(path) else { return }
    _ = lock.withLock { toldOutdated.insert(path) }
  }

  /// The projects whose question had to wait for a handover that is closed now.
  func takePostponed() -> [String] {
    let waiting = lock.withLock { postponed }
    guard !waiting.isEmpty else { return [] }
    let ready = waiting.filter { !isInHandover($0) }
    lock.withLock { postponed.subtract(ready) }
    return Array(ready)
  }

  /// During this Mac's own handover its number is outdated on purpose, and `HandoverGate`
  /// holds the project. A record nobody can read holds it too.
  private func isInHandover(_ path: String) -> Bool {
    do { return try handovers.load(path) != nil } catch { return true }
  }

  private func postpone(_ path: String) -> Bool {
    guard isInHandover(path) else { return false }
    _ = lock.withLock { postponed.insert(path) }
    return true
  }

  /// A codespace cannot be handed over, and a dial would start a stopped one.
  private func isAsked(_ path: String) -> Bool {
    ask != nil && RemoteProjectLocation.parse(projectPath: path)?.isCodespace == false
      && mayBeHandedOver(path)
  }

  private func mayBeHandedOver(_ path: String) -> Bool {
    RemoteDaemons.isServing || lock.withLock { toldOutdated.contains(path) } || lastSeen(path) != 0
  }

  private func lastSeen(_ path: String) -> Int? { try? seen.number(ofMacName: path) }
}

/// Carries what a launch script on a host says about this Mac to the daemon's registry.
public final class OutdatedNotices: @unchecked Sendable {
  public static let shared = OutdatedNotices()

  private static let mark = "graphcode-not-owner"
  /// For a script to print when it refuses to act for this Mac.
  static let fragment = "printf '\\n\(mark)\\n'"

  private let lock = NSLock()
  private var handler: (@Sendable (_ projectPath: String) -> Void)?

  init() {}

  public func onNotice(_ handler: @escaping @Sendable (_ projectPath: String) -> Void) {
    lock.withLock { self.handler = handler }
  }

  func read(_ output: String, from location: RemoteProjectLocation) {
    guard output.split(whereSeparator: \.isNewline).contains(where: { $0 == Self.mark }) else {
      return
    }
    lock.withLock { handler }?(location.projectPath)
  }
}

extension ProjectOwnership {
  private static let answerMark = "graphcode-owner:"

  /// The check of the launch scripts by itself. It changes nothing on the host.
  public static let askHost: @Sendable (RemoteProjectLocation, Int?) async -> Bool? = {
    location, lastSeen in
    let argv = location.sshInvocation(
      remoteCommand: askScript(remotePath: location.remotePath, lastSeen: lastSeen))
    RemoteProjectLocation.prepareControlSocketDirectory()
    let result = try? await FoundationProcessRunner().run(
      ProcessRequest(
        executable: URL(fileURLWithPath: argv[0]), arguments: Array(argv.dropFirst()),
        standardInput: Data()),
      timeout: .seconds(30))
    guard let result, result.exitCode == 0 else { return nil }
    return answer(in: String(decoding: result.standardOutput, as: UTF8.self))
  }

  static func askScript(remotePath: String, lastSeen: Int?) -> String {
    macCheckFragment(remotePath: remotePath, lastSeen: lastSeen)
      + "printf '\\n\(answerMark)%s\\n' \"$gc_own\""
  }

  /// A login shell may print something of its own around it.
  static func answer(in output: String) -> Bool? {
    let lines = output.split(whereSeparator: \.isNewline)
    guard let line = lines.last(where: { $0.hasPrefix(answerMark) }) else { return nil }
    return ["0": false, "1": true][line.dropFirst(answerMark.count)]
  }
}
