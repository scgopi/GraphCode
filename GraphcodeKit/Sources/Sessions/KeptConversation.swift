import Foundation

/// What a resume that ended at once says about its conversation. Something may have killed or
/// broken the start, so a conversation is given up only when its own provider says that it is
/// not there.
public enum KeptConversation {
  /// How each CLI refuses an id it does not know, which stands where the `%` is. Nod is not
  /// here: it carries such a chat on with what was said.
  static let refusals = [
    "No conversation found with session ID: %",
    "No saved session found with ID %",
    "No session, task, or name matched '%'",
    "Session not found: %",
    "No session found matching '%'",
    "conversation \"%\" not found",
  ]

  /// Without spaces, because a terminal breaks a long line anywhere.
  static func isRefused(_ sessionID: String, in said: String) -> Bool {
    let said = said.filter { !$0.isWhitespace }
    return refusals.contains {
      said.contains(
        $0.replacingOccurrences(of: "%", with: sessionID).filter { !$0.isWhitespace })
    }
  }

  /// Claude Code looks only in the folder of the project it is started in, so a conversation of
  /// a moved project is refused although it is there.
  static func isGone(_ sessionID: String, of backend: CLISessionBackendKind, said: String) -> Bool {
    isRefused(sessionID, in: said)
      && !(backend == .claudeCode && ClaudeSessionLog.transcript(forSessionID: sessionID) != nil)
  }

  /// `isGone` on a host, for the id in `$<idVariable>` and the words in `$gc_said`: succeeds
  /// when the conversation is gone.
  static func isGoneFragment(idVariable: String) -> String {
    let patterns = refusals.map { refusal in
      let words = refusal.filter { !$0.isWhitespace }.components(separatedBy: "%")
      return "*"
        + words.map(RemoteProjectLocation.shellQuoted).joined(separator: "\"$\(idVariable)\"")
        + "*"
    }.joined(separator: "|")
    return "case \"$gc_said\" in \(patterns)) "
      + "! ls \"$HOME\"/.claude/projects/*/\"$\(idVariable)\".jsonl >/dev/null 2>&1;; *) false;; esac"
  }

  /// The id in `$<idVariable>` stays in the history when the loop lets go of it: most backends
  /// never write it there themselves.
  public static func recordFragment(idVariable: String, historyFile: String) -> String {
    "grep -q -F \" $\(idVariable) \" \(historyFile) 2>/dev/null "
      + "|| printf '%s %s %s\\n' \"$(date +%s)\" \"$\(idVariable)\" \"$PWD\" >>\(historyFile); "
  }

  /// What a host prints when it has given up trying for now.
  static let failedMarker = "graphcode-resume-failed"
  /// What it prints before that, while it still tries.
  static let troubleMarker = "graphcode-resume-trouble"
  static let troubleAfter = 3

  /// A host answers before the session it launched has proved itself, so a success without a
  /// word says nothing: calling it `.took` would begin the count of tries again each time.
  static func report(
    on node: LoopNode, printedBy host: String, succeeded: Bool = true
  ) -> StartReport? {
    for (marker, report) in [
      (failedMarker, StartReport.failed), (troubleMarker, StartReport.trouble),
    ] {
      guard let marker = host.range(of: "\(marker)=") else { continue }
      let exitCode = Int(host[marker.upperBound...].prefix(while: \.isNumber))
      return report(failure(of: node, exitCode: exitCode))
    }
    return succeeded ? nil : .notStarted
  }

  static func failure(of node: LoopNode, exitCode: Int?) -> LaunchFailure {
    let ending = exitCode.map { " (code \($0))" } ?? ""
    return LaunchFailure(
      executable: node.backend.executableName ?? node.backend.displayName, backend: node.backend,
      reason: "\(node.backend.displayName) ended right after each start\(ending)",
      keepsConversation: true)
  }
}

enum StartReport: Equatable {
  /// It keeps ending, and the start goes on trying.
  case trouble(LaunchFailure)
  case failed(LaunchFailure)
  /// Nothing was launched: the computer is full, the folder or the host is not there.
  case notStarted
  case took
}

extension ZmxSessionLauncher {
  /// Seconds between one death and the next try.
  static let resumePauses = [5, 15, 30]

  /// Launches a resume until it takes, its conversation is gone, or it has died too often.
  /// `pause` answers `false` when the loop was ended meanwhile, which nothing may bring back.
  static func tryToResume(
    _ sessionID: String, of backend: CLISessionBackendKind, isPatient: Bool,
    launch: () async -> Bool,
    look: (_ launched: Bool) async -> (state: SessionTaskState, died: Bool),
    lastWords: () async -> String,
    inTrouble: (_ exitCode: Int?) async -> Void = { _ in },
    pause: (_ seconds: Int) async -> Bool
  ) async -> (verdict: ResumeVerdict, exitCode: Int?) {
    let mostDeaths = isPatient ? resumePauses.count + 1 : 2
    var deaths = 0
    var exitCode: Int?
    var attempt = 0
    while true {
      attempt += 1
      let (state, died) = await look(await launch())
      if died {
        deaths += 1
        if case .exited(let code) = state { exitCode = code }
        if KeptConversation.isGone(sessionID, of: backend, said: await lastWords()) {
          return (.gone, exitCode)
        }
        if deaths == KeptConversation.troubleAfter { await inTrouble(exitCode) }
      }
      let verdict = resumeVerdict(
        state: state, attempt: attempt, deaths: deaths, mostDeaths: mostDeaths)
      guard verdict == .retry else { return (verdict, exitCode) }
      if died, await !pause(resumePauses[deaths - 1]) { return (.notStarted, exitCode) }
    }
  }
}

/// Tells the graph of a loop that its session could not be brought back. A start is detached
/// from the store that asked for it, so it has nobody to return this to.
final class StartFailures: @unchecked Sendable {
  typealias Listener = @Sendable (UUID, StartReport) async -> Void

  static let shared = StartFailures()

  private let lock = NSLock()
  private var listeners: [UUID: Listener] = [:]

  func listen(_ id: UUID, _ listener: @escaping Listener) {
    lock.withLock { listeners[id] = listener }
  }

  func forget(_ id: UUID) {
    lock.withLock { listeners[id] = nil }
  }

  func report(_ nodeID: UUID, _ report: StartReport) async {
    let listeners = lock.withLock { Array(self.listeners.values) }
    for listener in listeners { await listener(nodeID, report) }
  }
}
