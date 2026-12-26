import Foundation

/// Whether this daemon may open, launch or change a project, by the project's
/// `ProjectOwnership` record.
///
/// A host reads its own record each time. A Mac's record is on the other machine, so the Mac
/// goes by the host's last answer and asks again now and then: no command waits for a host.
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
  private let ask: Ask?
  private let lock = NSLock()
  private var answers: [String: Answer] = [:]
  private var asking: Set<String> = []

  /// Without `ask`, a Mac owns every project the delegated list does not name.
  init(directory: URL, ask: Ask?) {
    self.directory = directory
    self.ask = ask
    seen = SeenOwnership(directory: directory)
  }

  /// Why this daemon must leave `path` alone, or nil when it may act.
  func refusal(_ path: String) -> String? {
    guard path != LoopGraphScope.globalPath else { return nil }
    if let location = RemoteProjectLocation.parse(projectPath: path) {
      guard let answer = lock.withLock({ answers[path] }), !answer.mayAct,
        answer.lastSeen == lastSeen(path)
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

  /// Whether the host still has to say who owns `path`. Only for what can wait.
  func isUnsettled(_ path: String) -> Bool {
    guard isAsked(path) else { return false }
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
    let number = lastSeen(path)
    guard let mayAct = await ask(location, number), number == lastSeen(path) else { return }
    lock.withLock { answers[path] = Answer(mayAct: mayAct, lastSeen: number) }
  }

  /// A codespace cannot be handed over, and a dial would start a stopped one.
  private func isAsked(_ path: String) -> Bool {
    ask != nil && RemoteProjectLocation.parse(projectPath: path)?.isCodespace == false
  }

  private func lastSeen(_ path: String) -> Int? { try? seen.number(ofMacName: path) }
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
