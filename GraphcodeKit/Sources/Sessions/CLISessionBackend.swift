import Foundation

public enum CLISessionError: Error, Equatable, Sendable {
  case unavailable(String)
  case failed(String)
  case notFound
}

public enum CLISessionStartOutcome: Equatable, Sendable {
  case attached
  case started
}

/// The abstraction over Claude Code, Copilot CLI, and Codex —
/// docs/04-cli-backends.md#clisessionbackend-protocol.
///
/// Deliberately *not* a lowest-common-denominator facade. graphcode's stated non-goal is
/// abstracting away what makes each CLI different (docs/00-vision.md#non-goals); this
/// exists so the differences are addressable — `capabilities` is what lets a loop type
/// refuse a backend rather than silently degrade onto it.
///
/// A struct of closures rather than a Swift protocol, matching how the app's other
/// clients (`GitClient`, `OrchestratorClient`) are shaped: adapters are values that can
/// be swapped wholesale in a test without a stub type per backend.
///
/// **`launch` must work headlessly.** `graphcoded` calls it with no app window open at
/// all, so it can't assume a terminal view exists to attach to. Only `attach`/`detach`
/// may assume that; `launch`, `sendInput`, and `presence` may not
/// (docs/04-cli-backends.md#launch-must-work-headlessly-with-no-app-running).
/// What is known about a loop's local session. `.absent` includes a session whose task
/// ended (a husk a keystroke cannot reach); `.unknown` is a session `zmx` could not get an
/// answer out of (or a listing that could not be taken), which is not evidence that it is
/// gone: callers defer, stage or retry on it, and never launch, kill, resolve, prune or
/// forget.
public enum SessionLiveness: Sendable, Equatable {
  case live
  case absent
  case unknown
}

/// What came of typing one message into a session. `.notTyped` may be typed again;
/// `.maybeTyped` must not be, because the session may already hold the text.
public enum MessageDelivery: Sendable, Equatable {
  case typed
  case notTyped
  case maybeTyped
}

/// The id a message keeps from one try to the next. A Nod that knows such ids takes a message
/// once, so one whose answer was lost can be sent again.
enum MessageID {
  @TaskLocal static var current: UUID?

  /// How often each id was refused. A runtime refuses such an id again whatever has changed,
  /// so the next try needs another one. It follows from the first, and a daemon that starts
  /// anew comes to the same ones in the same order: a lost answer stays under its own id.
  nonisolated(unsafe) private static var refusals: [UUID: UInt8] = [:]
  /// Sent, and nobody can say whether they were taken.
  nonisolated(unsafe) private static var unanswered: Set<UUID> = []
  private static let lock = NSLock()

  static func noteAnswer(to id: UUID, isRefusal: Bool = false) {
    lock.withLock {
      unanswered.remove(id)
      if isRefusal { refusals[id, default: 0] &+= 1 }
    }
  }

  static func noteLostAnswer(to id: UUID) {
    lock.withLock { _ = unanswered.insert(id) }
  }

  static func isUnanswered(_ id: UUID?) -> Bool {
    guard let id else { return false }
    return lock.withLock { unanswered.contains(id) }
  }

  static func toSend(for id: UUID) -> UUID {
    let count = lock.withLock { refusals[id] ?? 0 }
    var bytes = id.uuid
    bytes.15 ^= count
    return UUID(uuid: bytes)
  }
}

public struct CLISessionBackend: Sendable {
  public let kind: CLISessionBackendKind
  public var capabilities: BackendCapabilities { kind.capabilities }

  /// Start (or adopt) the node's detached session. Idempotent: a session that already
  /// exists is joined, never restarted.
  ///
  /// `projectPath` is where the session should open when the node has no worktree of
  /// its own. Without it a daemon-launched loop inherits `graphcoded`'s directory,
  /// which is `/` under launchd — nowhere near the project the loop belongs to.
  public var launch: @Sendable (LoopNode, String?) async -> Void
  /// End the node's session for good. `projectPath` is what routes the kill to the
  /// right zmx: a remote project's session lives in another host's zmx daemon, and a
  /// kill spoken only to the local socket left remote sessions running forever after
  /// their node was stopped or deleted.
  public var terminate: @Sendable (LoopNode, String?) async -> Void
  /// End the session and, for an unattended loop, bring it back on the same transcript
  /// (`ZmxSessionLauncher.restart`). Answers whether the old session is confirmed gone.
  public var restart: @Sendable (LoopNode, String?) async -> Bool
  /// Push text into a live session. The transport behind a `.message` edge — see
  /// `MessageBusClient`. `.notTyped` when the backend can't accept mid-session input
  /// or the session isn't live. `projectPath` routes the send the same way `terminate`'s
  /// is routed: the local zmx has never heard of a remote loop's session, so every
  /// delivery to one failed (and staged) until the send learned to ride ssh.
  public var sendInput: @Sendable (LoopNode, String, String?) async -> MessageDelivery
  /// What the session is doing right now. `projectPath` routes the reading the same way
  /// `terminate`'s is routed: a remote loop's session can only be asked over ssh, and a
  /// probe of the local zmx answered `.absent` for every healthy remote loop there was.
  public var presence: @Sendable (LoopNode, String?) async -> PresenceReading
  /// What the backend says it has spent on this loop, or `nil` when it doesn't report.
  /// Never estimated — see `UsageSample`. `projectPath` routed as `presence`'s is.
  public var usage: @Sendable (LoopNode, String?) async -> UsageSample?
  /// What the session says it is doing right now, or `nil` when nothing reports it —
  /// see `LoopNode.activity`. `projectPath` routed as `presence`'s is.
  public var activity: @Sendable (LoopNode, String?) async -> String?
  public var startResult:
    @Sendable (LoopNode, String?) async -> Result<CLISessionStartOutcome, CLISessionError>
  public var terminateResult: @Sendable (LoopNode, String?) async -> Result<Void, CLISessionError>
  public var exists: @Sendable (LoopNode, String?) async -> Bool
  public var enumerate: @Sendable () async -> [UUID]
  /// The beats this session has narrated, or `nil` when the backend has no transcript to
  /// read, the loop is remote, or the human hasn't switched the producer on. Folded into
  /// `LoopNode.summary` by `GraphStore`, never written straight onto the node — see
  /// `LoopSummary.merge` for why the store has the last word.
  public var summary: @Sendable (LoopNode, String?) async -> SummaryReading?
  /// Current custom title recorded by the session, or `nil` when unsupported or unchanged.
  public var sessionTitle: @Sendable (LoopNode, String?) async -> String?

  public init(
    kind: CLISessionBackendKind,
    launch: @escaping @Sendable (LoopNode, String?) async -> Void,
    terminate: @escaping @Sendable (LoopNode, String?) async -> Void,
    restart: @escaping @Sendable (LoopNode, String?) async -> Bool = { _, _ in false },
    sendInput: @escaping @Sendable (LoopNode, String, String?) async -> MessageDelivery,
    presence: @escaping @Sendable (LoopNode, String?) async -> PresenceReading,
    usage: @escaping @Sendable (LoopNode, String?) async -> UsageSample?,
    activity: @escaping @Sendable (LoopNode, String?) async -> String? = { _, _ in nil },
    summary: @escaping @Sendable (LoopNode, String?) async -> SummaryReading? = { _, _ in nil },
    sessionTitle: @escaping @Sendable (LoopNode, String?) async -> String? = { _, _ in nil },
    startResult: (
      @Sendable (LoopNode, String?) async -> Result<CLISessionStartOutcome, CLISessionError>
    )? = nil,
    terminateResult: (@Sendable (LoopNode, String?) async -> Result<Void, CLISessionError>)? = nil,
    exists: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    enumerate: (@Sendable () async -> [UUID])? = nil
  ) {
    self.kind = kind
    self.launch = launch
    self.terminate = terminate
    self.restart = restart
    self.sendInput = sendInput
    self.presence = presence
    self.usage = usage
    self.activity = activity
    self.startResult =
      startResult ?? { node, path in
        await launch(node, path)
        return .success(.started)
      }
    self.terminateResult =
      terminateResult ?? { node, path in
        await terminate(node, path)
        return .success(())
      }
    self.exists = exists ?? { _, _ in false }
    self.enumerate = enumerate ?? { [] }
    self.summary = summary
    self.sessionTitle = sessionTitle
  }
}

extension CLISessionBackend {
  /// The adapter every spiked backend shares, parameterized only by kind.
  ///
  /// All five operations go through `zmx`, which is what makes them work with no app
  /// running — and what makes them backend-*agnostic*: the session is a real detached
  /// PTY the daemon can start, inspect, type into, and kill whether it's running
  /// `claude`, `copilot`, or `codex`. What differs per backend is the launch command,
  /// and `ZmxSessionLauncher` already builds that from `node.backend`.
  ///
  /// This used to exist only as `claudeCode`, with Copilot and Codex still routed to
  /// `unspiked` from before they were wired — which made every daemon-side operation on
  /// their loops a silent no-op: a goal-based Copilot loop was created as a node that
  /// *looked* running but had no session until a human opened it, deleting one left its
  /// session alive forever, and message edges into one always failed.
  public static func zmxBacked(_ kind: CLISessionBackendKind) -> CLISessionBackend {
    CLISessionBackend(
      kind: kind,
      launch: { node, projectPath in
        await ZmxSessionLauncher.start(node, projectPath: projectPath)
      },
      terminate: { node, projectPath in
        await ZmxSessionLauncher.kill(node, projectPath: projectPath)
      },
      restart: { node, projectPath in
        await ZmxSessionLauncher.restart(node, projectPath: projectPath)
      },
      sendInput: { node, text, projectPath in
        if kind == .nod, let delivered = await NodSessionLog.deliver(text, to: node) {
          return delivered
        }
        return await ZmxSessionLauncher.send(text, to: node, projectPath: projectPath)
      },
      // The one operation that is genuinely per-backend, because how a session can be
      // asked what it is doing is the thing the three CLIs differ on most. Claude Code
      // reports into its own label store through hooks graphcode installs; Copilot has no
      // hook mechanism at all and is read from the event log it writes regardless.
      presence: { node, projectPath in
        switch kind {
        case .claudeCode:
          return await ZmxSessionLauncher.presence(of: node, projectPath: projectPath)
        case .copilotCLI:
          return await CopilotSessionLog.presence(of: node, projectPath: projectPath)
        case .codex:
          return await ZmxSessionLauncher.codexPresence(of: node, projectPath: projectPath)
        case .openCode, .pi, .antigravity:
          // Its plugin (pi's extension, Antigravity's hooks) writes the same labels Claude
          // Code's hooks do, so the same reader serves all three — see `OpenCodePresencePlugin`.
          return await ZmxSessionLauncher.presence(of: node, projectPath: projectPath)
        case .nod:
          return await NodSessionLog.presence(of: node, projectPath: projectPath)
        }
      },
      usage: { node, projectPath in
        kind == .nod
          ? await NodSessionLog.usage(of: node, projectPath: projectPath)
          : await ZmxSessionLauncher.usage(of: node, projectPath: projectPath)
      },
      // Per-backend for the same reason `presence` is, and it was not: the label this
      // used to read for all three is written by a hook only Claude Code has, so Copilot
      // and Codex loops reported `nil` forever and their cards kept showing the goal they
      // were created with. Both write their own logs, and those name every tool call.
      activity: { node, projectPath in
        switch kind {
        case .claudeCode:
          return await ZmxSessionLauncher.activity(of: node, projectPath: projectPath)
        case .copilotCLI:
          return await CopilotSessionLog.activity(of: node, projectPath: projectPath)
        case .codex:
          return await CodexSessionLog.activity(of: node, projectPath: projectPath)
        case .openCode, .pi, .antigravity:
          return await ZmxSessionLauncher.activity(of: node, projectPath: projectPath)
        case .nod:
          return await NodSessionLog.activity(of: node, projectPath: projectPath)
        }
      },
      // Every backend narrates before it acts, and all three write that narration to disk
      // — so the summary rail costs three tail reads and no tokens. See
      // `SummaryBeatBuilder` for why there is no model in this path.
      //
      // **Gated here rather than in `GraphStore`.** The setting is about whether graphcode
      // watches a session this closely at all, which is a property of the reading, not of
      // the graph; and keeping the store policy-free is what lets its tests inject a
      // reader without a settings file on disk.
      summary: { node, projectPath in
        let settings = GraphcodeSettingsStore.load()
        // An empty reading rather than `nil`: the store reads that as "this node carries
        // no summary" and clears one it already has, which is what switching the
        // experiment off has to mean. `nil` would leave the last beat on every card.
        guard settings.summarisesLoops else { return SummaryReading(beats: []) }
        let reading: SummaryReading?
        switch kind {
        case .claudeCode:
          reading = await ClaudeSessionLog.summary(of: node, projectPath: projectPath)
        case .copilotCLI:
          reading = await CopilotSessionLog.summary(of: node, projectPath: projectPath)
        case .codex:
          reading = await CodexSessionLog.summary(of: node, projectPath: projectPath)
        case .openCode:
          // OpenCode keeps its transcript in SQLite rather than a file to tail; nothing
          // narrates a beat yet, and a nil reading leaves the card without a rail rather
          // than with one that guesses.
          reading = nil
        case .pi, .antigravity:
          // Deliberately none: pi loops carry no summary rail, and a nil reading leaves the
          // card without one rather than with a rail that guesses.
          reading = nil
        case .nod:
          reading = await NodSessionLog.summary(of: node, projectPath: projectPath)
        }
        // The optional second pass, which is the only part of this that costs anything.
        // Off, `applied` returns what it was given untouched.
        guard let reading else { return nil }
        return await SummaryModelWriter.applied(
          to: reading, node: node, projectPath: projectPath, settings: settings)
      },
      sessionTitle: { node, projectPath in
        switch kind {
        case .claudeCode:
          return await ClaudeSessionLog.sessionTitle(of: node, projectPath: projectPath)
        case .copilotCLI, .codex, .openCode, .pi, .antigravity, .nod:
          return nil
        }
      },
      startResult: { node, projectPath in
        await ZmxSessionLauncher.startResult(node, projectPath: projectPath)
      },
      terminateResult: { node, projectPath in
        await ZmxSessionLauncher.terminateResult(node, projectPath: projectPath)
      },
      exists: { node, projectPath in
        await ZmxSessionLauncher.sessionExists(node, projectPath: projectPath)
      },
      enumerate: { await ZmxSessionLauncher.enumerateSessionIDs() }
    )
  }

  /// The reference backend — every other capability row is diffed against this one,
  /// since Claude Code is what graphcode itself is built in.
  public static let claudeCode = zmxBacked(.claudeCode)

  /// A backend graphcode knows the name of but has not been spiked against
  /// (docs/07-roadmap.md#phase-5--multi-backend).
  ///
  /// Every operation is a no-op that reports failure rather than a plausible-looking
  /// guess at the CLI's flags. An adapter that *looks* implemented but invokes a command
  /// nobody has run is worse than an honest stub: it turns "we haven't done this yet"
  /// into a silent runtime failure a user has to debug. All three current backends are
  /// spiked, so nothing reaches this today — it exists for the next backend added to the
  /// enum before anyone has run its CLI.
  ///
  /// `terminate` is the one real operation: the session name is backend-independent
  /// (`graphcode-<node id>`), so killing it guesses nothing about the CLI — and a no-op
  /// here leaked the PTY of any node that ever reached this stub on delete (#196).
  public static func unspiked(_ kind: CLISessionBackendKind) -> CLISessionBackend {
    CLISessionBackend(
      kind: kind,
      launch: { _, _ in },
      terminate: { node, projectPath in
        await ZmxSessionLauncher.kill(node, projectPath: projectPath)
      },
      sendInput: { _, _, _ in .notTyped },
      presence: { _, _ in PresenceReading(presence: .absent, confidence: .reported) },
      usage: { _, _ in nil },
      startResult: { _, _ in .failure(.unavailable("backend is not spiked")) },
      terminateResult: { _, _ in .success(()) },
      exists: { _, _ in false }, enumerate: { [] }
    )
  }

  /// Spiked backends share the zmx-backed adapter — the operations are session-level,
  /// not agent-level, so they never needed a per-backend implementation. `unspiked`
  /// remains the honest stub for any backend added to the enum before it's been run.
  public static func backend(for kind: CLISessionBackendKind) -> CLISessionBackend {
    kind.isSpiked ? zmxBacked(kind) : unspiked(kind)
  }

  /// The adapter a node's own `backend` selects. One lookup so no call site has to
  /// remember the mapping.
  public static func backend(for node: LoopNode) -> CLISessionBackend {
    backend(for: node.backend)
  }

  // MARK: - The hooks `GraphStore` is wired with

  /// Launches and kills that nobody awaits.
  static let detached = DetachedSessionWork()

  /// Fire-and-forget, matching `GraphStore.onEnsureSession`'s synchronous shape — the
  /// caller is an actor applying a graph command and shouldn't block on process
  /// spawning. Routing through `backend(for:)` is what makes a node's chosen backend
  /// mean something at runtime rather than only in the picker.
  public static let ensureSession: @Sendable (LoopNode, String?) -> Void = { node, path in
    // A start on another machine opens its terminal there, and may wait long for the machine.
    let isRemote = path.flatMap(RemoteProjectLocation.parse(projectPath:)) != nil
    let isStillWanted = isRemote ? nil : LaunchTurns.isStillWanted
    detached.run(path) {
      guard let isStillWanted else { return await backend(for: node).launch(node, path) }
      await LaunchTurns.shared.run(if: isStillWanted) {
        await backend(for: node).launch(node, path)
      }
    }
  }

  public static let restoreRebootedSessions: @Sendable ([LoopNode], String) async -> Void = {
    nodes, path in
    await ZmxSessionLauncher.restoreRebootedRemote(nodes, projectPath: path)
  }

  static let recoverSession:
    @Sendable (LoopNode, String?, Bool) async -> ZmxSessionLauncher.StartOutcome = {
      node, path, resumeOnly in
      await ZmxSessionLauncher.start(
        node, projectPath: path, resumeOnly: resumeOnly, isPatient: false)
    }

  public static let terminateSession: @Sendable (LoopNode, String?) -> Void = { node, path in
    detached.run(path) { await backend(for: node).terminate(node, path) }
  }

  /// Ends a resolved loop's session, keeping its transcript resumable. Session-level like
  /// `sessionAlive`, so it needs no per-backend adapter.
  public static let endSession: @Sendable (LoopNode, String?) async -> Bool = { node, path in
    await ZmxSessionLauncher.endKeepingTranscript(node, projectPath: path)
  }

  public static let attachedClients: @Sendable (LoopNode, String?) async -> Int? = {
    node, path in
    await ZmxSessionLauncher.attachedClients(node, projectPath: path)
  }

  /// Returns whether an earlier conversation was resumed.
  public static let resumeSession: @Sendable (LoopNode, String?) async -> Bool = {
    node, path in
    await ZmxSessionLauncher.resume(node, projectPath: path)
  }

  /// Awaited rather than detached: `GraphStore.restartNode` needs the answer.
  public static let restartSession: @Sendable (LoopNode, String?) async -> Bool = {
    node, path in
    await backend(for: node).restart(node, path)
  }

  /// The rename gate `GraphStore` is wired with — see `ZmxSessionLauncher.awaitRenameWindow`.
  public static let awaitRenameWindow: @Sendable (LoopNode, String?) async -> Bool = {
    node, projectPath in
    await ZmxSessionLauncher.awaitRenameWindow(of: node, projectPath: projectPath)
  }

  /// The `.message` transport `GraphStore` is wired with — routed through the *target's*
  /// backend, since it's the target's session being typed into.
  public static let deliverMessage: @Sendable (LoopNode, String, String?) async -> MessageDelivery =
    {
      node, text, path in
      await backend(for: node).sendInput(node, text, path)
    }

  /// A heartbeat into a local Nod loop, marked as a timer turn so its runtime keeps one
  /// waiting at most. `nil` leaves the heartbeat to `deliverMessage`.
  public static let deliverHeartbeat:
    @Sendable (LoopNode, String, String?) async -> MessageDelivery? = { node, text, path in
      guard node.backend == .nod, RemoteProjectLocation.parse(projectPath: path ?? "") == nil
      else { return nil }
      return await NodSessionLog.deliver(text, to: node, origin: .timer)
    }

  /// The usage-reading hook `GraphStore` is wired with.
  public static let readUsage: @Sendable (LoopNode, String?) async -> UsageSample? = {
    node, path in
    await backend(for: node).usage(node, path)
  }

  /// The goal-verdict hook `GraphStore` is wired with — backend-specific records, read
  /// in one place because none of them needs the adapter's session plumbing.
  public static let readGoalVerdict: @Sendable (LoopNode, String?) async -> GoalVerdict? = {
    node, path in
    await GoalVerdictReader.verdict(of: node, projectPath: path)
  }

  /// The activity-reading hook `GraphStore` is wired with.
  public static let readActivity: @Sendable (LoopNode, String?) async -> String? = {
    node, path in
    await backend(for: node).activity(node, path)
  }

  /// The summary-reading hook `GraphStore` is wired with.
  public static let readSummary: @Sendable (LoopNode, String?) async -> SummaryReading? = {
    node, path in
    await backend(for: node).summary(node, path)
  }

  public static let readSessionTitle: @Sendable (LoopNode, String?) async -> String? = {
    node, path in
    await backend(for: node).sessionTitle(node, path)
  }

  public static let readCurrentSessionTitle: @Sendable (LoopNode, String?) -> String? = {
    node, path in
    guard node.backend == .claudeCode else { return nil }
    return ClaudeSessionLog.currentSessionTitle(of: node, projectPath: path)
  }

  /// The presence-reading hook `GraphStore` is wired with. The last missing link in a
  /// chain that was otherwise complete: `presence` was implemented on every adapter and
  /// called by nothing, so every surface had only `LoopState` to go on and a loop that
  /// had finished its turn read RUNNING until a human stopped it.
  /// The liveness hook `GraphStore` is wired with — session-level like `terminate`,
  /// so it needs no per-backend adapter.
  public static let sessionAlive: @Sendable (LoopNode, String?) async -> Bool = { node, path in
    await ZmxSessionLauncher.isSessionAlive(node, projectPath: path)
  }

  /// The three-way form of `sessionAlive`, for every decision that would launch, kill,
  /// resolve, prune or forget on a `false`. Wired into the daemon's registry explicitly
  /// (`ProjectRegistry.init(sessionLiveness:)`); a store without it derives `.live` /
  /// `.absent` from `sessionAlive` and never produces `.unknown`.
  public static let sessionLiveness: @Sendable (LoopNode, String?) async -> SessionLiveness = {
    node, path in
    await ZmxSessionLauncher.sessionLiveness(node, projectPath: path)
  }

  public static let readPresence: @Sendable (LoopNode, String?) async -> PresenceReading = {
    node, path in
    await backend(for: node).presence(node, path)
  }

  /// The board-composing hook `GraphStore` is wired with.
  ///
  /// Not on `CLISessionBackend` itself, unlike every reading beside it, and the reason is
  /// what it reads: a board is composed from `LoopSummary` — a value the store already
  /// holds — rather than from anything in the session's own transcript. The backend matters
  /// only for *which CLI is invoked to write it*, which `SummaryBoardComposer` takes off the
  /// node. An adapter method here would be four identical implementations.
  public static let composeBoard:
    @Sendable (LoopNode, LoopSummary, String?, String?) async -> SummaryBoard? = {
      node, summary, closing, path in
      await SummaryBoardComposer.compose(
        node: node, summary: summary, closing: closing, projectPath: path)
    }
}
