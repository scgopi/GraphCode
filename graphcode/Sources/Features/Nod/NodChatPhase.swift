import Foundation
import GraphcodeKit

/// Where a chat stands, in the words the goal line, the cards and the message box use.
enum NodChatPhase: Equatable {
  case notSignedIn
  case starting
  case new
  case running(since: Date)
  case stopped
  case goalMet(TimeInterval?)
  case ready
  /// Something only the person can put right.
  case waiting(NodNotice)

  init(_ state: NodChatFeature.State) {
    let transcript = state.transcript
    if state.isSigningIn, !transcript.hasTurns {
      self = .notSignedIn
    } else if let turn = transcript.currentTurn {
      self = .running(since: turn.startedAt)
    } else if let notice = NodNotice(state), notice.needsPerson {
      self = .waiting(notice)
    } else if state.isStartingRuntime || state.restartOffer.isUnderWay
      || (transcript.session == nil && !transcript.hasTurns)
    {
      self = .starting
    } else if !transcript.hasTurns {
      self = .new
    } else if transcript.lastGoalCheck?.met == true {
      self = .goalMet(
        transcript.turns.first.flatMap { first in
          transcript.lastGoalCheckAt.map { $0.timeIntervalSince(first.startedAt) }
        })
    } else if transcript.turns.last?.wasStopped == true
      || transcript.turns.last?.wasInterrupted == true
    {
      self = .stopped
    } else {
      self = .ready
    }
  }

  func words(now: Date) -> String {
    switch self {
    case .notSignedIn: return "Not signed in"
    case .starting: return "Starting"
    case .new: return "New"
    case .running(let since):
      return "Running " + NodChatPresentation.age(now.timeIntervalSince(since))
    case .stopped: return "Stopped"
    case .goalMet(let seconds):
      return seconds.map { "Finished in " + NodChatPresentation.age($0) } ?? "Finished"
    case .ready: return "Ready"
    case .waiting(let notice): return notice.state
    }
  }

  var needsPerson: Bool { if case .waiting = self { return true } else { return false } }
}

/// What stands in Nod's way, as a card over the message box.
enum NodNotice: Equatable {
  case signInRejected(NodEngine)
  /// On the machine that runs the loop, which only a person can sign in on.
  case signInThere(host: String)
  case nearlyFull(percent: Int)
  case spendCap(String?)
  /// OpenAI's words, with the time when it goes on, if they gave one.
  case planUsedUp(String)
  case lostConnection(String, engine: NodEngine)
  case failed(String)
  case unavailable(String, engine: NodEngine)
  /// An update came while the chat was running. `host` is the machine that runs it, if another.
  case earlierNod(host: String?, canRestart: Bool)

  init?(_ state: NodChatFeature.State) {
    let transcript = state.transcript
    if let failure = transcript.failure, failure != state.dismissedFailure {
      switch failure.kind {
      case .signInExpired:
        self = state.hosted.map { .signInThere(host: $0.host) } ?? .signInRejected(state.engine)
      case .spendCap:
        self = .spendCap(
          failure.message.firstMatch(of: /\$\d+(?:\.\d+)?|[\d,]+ tokens/).map { String($0.0) })
      case .contextFull:
        self = .nearlyFull(percent: Self.percent(transcript.usage?.contextUsed ?? 1))
      case .permissionUnavailable: self = .failed(failure.message)
      case .engineUnavailable: self = .unavailable(failure.message, engine: state.engine)
      case .engineError:
        self =
          state.engine == .codex && failure.message.hasPrefix("Your ChatGPT plan is used up")
          ? .planUsedUp(failure.message)
          : Self.isConnection(failure.message)
            ? .lostConnection(failure.message, engine: state.engine) : .failed(failure.message)
      }
    } else if let used = transcript.usage?.contextUsed,
      used >= NodChatPresentation.contextWarningThreshold, !state.isContextNoticeDismissed
    {
      self = .nearlyFull(percent: Self.percent(used))
    } else if state.restartOffer.isOnEarlierNod, !state.restartOffer.isPutAway,
      !state.restartOffer.isUnderWay, !state.isLoopOver
    {
      self = .earlierNod(host: state.hosted?.host, canRestart: state.canRestartNow)
    } else {
      return nil
    }
  }

  private static func percent(_ fraction: Double) -> Int { Int((fraction * 100).rounded()) }

  static func isConnection(_ message: String) -> Bool {
    let message = message.lowercased()
    return [
      "connection", "network", "econn", "etimedout", "enotfound", "timed out", "socket hang up",
      "fetch failed", "overloaded", "offline",
    ].contains { message.contains($0) }
  }

  /// A nearly full chat goes on working by itself, and so does one on an earlier Nod. The
  /// others wait.
  var needsPerson: Bool {
    switch self {
    case .nearlyFull, .earlierNod: return false
    default: return true
    }
  }

  var state: String {
    switch self {
    case .signInRejected, .signInThere, .unavailable, .planUsedUp: return "Paused"
    case .nearlyFull(let percent): return "\(percent)% full"
    case .spendCap(let limit): return limit.map { "Paused at \($0)" } ?? "Paused at its limit"
    case .lostConnection, .failed: return "Stopped by an error"
    case .earlierNod: return "Runs an earlier Nod"
    }
  }

  private static func service(_ engine: NodEngine) -> String {
    switch engine {
    case .claudeAgentSDK: return "Anthropic"
    case .copilotSDK: return "GitHub Copilot"
    case .codex, .openCode, .antigravity: return engine.displayName
    }
  }

  var title: String {
    switch self {
    case .signInRejected(.claudeAgentSDK): return "Anthropic did not accept the API key"
    case .signInRejected(.copilotSDK): return "GitHub Copilot did not accept the sign-in"
    case .signInRejected(.codex): return "Codex needs your ChatGPT sign-in"
    case .signInRejected(let engine): return "\(engine.displayName) is not signed in"
    case .planUsedUp: return "Your ChatGPT plan is used up for now"
    case .signInThere(let host): return "GitHub Copilot is not signed in on \(host)"
    case .unavailable(_, let engine): return "\(engine.displayName) cannot run this chat"
    case .nearlyFull: return "This chat is nearly full"
    case .spendCap(let limit):
      guard let limit else { return "This run reached your limit" }
      return limit.hasSuffix("tokens")
        ? "This run reached your limit of \(limit)" : "This run reached your \(limit) limit"
    case .lostConnection(_, let engine):
      return "Nod lost its connection to \(Self.service(engine))"
    case .failed: return "Nod stopped because of an error"
    case .earlierNod(let host, _):
      return "This chat still runs an earlier Nod" + (host.map { " on \($0)" } ?? "")
    }
  }

  var message: String {
    switch self {
    case .signInRejected(.codex):
      return "You are not signed in, or the sign-in has ended. "
        + "Sign in with ChatGPT and allow GraphCode to use your plan. "
        + "Your chat is safe, and Nod will carry on from here."
    case .planUsedUp(let message): return message
    case .signInRejected(let engine) where engine.isInstalledProgram:
      return "Run “\(engine.signInCommand)” in a terminal, then try again. "
        + "Your chat is safe, and Nod will carry on from here."
    case .unavailable(let message, _): return message
    case .signInRejected(let engine):
      return
        (engine == .claudeAgentSDK
        ? "The key may be missing, removed or replaced. " : "The sign-in may have ended. ")
        + "Your chat is safe, and Nod will carry on from here."
    case .signInThere(let host):
      return "Run “copilot login” in a terminal on \(host), then check again. If that command is "
        + "missing there, install GitHub Copilot CLI first. Your sign-in on this Mac is not copied."
    case .nearlyFull:
      return "Nod can shorten the older turns and keep the goal and the files it is working on. "
        + "You can still read the originals."
    case .spendCap:
      return "Nod stopped in the middle of a turn. Finished steps are kept. "
        + "The limit is for each run of this loop."
    case .earlierNod(_, canRestart: false):
      return "GraphCode was updated while this chat was open. It goes on as before. "
        + "Once this turn is over, you can restart it here to use the new version."
    case .earlierNod:
      return "GraphCode was updated while this chat was open. Restart it to use the new version. "
        + "The conversation, waiting messages and an open plan are kept. Commands still running "
        + "in the background end, and what you allowed until Nod restarts is asked again."
    case .lostConnection, .failed:
      return "Your message and finished edits are kept."
    }
  }

  /// The words the runtime gave, for "What went wrong".
  var detail: String? {
    switch self {
    case .lostConnection(let message, _), .failed(let message): return message
    default: return nil
    }
  }
}

extension NodChatPresentation {
  /// `12m`, `1h 5m`: how long something has gone on, to the minute after the first.
  static func age(_ seconds: TimeInterval) -> String {
    let seconds = max(Int(seconds), 0)
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86_400 {
      let minutes = seconds % 3600 / 60
      return "\(seconds / 3600)h" + (minutes > 0 ? " \(minutes)m" : "")
    }
    return "\(seconds / 86_400)d"
  }
}
