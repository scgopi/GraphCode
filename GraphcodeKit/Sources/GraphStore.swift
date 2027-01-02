import Foundation
import MailroomKit

/// Owns the daemon's one `LoopGraph`, applies commands, automatically fires `.handoff`
/// edges when a node resolves, keeps time-based nodes' sessions alive, and broadcasts
/// the updated graph to every connected client. This is the whole of what makes
/// `graphcoded` load-bearing from Phase 3 on — see
/// docs/07-roadmap.md#phase-3--orchestrator-automation.
///
/// Note what this deliberately does *not* do: schedule anything. An earlier version ran
/// a `Task.sleep` timer per time-based node and fired a headless `claude -p` on each
/// tick, discarding the output — which left a human nothing to attach to, watch, or
/// steer. Recurrence now lives inside the session itself (`/loop` in the node's own
/// prompt, see `LoopNode.triggerPrompt`), so this store's only remaining job for a
/// time-based node is making sure its session exists.
///
/// Lives in `GraphcodeKit`, not `graphcoded/Sources`, even though only the daemon
/// instantiates it in production: it has no socket/process-lifecycle coupling of its
/// own (connections are `DaemonConnection` channels handed to it), so it's
/// cleanly unit-testable from `graphcodeTests` without spinning up a real daemon
/// process or socket.
///
/// No `.global` Orchestrator Graph yet (still deferred, see `LoopGraph`'s doc comment).
/// This actor itself still has no persistence of its own — from Phase 4 on that's
/// `ProjectRegistry`'s job, via the `onGraphChanged` hook below, since `GraphStore`
/// owns exactly one graph and has no notion of "which project" it belongs to.
///
/// Connection identity (the `id: UUID` `addConnection`/`removeConnection` take) is now
/// caller-supplied rather than generated here — `ProjectRegistry` owns one `UUID` per
/// live socket end-to-end across every project it might join over that socket's
/// lifetime, so it needs to be the one minting it.

public enum GraphStoreCommandResult: Equatable, Sendable {
  case applied(graph: LoopGraph)
  case rejected(message: String, graph: LoopGraph)
}

/// An invalidated project-open lifetime can never be reactivated by a suspended open.
final class ProjectTransferLease: @unchecked Sendable {
  private let lock = NSLock()
  private var active = true

  var isActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return active
  }

  func invalidate() {
    lock.lock()
    active = false
    lock.unlock()
  }

  @discardableResult
  func withActive(_ operation: () -> Void) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard active else { return false }
    operation()
    return true
  }
}

public actor GraphStore {
  public private(set) var graph: LoopGraph
  private var connections: [UUID: DaemonConnectionChannel] = [:]
  private var projectTransferLease: ProjectTransferLease?
  private struct TransferAuthorization {
    let token: UUID
    let graphID: UUID
    let channel: DaemonConnectionChannel
    let lease: ProjectTransferLease
  }
  private var transferAuthorizations: [UUID: TransferAuthorization] = [:]
  private struct CheckedImport {
    let graphID: UUID
    let token: UUID
    let connectionID: UUID
    let channel: DaemonConnectionChannel?
  }
  /// What each connection announced it can read (`DaemonCommand.announce`) — what
  /// decides whether a presence tick reaches it as a delta or as the whole snapshot.
  private var connectionCapabilities: [UUID: Set<String>] = [:]
  /// One counter for every frame this store sends about its graph — snapshots and
  /// presence deltas alike — so a client can order them (`DaemonEvent.nodesChanged`).
  private var revision = 0
  private var commandTail: Task<GraphStoreCommandResult, Never>?
  private var commandTailID: UInt64?
  private var nextCommandID: UInt64 = 0
  // Tests observe actual queue admission instead of guessing with sleeps.
  var queuedCommandSequence: UInt64 { nextCommandID }
  private let onGraphChanged: (@Sendable (LoopGraph) -> Void)?
  /// Must queue the save before it returns, so that saves land in the order this actor
  /// asked for them. The completion says whether it reached the disk.
  private let onSave: (@Sendable (LoopGraph, @escaping @Sendable (Bool) -> Void) -> Void)?
  private let onSaveDurably: (@Sendable (LoopGraph, @escaping @Sendable (Bool) -> Void) -> Void)?
  private let onGraphEvent: (@Sendable (DaemonEvent) -> [UUID: DaemonWireEnvelope])?
  private let onConnectionFailure: (@Sendable (UUID) -> Void)?
  private let onEnsureSession: (@Sendable (LoopNode, String?) -> Void)?
  /// Whether a launch or a kill that `onEnsureSession` or `onTerminateSession` began is still
  /// running.
  private let onHasSessionWork: (@Sendable () -> Bool)?
  private let onRestoreRebootedSessions: (@Sendable ([LoopNode], String) async -> Void)?
  private let onTerminateSession: (@Sendable (LoopNode, String?) -> Void)?
  /// Kills a loop's session and, for an unattended loop, relaunches it on the same
  /// transcript. Awaited, unlike the two above: the answer is whether the old session
  /// is confirmed gone, and `restartNode` must not say so until it is.
  private let onRestartSession: (@Sendable (LoopNode, String?) async -> Bool)?
  private let onEvaluatePredicate: (@Sendable (ShellPredicate) async -> Bool)?
  /// `onEvaluatePredicate` with the evidence kept: pass/fail plus the run's output tail
  /// (`ShellPredicateEvaluator.check`). Goal polling prefers this when wired, so a
  /// failing stop condition can tell the session *why* it isn't done; the plain hook
  /// stays for the `until`-guard and for every test that stubs a bare yes/no.
  private let onCheckPredicate: (@Sendable (ShellPredicate) async -> PredicateOutcome?)?
  private let onDeliverMessage: (@Sendable (LoopNode, String, String?) async -> MessageDelivery)?
  /// A heartbeat by a way of its own, when the session has one; `nil` sends it as a message.
  private let onDeliverHeartbeat: (@Sendable (LoopNode, String, String?) async -> MessageDelivery?)?
  private let onAwaitRenameWindow: (@Sendable (LoopNode, String?) async -> Bool)?
  private let onCaptureScript: (@Sendable (ShellPredicate) async -> String?)?
  private let onReadUsage: (@Sendable (LoopNode, String?) async -> UsageSample?)?
  private let onReadGoalVerdict: (@Sendable (LoopNode, String?) async -> GoalVerdict?)?
  private let onNodGoalDone: (@Sendable (LoopNode, String?) async -> Void)?
  private let onNodGoalChanged: (@Sendable (LoopNode, String?) async -> Void)?
  private let onEndSession: (@Sendable (LoopNode, String?) async -> Bool)?
  private let onAttachedClients: (@Sendable (LoopNode, String?) async -> Int?)?
  private let onRestsAtPrompt: (@Sendable (LoopNode, String?) async -> Bool)?
  private let onResumeSession: (@Sendable (LoopNode, String?) async -> Bool)?

  public enum Revival: Sendable {
    case resumed
    case nothingToResume
    case failed
  }
  /// Resumes the earlier conversation of a loop that a human attends, or starts nothing.
  private let onReviveSession: (@Sendable (LoopNode, String?) async -> Revival)?
  /// Whether the session's screen asks something that Enter would answer.
  private let onShowsDialog: (@Sendable (LoopNode, String?) async -> Bool)?
  /// Whether a session that is gone was killed hard, and neither finished nor was ended.
  private let onSessionCrashed: (@Sendable (UUID) async -> Bool)?
  private let onResolvedSessionGrace: (@Sendable () -> Duration?)?
  private let onReadActivity: (@Sendable (LoopNode, String?) async -> String?)?
  /// What a working session has narrated, folded into `LoopNode.summary`. `nil` when
  /// nothing produces beats — no reader wired, or the human has left the producer off.
  private let onReadSummary: (@Sendable (LoopNode, String?) async -> SummaryReading?)?
  private let onReadSessionTitle: (@Sendable (LoopNode, String?) async -> String?)?
  private let onReadCurrentSessionTitle: (@Sendable (LoopNode, String?) -> String?)?
  private let onReadPresence: (@Sendable (LoopNode, String?) async -> PresenceReading)?
  /// Whether a local loop's session is alive and not a husk — what decides if a pane
  /// closing may resolve the loop (`sessionPermitsResolution`).
  private let onSessionAlive: (@Sendable (LoopNode, String?) async -> Bool)?
  /// The three-way form of `onSessionAlive`, which every decision that would launch, kill,
  /// resolve or type on a `false` asks instead (`sessionLiveness(of:)`): a session zmx could
  /// not get an answer out of is `.unknown`, which none of them may act on. Absent, it is
  /// derived from `onSessionAlive` and never answers `.unknown`.
  private let onSessionLiveness: (@Sendable (LoopNode, String?) async -> SessionLiveness)?

  /// Whether the terminal pane that opens an attended loop launches its session. The Mac
  /// app's panes do (`GhosttyTerminalView` starts the agent); the Windows shell's panes only
  /// attach, so there opening a loop (`resumeSession`) is the daemon's cue to start it.
  private let panesLaunchAttendedSessions: Bool

  public static let platformPanesLaunchAttendedSessions: Bool = {
    #if os(Windows)
      false
    #else
      true
    #endif
  }()
  /// Cross-graph `.spawn`. `GraphStore` owns exactly one graph and cannot reach another,
  /// so it hands the request up to `ProjectRegistry`, which is the layer that knows every
  /// open project — the same split that keeps this actor unaware multi-project routing
  /// exists at all.
  private let onSpawnIntoProject: (@Sendable (String, NodeDraft) -> Void)?
  /// Appends one episode record to a node's memory log (`NodeMemory`) — objective facts
  /// the daemon witnessed: pass boundaries, resolutions, metric readings, staged
  /// hand-offs. Injected like every other side effect so the store stays unit-testable
  /// with no filesystem.
  private let onAppendMemory: (@Sendable (UUID, String) -> Void)?
  /// Tears a deleted node's memory down alongside its session.
  private let onRemoveMemory: (@Sendable (UUID) -> Void)?
  private let onSyncSessionTitle: (@Sendable (UUID, String) -> Void)?
  private let onReadAppliedSessionTitle: (@Sendable (UUID) -> String?)?
  private let onRecordAppliedSessionTitle: (@Sendable (UUID, String) -> Void)?
  private let onRemoveSessionTitle: (@Sendable (UUID) -> Void)?
  /// Replaces a node's playbook, snapshotting the old one (`NodeMemory.refinePlaybook`).
  /// Returns whether the write happened — refinement is the one memory write whose
  /// failure the author must hear about, since they will work *from* it next wake.
  private let onRefinePlaybook: (@Sendable (UUID, String) -> Bool)?
  /// Restores the previous playbook, consuming a snapshot (`NodeMemory.rollbackPlaybook`).
  private let onRollbackPlaybook: (@Sendable (UUID) -> Bool)?
  /// Receives an error raised in a sub-graph store — `runInSubGraph` hands the child
  /// a sink it drains and re-announces on the parent, whose connections are the ones
  /// clients actually listen on. A child owns none of its own, so without this every
  /// refusal inside a composite was said to nobody.
  private let onAnnounceError: (@Sendable (String) -> Void)?
  /// The backend a new loop starts on when nothing else decided — Settings → Sessions,
  /// read fresh at every creation so changing the picker applies to the next loop. `nil`
  /// (tests, and any client that never wires it) leaves `NodeDraft.effectiveBackend` to
  /// answer, which is Claude Code.
  private let onDefaultBackend: (@Sendable () -> CLISessionBackendKind)?
  /// The backends of loops that did not exist before, a new composite's workers included.
  /// Imports are left out: a move between projects is one, and its loops are not new.
  private let onLoopsCreated: (@Sendable ([CLISessionBackendKind]) -> Void)?
  /// Whether the daemon-heartbeat experiment is on, read fresh at every gate — creation,
  /// and every tick — so flipping the Settings toggle applies immediately. `nil` (tests
  /// that don't care, and any client that never wires it) means off, which is the
  /// experiment's default.
  private let onHeartbeatEnabled: (@Sendable () -> Bool)?
  /// Draws one finished pass (`SummaryBoardComposer`). `nil` when nothing composes boards,
  /// which is every test that did not ask for one.
  private let onComposeBoard:
    (@Sendable (LoopNode, LoopSummary, String?, String?) async -> SummaryBoard?)?
  /// Whether the human has the picture switched on, asked fresh at every tick — so
  /// switching it off empties the boards on the next poll without restarting anything, the
  /// same contract `onHeartbeatEnabled` has.
  private let onBoardsEnabled: (@Sendable () -> Bool)?
  /// Whether the Mailroom is on — read fresh at every gate — so flipping the Settings
  /// toggle (or the beta ramp resolving) applies to the next post without restarting
  /// anything. `nil` (tests that don't care, and any client that never wires it) means
  /// off, which is the ramp's default.
  private let onMailroomEnabled: (@Sendable () -> Bool)?
  /// The newest pass each node has already been *asked* about, drawn or not.
  ///
  /// Without this, `NONE` — the answer the composer is told to give for a thin pass, and
  /// the answer most passes get — would leave the node's board stamped with an older pass
  /// and make it a candidate again on the very next tick. One declined pass would become a
  /// model call every fifteen seconds for as long as the loop stayed on it, which is the
  /// one cost this whole path promises to bound.
  ///
  /// In memory rather than in the graph file, deliberately: it is a record of what was
  /// *spent*, not of what a loop is, and re-drawing one pass after a daemon restart is a
  /// far better failure than persisting a refusal for ever.
  ///
  /// Pruned to the graph's own nodes on every sweep. A deleted loop's entry would otherwise
  /// outlive it, and `graphcoded` runs for weeks — which is precisely how the PTY leak this
  /// path already had turned "one descriptor" into an exhausted host.
  private(set) var boardAttempts: [UUID: Int] = [:]
  /// What each node's session last said in full, from the newest reading that saw a turn
  /// end — the composer's only view of the work itself rather than of a sentence about it.
  ///
  /// In memory beside `boardAttempts`, and pruned with it: this is a page of the agent's
  /// own output, and persisting it would put a slice of every session into a graph file
  /// that has never held one. A daemon restart costs the next turn's answer, nothing more.
  private var lastClosing: [UUID: String] = [:]
  /// How many composites deep this store sits: 0 at the project root, 1 inside the
  /// first composite, and so on — see `runInSubGraph`, which increments it.
  ///
  /// Two things hang on it: (a) a loop in a sub-graph is a *template* until the
  /// composite is piloted, so nothing created here runs or claims to be running; and
  /// (b) nesting beyond `maxSubGraphDepth` is refused outright, so a runaway agent
  /// can't stack composites forever.
  private let subGraphDepth: Int
  /// The remote project a sub-graph store's loops run in. The sub-graph itself is saved
  /// under a made-up path, which every effect would take for a folder on this machine.
  private let remoteProjectPath: String?
  /// The path to hand to anything that acts on a loop's session, at any depth.
  private var effectPath: String { remoteProjectPath ?? graph.project.path }
  /// Where this store hands poller/heartbeat arm-and-cancel requests when it is too
  /// ephemeral to own them — every sub-graph store, which is built per command and
  /// whose timers would die with it. `nil` at the project root, which owns recurrence
  /// for its own loops directly and for sub-graph loops via the descent in
  /// `evaluateGoalDescending`/`deliverHeartbeatDescending`.
  private let recurrence: RecurrenceSink?
  /// Where a sub-graph store hands the follow-ups it cannot keep, for the same reason:
  /// its queue would be thrown away with it at the end of the command.
  private let followUps: FollowUpSink?
  /// The graph around a composite's own, where a message to one of its loops may come from.
  private let surroundings: LoopGraph?
  static let maxSubGraphDepth = 6
  /// Of the loops that are not finished. Those that are cost nothing but their place in the file.
  static let maxUnfinishedLoops = 100
  /// A loop that starts one short loop after another never has many unfinished ones, so what
  /// loops add is counted with the finished ones too. A person is not stopped by this.
  static let maxLoopsAddedByLoops = 300
  private var goalPollers: [UUID: Task<Void, Never>] = [:]
  /// Blank-titled Claude loops holding their initial launch briefly for a suggested title.
  private var pendingTitleLaunches: [UUID: Task<Void, Never>] = [:]
  private let titleLaunchHoldDuration: Duration
  /// When each loop's session was last restarted in place. A pane that watched that
  /// kill reports an exit, and for this long afterwards the report is the restart's
  /// own doing rather than the loop finishing. In-memory: a daemon restart forgetting
  /// it costs nothing, since the sessions it relaunches are not these.
  private var recentRestarts: [UUID: Date] = [:]
  static let restartResolutionGrace: TimeInterval = 60
  /// The experiment's timers — one per heartbeat-driven time loop, alive whether the
  /// Settings toggle is on or off. The *tick* checks the toggle, not the arming: a
  /// timer that skips its beat costs one closure call a minute, and it means flipping
  /// the experiment on mid-run starts existing heartbeat loops beating without anyone
  /// re-arming anything.
  private var heartbeatTimers: [UUID: Task<Void, Never>] = [:]
  /// Workspace fingerprints at the last *failing* predicate run, the failure tail
  /// last relayed to each node's session, and the fingerprint whose unchanged tree
  /// has already bought an idle loop its one re-awake. In-memory on purpose: a daemon
  /// restart forgetting these costs one extra predicate run, and persisting a cache
  /// whose whole point is skipping work would be work. Shared with sub-graph stores
  /// (which are built per command and would otherwise forget all three between
  /// one-shot evaluations) via `goalCache`.
  private let goalCache: GoalEvaluationCache
  /// Shared with the stores of composites, at any depth.
  private let work: StoreWork
  /// Set by `settle`, once and for all: another store, here or on another machine, has the
  /// project from here on.
  private var isRetired = false
  /// `node send --follow-up` messages waiting for their target to finish its current
  /// turn — drained whenever the store settles (`drainAndBroadcast`) and on each
  /// presence poll. The content is in the target's memory log from the moment it was
  /// queued, so losing this queue to a restart delays the message to the next wake
  /// rather than dropping it.
  /// A deferred delivery: a `--follow-up` message, or a Mailroom watcher's wake for one
  /// post (`watchedPostID`), waiting for its target to go idle.
  struct PendingFollowUp: Equatable {
    let id: UUID
    let nodeID: UUID
    let text: String
    /// The post a watcher's wake is about — what lets `mail watch --off` drop the wakes
    /// still queued, and lets a wake for a post the reader has since read go unsent.
    /// `nil` for a message a peer or a human sent.
    let watchedPostID: Int?
    /// Whether the target's memory log already carries this message. Written the first
    /// time the item is actually put back rather than when it was queued — see
    /// `staged(_:)`.
    var recorded: Bool = false
    /// A retype or a reopened goal was typed into a session this store would have resumed
    /// had it been gone: if the session turns out to be definitely absent by the time the
    /// drain reaches it, the drain resumes it (once) and keeps the message for it.
    var resumesIfAbsent: Bool = false
    /// Addressed to this loop alone by a person or a peer.
    var isDirect: Bool = false
    var sentAt: Date? = Date()
    /// What `text` says without its age.
    var savedText: String?
  }

  private var pendingFollowUps: [PendingFollowUp]
  /// Messages from other machines on their way into a session, and which of them have a task.
  private var savedSends: [SavedMail.Send]
  private var startedSends: Set<UUID> = []
  /// The `savedSends` that found no session. They wait for one, in order (`typeHeld`).
  private var heldSends: Set<UUID> = []
  private var heldSenders: [UUID: UUID] = [:]
  private var heldTries: [UUID: (count: Int, next: Task<Void, Never>?)] = [:]
  private var hasHeldMail = false
  /// Accepted and not yet typed. Once one has to wait, those behind it join it on the disk.
  private var acceptedSends: [(send: SavedMail.Send, sender: UUID?)] = []
  /// The same for finished loops, whose sessions are woken for a message.
  private var acceptedForFinished: [SavedMail.Send] = []
  /// What is being typed at this moment, by loop. Whether it arrived is not known yet.
  private var beingTyped: [UUID: String] = [:]
  private enum Ending { case typesNoMore, isSaved }
  private var ending: Ending?
  private var unrecordedRelayed: [SavedMail.Relayed]
  /// The mail in the newest save asked for, of either kind.
  private var writtenMail: SavedMail
  /// The mail known to be on the disk, or `nil` once an ordinary save has written something
  /// else over it — see `secureQueuedMail`.
  private var securedMail: SavedMail?
  /// Logged once, however often it is tried until it works.
  private var mailSaveHasFailed = false
  /// Mail found in the file is kept and delivered even if the flag has since been turned off.
  private let loadedSavedMail: Bool
  /// The newest post that is not yet in the file.
  private var unsavedPost: Int?
  private var isClosed = false
  private let mailSaveDeadline: Duration
  private var unknownNotedAt: [UUID: Date] = [:]
  /// When the drain last resumed a session on behalf of queued work, so a resumed session
  /// that is still starting (and so still reads absent) is not resumed again every pass.
  private var queuedResumeAt: [UUID: Date] = [:]
  /// Each target's `node send` messages still being typed, chained so they land in the
  /// order they were sent — see `typeAfterAcknowledging`.
  private var sessionTyping: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
  private var pendingDeliveryAttempts: Set<UUID> = []
  private var completedTimedOutDeliveries: [UUID: Bool] = [:]
  /// `drainPendingFollowUps` runs across several awaits, and the presence poll that
  /// calls it runs every fifteen seconds: without this, a second drain started while
  /// the first was suspended delivered the same items again and, on finishing, wrote
  /// its own idea of what remained over the first's — dropping whatever had been
  /// queued in between (issue #304: duplicates, lost mail, and out-of-order delivery).
  /// A drain in flight, held as a **lease** rather than a flag: the moment it was taken,
  /// which is also proof of *which* drain holds it.
  ///
  /// A bare boolean was enough while the only unbounded await under it was the presence
  /// read, which now has a deadline. It is not enough for the class: `deliverToSession`
  /// is the same `PTYProcessSession` chain with no deadline of its own — `zmx ls` to
  /// check the session exists, a write per chunk, and `sendRemote` over `ssh` for a
  /// remote loop — so a hang there would hold a bare flag for the life of the daemon
  /// exactly as the presence read did, and every loop in the project would stop
  /// receiving mail with nothing logged (measured: 364s, zero errors). `RemoteEnsureGate`
  /// rejects the plain flag for this same chain and for this same reason.
  ///
  /// So the guard expires. A drain that outlives its lease is a wedge by definition, and
  /// the next one says so in the daemon log and takes over. The successor recovers the
  /// deferred and not-yet-started batch, but leaves an in-flight send alone because its
  /// side effect may already have happened even though the callback never returned.
  private var drainLease: Date?
  private var drainOwner: UUID?
  private var drainBatch: [PendingFollowUp] = []
  private var drainInFlight: PendingFollowUp?
  private var drainDeferred: [PendingFollowUp] = []
  private var followUpPoller: Task<Void, Never>?
  private var followUpBackoffStep = 0
  public static let defaultFollowUpPollInterval: Duration = .seconds(5)
  public static let maxFollowUpPollInterval: Duration = .seconds(60)
  private let followUpPollIntervalOverride: Duration?
  private let followUpPollMaxIntervalOverride: Duration?
  private let onCodespaceRunning: @Sendable (String) async -> Bool

  var isPollingPendingFollowUps: Bool {
    followUpPoller != nil
  }

  var currentFollowUpBackoffStep: Int {
    followUpBackoffStep
  }

  private func hasWaitingFollowUp(where predicate: (PendingFollowUp) -> Bool) -> Bool {
    pendingFollowUps.contains(where: predicate)
      || drainBatch.contains(where: predicate)
      || drainDeferred.contains(where: predicate)
      || drainInFlight.map(predicate) == true
  }

  private var hasWaitingFollowUps: Bool {
    hasWaitingFollowUp { _ in true }
  }

  static func followUpPollBaseInterval(forProjectPath path: String) -> Duration {
    if let remote = RemoteProjectLocation.parse(projectPath: path) {
      if remote.isCodespace {
        return ProjectRegistry.remoteLivenessSweepInterval * ProjectRegistry.codespaceSweepTicks
      }
      return ProjectRegistry.remoteLivenessSweepInterval
    }
    return defaultFollowUpPollInterval
  }

  static func followUpPollDelay(
    forProjectPath path: String,
    backoffStep: Int,
    baseOverride: Duration? = nil,
    maxOverride: Duration? = nil
  ) -> Duration {
    let base = baseOverride ?? followUpPollBaseInterval(forProjectPath: path)
    let cap = maxOverride ?? max(base, maxFollowUpPollInterval)
    let clampedStep = max(0, min(backoffStep, 16))
    let scaled = base * (1 << clampedStep)
    return scaled < cap ? scaled : cap
  }

  /// How long a presence read may take before the store stops waiting on it.
  ///
  /// Every reading in this file runs through `presenceReading(of:)`, and nothing in the
  /// chain below it has a deadline of its own: `onReadPresence` reaches
  /// `PTYProcessSession.waitCollectingOutput`, which ends only when the probe's
  /// `terminationHandler` closes the stream, and `ssh`'s `ConnectTimeout=10` bounds the
  /// connect rather than a command left hanging on a host that has gone away. An `await`
  /// that never returns held the drain's guard for the life of the daemon, which
  /// froze staged delivery for *every* loop in the project — and a frozen queue and an
  /// empty one report exactly the same thing from outside (issue #311).
  ///
  /// Longer than any healthy read: a remote probe is three attempts at
  /// `ConnectTimeout=10` with 1s and 2s of backoff between them (`RemoteEnsureGate`),
  /// so a live-but-slow host still answers inside this. Short enough that a wedge costs
  /// one poll, not the process.
  private let presenceReadDeadline: Duration
  /// How long a three-way liveness read may take before it is `.unknown`: `zmx ls` has no
  /// wall-clock bound of its own, and the queue drain holds one lease for the whole project.
  private let livenessDeadline: Duration

  private let deliveryDeadline: Duration
  private let renewal: NodRenewal
  private let wakeTiming: WakeTiming

  /// How long a drain may hold the queue before another is allowed to take over. Far
  /// longer than any healthy pass (milliseconds) and longer than a pass that meets
  /// several wedged presence reads, each of which is bounded by `presenceReadDeadline`;
  /// short enough that a hang costs minutes rather than the life of the process. The
  /// 300s here is `RemoteEnsureGate.leaseDuration`, arrived at for the same chain.
  private let drainLeaseDuration: Duration

  /// A poller holds `self` weakly, so a store going away already stops it *doing*
  /// anything — but the task itself keeps sleeping in its loop forever. Harmless for
  /// the long-lived project store; sub-graph stores are built per command and hold no
  /// timers at all (recurrence for their loops is forwarded up), so this deinit is a
  /// backstop rather than a leak fix.
  deinit {
    for poller in goalPollers.values { poller.cancel() }
    for timer in heartbeatTimers.values { timer.cancel() }
    for hold in pendingTitleLaunches.values { hold.cancel() }
    for start in laterStarts.values { start.next?.cancel() }
    followUpPoller?.cancel()
  }
  /// Guarded edges whose re-fire is waiting on an `until` predicate — see
  /// `fireOutgoingEdges`, drained by `handle` before it broadcasts.
  private var pendingCycleReentries: [UUID] = []
  /// `.message` edges whose delivery is waiting on a live-session check and possibly a
  /// script run — drained alongside cycle re-entries.
  private var pendingMessages: [UUID] = []
  /// `.handoff` edges that just fired and owe their target a word — the nudge that
  /// tells a still-live session its next pass exists, plus the edge's payload when it
  /// carries one. Queued because both need awaiting (a script run, a `zmx send`), and
  /// drained before anyone is told what the graph looks like.
  private var pendingHandoffDeliveries: [(edgeID: UUID, isCycleReentry: Bool)] = []
  /// One-off notices to a node's live session (an updated goal, a revised check).
  /// Best-effort: the same fact is always in the memory log first, so a session that
  /// couldn't be reached reads it at its next wake instead.
  private var pendingNudges: [(nodeID: UUID, text: String)] = []
  /// Words for a session whose node just *resolved* — the distill-a-skill ask. Its own
  /// queue because `MessageBus.deliverability` reads the very state resolution wrote,
  /// so the ordinary nudge drain would drop every one of these; this drain types into
  /// the PTY directly and lets an exited session fail the send harmlessly.
  private var pendingResolutionNudges: [(nodeID: UUID, text: String)] = []
  private var resolvedSessionEnders: [UUID: Task<Void, Never>] = [:]
  private var nodGoalNotifications: [UUID: Task<Void, Never>] = [:]
  /// Finished loops whose session was quiet once. Typing a message takes a loop out again: its
  /// agent may not have the message, or may not have logged it, when the next reading is made.
  private var sessionEndCandidates: Set<UUID> = []
  /// Loops whose session is being killed right now: a wake waits, or the kill's retry would
  /// take the session it just started.
  private var sessionsBeingEnded: Set<UUID> = []
  /// When a human last opened a resolved loop, so its session is read again even though the
  /// last reading found none. Cleared by the first reading that finds it live; a resume over
  /// ssh can take minutes, so absent readings before that do not end the watch.
  private var resolvedSessionsOpened: [UUID: Date] = [:]
  static let resolvedSessionOpenWindow: TimeInterval = 600
  /// A reopened loop's new goal on its way to the session: `nil` while the delivery is
  /// being arranged, then the follow-up carrying it. A `node done` sent before it lands
  /// is about the old goal.
  private var goalFollowUps: [UUID: UUID?] = [:]
  /// Messages the orchestrator declined to deliver, newest last. Surfaced so an
  /// undelivered message is visible rather than silently dropped.
  public private(set) var undeliveredMessages:
    [(edgeID: UUID, reason: MessageBus.DeliveryFailure)] =
      []
  private var pendingErrors: [String] = []

  /// `onEnsureSession` is how a time-based node's session gets started without this
  /// actor knowing anything about `zmx` or spawning processes — same injected-closure
  /// idiom as `onGraphChanged`, and for the same reason: `GraphStore` stays unit-testable
  /// with no daemon, no socket, and no child process. `graphcoded` wires it to
  /// `ZmxSessionLauncher`; tests leave it `nil` or capture the calls.
  public init(
    graph: LoopGraph = LoopGraph(project: ProjectRef(path: "", name: "Untitled")),
    deliveryDeadline: Duration = .seconds(45),
    renewal: NodRenewal = .shared,
    wakeTiming: WakeTiming = WakeTiming(),
    onGraphChanged: (@Sendable (LoopGraph) -> Void)? = nil,
    onSave: (
      @Sendable (LoopGraph, @escaping @Sendable (Bool) -> Void) -> Void
    )? = nil,
    onSaveDurably: (
      @Sendable (LoopGraph, @escaping @Sendable (Bool) -> Void) -> Void
    )? = nil,
    onGraphEvent: (@Sendable (DaemonEvent) -> [UUID: DaemonWireEnvelope])? = nil,
    onConnectionFailure: (@Sendable (UUID) -> Void)? = nil,
    onEnsureSession: (@Sendable (LoopNode, String?) -> Void)? = nil,
    onHasSessionWork: (@Sendable () -> Bool)? = nil,
    onRestoreRebootedSessions: (@Sendable ([LoopNode], String) async -> Void)? = nil,
    onFindMissingProvider: (@Sendable (LoopNode, String?) async -> LaunchFailure?)? = nil,
    onTerminateSession: (@Sendable (LoopNode, String?) -> Void)? = nil,
    onRestartSession: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onEvaluatePredicate: (@Sendable (ShellPredicate) async -> Bool)? = nil,
    onCheckPredicate: (@Sendable (ShellPredicate) async -> PredicateOutcome?)? = nil,
    onDeliverMessage: (@Sendable (LoopNode, String, String?) async -> MessageDelivery)? = nil,
    onDeliverHeartbeat: (@Sendable (LoopNode, String, String?) async -> MessageDelivery?)? = nil,
    onAwaitRenameWindow: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onCaptureScript: (@Sendable (ShellPredicate) async -> String?)? = nil,
    onReadUsage: (@Sendable (LoopNode, String?) async -> UsageSample?)? = nil,
    onReadActivity: (@Sendable (LoopNode, String?) async -> String?)? = nil,
    onReadSummary: (@Sendable (LoopNode, String?) async -> SummaryReading?)? = nil,
    onReadSessionTitle: (@Sendable (LoopNode, String?) async -> String?)? = nil,
    onReadCurrentSessionTitle: (@Sendable (LoopNode, String?) -> String?)? = nil,
    onReadPresence: (@Sendable (LoopNode, String?) async -> PresenceReading)? = nil,
    onReadGoalVerdict: (@Sendable (LoopNode, String?) async -> GoalVerdict?)? = nil,
    onNodGoalDone: (@Sendable (LoopNode, String?) async -> Void)? = nil,
    onNodGoalChanged: (@Sendable (LoopNode, String?) async -> Void)? = nil,
    onSessionAlive: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onSessionLiveness: (@Sendable (LoopNode, String?) async -> SessionLiveness)? = nil,
    onEndSession: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onAttachedClients: (@Sendable (LoopNode, String?) async -> Int?)? = nil,
    onRestsAtPrompt: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onResumeSession: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onReviveSession: (@Sendable (LoopNode, String?) async -> Revival)? = nil,
    onSessionCrashed: (@Sendable (UUID) async -> Bool)? = nil,
    onShowsDialog: (@Sendable (LoopNode, String?) async -> Bool)? = nil,
    onSpawnIntoProject: (@Sendable (String, NodeDraft) -> Void)? = nil,
    onAppendMemory: (@Sendable (UUID, String) -> Void)? = nil,
    onRemoveMemory: (@Sendable (UUID) -> Void)? = nil,
    onSyncSessionTitle: (@Sendable (UUID, String) -> Void)? = nil,
    onReadAppliedSessionTitle: (@Sendable (UUID) -> String?)? = nil,
    onRecordAppliedSessionTitle: (@Sendable (UUID, String) -> Void)? = nil,
    onRemoveSessionTitle: (@Sendable (UUID) -> Void)? = nil,
    onRefinePlaybook: (@Sendable (UUID, String) -> Bool)? = nil,
    onRollbackPlaybook: (@Sendable (UUID) -> Bool)? = nil,
    onAnnounceError: (@Sendable (String) -> Void)? = nil,
    onHeartbeatEnabled: (@Sendable () -> Bool)? = nil,
    onResolvedSessionGrace: (@Sendable () -> Duration?)? = nil,
    onDefaultBackend: (@Sendable () -> CLISessionBackendKind)? = nil,
    onLoopsCreated: (@Sendable ([CLISessionBackendKind]) -> Void)? = nil,
    onComposeBoard: (
      @Sendable (LoopNode, LoopSummary, String?, String?) async -> SummaryBoard?
    )? = nil,
    onBoardsEnabled: (@Sendable () -> Bool)? = nil,
    onResolveTemplate: (@Sendable (UUID, String?) -> PromptTemplate?)? = nil,
    onReadStrictReason: (@Sendable (CLISessionBackendKind) -> String?)? = nil,
    onMailroomEnabled: (@Sendable () -> Bool)? = nil,
    goalCache: GoalEvaluationCache? = nil,
    work: StoreWork? = nil,
    recurrence: RecurrenceSink? = nil,
    followUps: FollowUpSink? = nil,
    surroundings: LoopGraph? = nil,
    presenceReadDeadline: Duration = .seconds(45),
    livenessDeadline: Duration = .seconds(15),
    mailSaveDeadline: Duration = .seconds(5),
    drainLeaseDuration: Duration = .seconds(300),
    followUpPollInterval: Duration? = nil,
    followUpPollMaxInterval: Duration? = nil,
    onCodespaceRunning: (@Sendable (String) async -> Bool)? = nil,
    titleLaunchHoldDuration: Duration = .seconds(10),
    remoteProjectPath: String? = nil,
    subGraphDepth: Int = 0,
    panesLaunchAttendedSessions: Bool = GraphStore.platformPanesLaunchAttendedSessions
  ) {
    let savedMail = graph.savedMail ?? SavedMail()
    var graph = graph
    graph.savedMail = nil
    // The graph file reached the disk and the Mailroom's own file did not.
    let lost = savedMail.relayed.flatMap(\.posts).filter { post in
      !graph.mailroom.contains { $0.id == post.id }
    }
    if !lost.isEmpty { graph.mailroom = Mailroom.pruned(graph.mailroom + lost) }
    // Nobody tries any more: whoever did ended with the daemon before.
    for id in graph.nodes.ids { graph.nodes[id: id]?.startTrouble = nil }
    self.graph = graph
    pendingFollowUps = savedMail.followUps.map(PendingFollowUp.init(saved:))
    savedSends = savedMail.sends
    unrecordedRelayed = savedMail.relayed
    loadedSavedMail = !savedMail.isEmpty
    writtenMail = savedMail
    // The daemon before may have died before the Mailroom was written, or either file flushed.
    securedMail = savedMail.isEmpty ? savedMail : nil
    self.onSave = onSave
    self.onSaveDurably = onSaveDurably
    self.subGraphDepth = subGraphDepth
    self.remoteProjectPath = remoteProjectPath
    self.panesLaunchAttendedSessions = panesLaunchAttendedSessions
    self.onGraphChanged = onGraphChanged
    self.onGraphEvent = onGraphEvent
    self.onConnectionFailure = onConnectionFailure
    self.onEnsureSession = onEnsureSession
    self.onHasSessionWork = onHasSessionWork
    self.onRestoreRebootedSessions = onRestoreRebootedSessions
    self.onFindMissingProvider = onFindMissingProvider
    self.onTerminateSession = onTerminateSession
    self.onRestartSession = onRestartSession
    self.onEvaluatePredicate = onEvaluatePredicate
    self.onCheckPredicate = onCheckPredicate
    self.onDeliverMessage = onDeliverMessage
    self.onDeliverHeartbeat = onDeliverHeartbeat
    self.onAwaitRenameWindow = onAwaitRenameWindow
    self.onCaptureScript = onCaptureScript
    self.onReadUsage = onReadUsage
    self.onReadActivity = onReadActivity
    self.onReadSummary = onReadSummary
    self.onReadSessionTitle = onReadSessionTitle
    self.onReadCurrentSessionTitle = onReadCurrentSessionTitle
    self.onReadPresence = onReadPresence
    self.onReadGoalVerdict = onReadGoalVerdict
    self.onNodGoalDone = onNodGoalDone
    self.onNodGoalChanged = onNodGoalChanged
    self.onEndSession = onEndSession
    self.onAttachedClients = onAttachedClients
    self.onRestsAtPrompt = onRestsAtPrompt
    self.onResumeSession = onResumeSession
    self.onReviveSession = onReviveSession
    self.onSessionCrashed = onSessionCrashed
    self.onShowsDialog = onShowsDialog
    self.onResolvedSessionGrace = onResolvedSessionGrace
    self.onSessionAlive = onSessionAlive
    self.onSessionLiveness = onSessionLiveness
    self.onSpawnIntoProject = onSpawnIntoProject
    self.onAppendMemory = onAppendMemory
    self.onRemoveMemory = onRemoveMemory
    self.onSyncSessionTitle = onSyncSessionTitle
    self.onReadAppliedSessionTitle = onReadAppliedSessionTitle
    self.onRecordAppliedSessionTitle = onRecordAppliedSessionTitle
    self.onRemoveSessionTitle = onRemoveSessionTitle
    self.onRefinePlaybook = onRefinePlaybook
    self.onRollbackPlaybook = onRollbackPlaybook
    self.onAnnounceError = onAnnounceError
    self.onHeartbeatEnabled = onHeartbeatEnabled
    self.onDefaultBackend = onDefaultBackend
    self.onLoopsCreated = onLoopsCreated
    self.onComposeBoard = onComposeBoard
    self.onBoardsEnabled = onBoardsEnabled
    self.onResolveTemplate = onResolveTemplate
    self.onReadStrictReason = onReadStrictReason
    self.onMailroomEnabled = onMailroomEnabled
    self.goalCache = goalCache ?? GoalEvaluationCache()
    self.work = work ?? StoreWork()
    self.recurrence = recurrence
    self.followUps = followUps
    self.surroundings = surroundings
    self.presenceReadDeadline = presenceReadDeadline
    self.livenessDeadline = livenessDeadline
    self.mailSaveDeadline = mailSaveDeadline
    self.deliveryDeadline = deliveryDeadline
    self.renewal = renewal
    self.wakeTiming = wakeTiming
    self.drainLeaseDuration = drainLeaseDuration
    self.followUpPollIntervalOverride = followUpPollInterval
    self.followUpPollMaxIntervalOverride = followUpPollMaxInterval
    self.onCodespaceRunning =
      onCodespaceRunning ?? { host in
        await CodespaceRunningCheck.shared.isRunning(host)
      }
    self.titleLaunchHoldDuration = titleLaunchHoldDuration
    if loadedSavedMail {
      let id = self.work.begin("saved messages being delivered")
      Task {
        await self.startSavedSends()
        await self.drainPendingFollowUps()
        self.work.end(id)
      }
    }
  }

  /// The store's one way to ask what a session is doing, and the only place the answer
  /// is bounded. `nil` means there is no reader wired at all — every caller then falls
  /// back to whatever the graph already believes.
  ///
  /// A read that runs out of time is `.unknown`, never a state. That is the distinction
  /// issue #286 established when a `zmx` probe that could not run was being read as
  /// `.absent`: a probe that did not complete says nothing about the session, so a
  /// caller must not turn it into a verdict. Here it means a staged message stays
  /// staged and is tried again, rather than being delivered blindly into a session that
  /// may be mid-turn or held back for ever as if the target were busy.
  private func presenceReading(of node: LoopNode) async -> PresenceReading? {
    guard let onReadPresence else { return nil }
    let path = effectPath
    // The closure is passed rather than trailing: a trailing closure in a `guard let`
    // condition is read as the guard's own body.
    let read = await withDeadline(presenceReadDeadline, { await onReadPresence(node, path) })
    guard let reading = read else {
      // The timeout is the event; the lease is only the backstop. `drain-stall` fires
      // past `drainLeaseDuration`, and a read bounded well below that never reaches it —
      // so the stall that actually happens was the one nothing recorded, which is how
      // issue #311 stayed invisible for a day. A read that ran out of time says a
      // backend is not answering, and that is worth a line whether or not a drain was
      // waiting on it: the presence poll hits this with no client command in flight,
      // and used to leave no trace at all.
      DaemonLog.shared.record(
        "presence-stall",
        DaemonRequestContext.fields + [
          ("node", node.id.uuidString),
          ("deadline_ms", DaemonLog.milliseconds(presenceReadDeadline.timeInterval)),
        ])
      return .unknown
    }
    return reading
  }

  private func goalVerdict(
    of node: LoopNode, _ read: @escaping @Sendable (LoopNode, String?) async -> GoalVerdict?
  ) async -> GoalVerdict? {
    let path = effectPath
    return await Self.read("verdict", of: node, within: presenceReadDeadline) {
      await read(node, path)
    } ?? nil
  }

  /// `nil` when the read ran out of time, and a line in the log: a host that is always too
  /// slow would otherwise lose its label or its summary with nothing to say why.
  private static func read<T: Sendable>(
    _ kind: String, of node: LoopNode, within deadline: Duration,
    _ operation: @escaping @Sendable () async -> T
  ) async -> T? {
    let answer = await withDeadline(deadline, operation)
    if answer == nil {
      DaemonLog.shared.record(
        "read-stall",
        [
          ("read", kind), ("node", node.id.uuidString),
          ("deadline_ms", DaemonLog.milliseconds(deadline.timeInterval)),
        ])
    }
    return answer
  }

  private func recordMemory(_ nodeID: UUID, _ entry: String) {
    onAppendMemory?(nodeID, entry)
  }

  /// Every kill goes through here so no call site can forget the project path — which
  /// is what routes a remote loop's kill to the zmx daemon that actually owns its
  /// session (`ZmxSessionLauncher.kill`).
  private func terminateSession(_ node: LoopNode) {
    onTerminateSession?(node, effectPath)
  }

  /// Every delivery goes through here for the same reason: the path is what lets a
  /// send reach a remote session over ssh instead of asking the local zmx about a
  /// session it has never heard of.
  /// What came of one typing. `deferredUnknown` is its own case because `failed` is read as
  /// "the session is gone" by the two callers that kill or relaunch on it, and a session zmx
  /// could not classify is neither gone nor reachable. `maybe` is the session that may hold
  /// the text already: it is kept with a word about that, and never typed again.
  enum DeliveryOutcome: Sendable, Equatable {
    case delivered
    case maybe
    case deferredUnknown
    case failed
  }

  /// `liveness` is the caller's one fresh answer for this item, passed down so it is not
  /// asked for again; without it the answer is read here (bounded). A failure is re-read
  /// once, so a gate that refused because the session turned unknown is not reported as a
  /// dead one. The transport's own send gate remains the check that races last.
  private func deliverToSession(
    _ target: LoopNode, _ message: String, id: UUID? = nil, liveness: SessionLiveness? = nil
  ) async -> DeliveryOutcome {
    guard let onDeliverMessage else { return .failed }
    sessionEndCandidates.remove(target.id)
    await renewChat(target, because: .message)
    // The deadline passed meanwhile and the message is kept elsewhere.
    if Task.isCancelled { return .failed }
    if onSessionLiveness != nil {
      let known: SessionLiveness
      if let liveness { known = liveness } else { known = await sessionLiveness(of: target) }
      if known == .unknown { return .deferredUnknown }
    }
    if ending == .isSaved { return .failed }
    beingTyped[target.id] = message
    let delivery = await MessageID.$current.withValue(id) {
      await onDeliverMessage(target, message, effectPath)
    }
    beingTyped.removeValue(forKey: target.id)
    switch delivery {
    case .typed: return .delivered
    case .maybeTyped: return .maybe
    case .notTyped: break
    }
    if onSessionLiveness != nil, await sessionLiveness(of: target) == .unknown {
      return .deferredUnknown
    }
    return .failed
  }

  /// For a message that nobody sends again later: an answer that was lost is asked for once more.
  private func deliverForGood(
    _ target: LoopNode, _ message: String, id: UUID?
  ) async -> DeliveryOutcome {
    let first = await deliverToSession(target, message, id: id)
    guard first == .failed, !Task.isCancelled, MessageID.isUnanswered(id) else { return first }
    let second = await deliverToSession(target, message, id: id)
    return second != .delivered && MessageID.isUnanswered(id) ? .maybe : second
  }

  static let mayBeThereTwice =
    "while you were away (this may already have been typed into your session, so do not act on "
    + "it twice)"

  /// Every session start goes through here rather than calling `onEnsureSession` directly,
  /// so no call site can forget the project path — and there are six of them, across node
  /// creation, composite piloting, spawning, and cycle re-entry.
  ///
  /// The path is where the session opens when the node has no worktree of its own. Without
  /// it a daemon-launched loop inherits `graphcoded`'s own directory, which under launchd
  /// is `/`, so the loop ran nowhere near the project it was created in.
  ///
  /// This is also where a **following loop picks up its template's edits** — every start
  /// is a "next run", whatever caused it. The resolve runs before the launch, so the
  /// session opens on the current brief and the node's stored snapshot is refreshed with
  /// it; see `resolvedForLaunch`.
  private func ensureSession(_ node: LoopNode) {
    guard !isRetired else { return }
    onEnsureSession?(resolvedForLaunch(node), graph.project.path)
    guard onFindMissingProvider != nil else { return }
    track("a look for an agent's program") { await self.stopIfProviderMissing(node) }
  }

  /// For the starts of a whole graph, which wait for each other (`LaunchTurns`).
  private func ensureSessionInTurn(_ node: LoopNode) {
    let isStillWanted: @Sendable () async -> Bool = { [weak self] in
      await self?.isStillToStart(node) ?? false
    }
    LaunchTurns.$isStillWanted.withValue(isStillWanted) { ensureSession(node) }
  }

  /// A finished loop is started with its graph too, so only one that finished since stays away.
  private func isStillToStart(_ node: LoopNode) -> Bool {
    guard !isRetired, let now = graph.nodesAtAnyDepth.first(where: { $0.id == node.id }) else {
      return false
    }
    return node.isResolved || !now.isResolved
  }

  /// Whether the node's backend CLI is missing from the launch shell's PATH
  /// (`ProviderPath`). Asked beside the launch rather than before it: `ensureSession` is
  /// synchronous and a login shell takes a moment, and a launch whose CLI is missing
  /// only makes a session that exits at once — which the stop kills anyway.
  private let onFindMissingProvider: (@Sendable (LoopNode, String?) async -> LaunchFailure?)?

  /// How long after a start that gave up the next one comes. A computer that is full or has
  /// just started may need this long, and a loop stopped at night stays stopped till morning.
  static let laterStarts: [Duration] = [.seconds(120), .seconds(600)]

  /// How the start of a loop went whose conversation is still there. A loop whose own pane
  /// resumes it is left to that pane, which asks before it starts over.
  func noteStart(_ nodeID: UUID, _ report: StartReport) async {
    guard !isRetired, let node = graph.nodes[id: nodeID], !node.isResolved else { return }
    switch report {
    case .took:
      guard endStartTrouble(nodeID) else { return }
    case .trouble(let failure):
      guard node.runsUnattended || launchesWhenOpened(node) else { return }
      graph.nodes[id: nodeID]?.startTrouble = failure
    case .notStarted:
      // Says nothing about the conversation, but a loop in trouble needs its next try.
      guard let failure = node.startTrouble else { return }
      return await noteStart(nodeID, .failed(failure))
    case .failed(let failure):
      guard node.runsUnattended || launchesWhenOpened(node) else {
        recordMemory(nodeID, "could not resume: \(failure.title) — its conversation is kept")
        return
      }
      let liveness = await sessionLiveness(of: node)
      // Something else may have brought it back since.
      guard liveness != .live else { return }
      let tried = laterStarts[nodeID]?.count ?? 0
      // A start that a person or a message asked for in between takes no try away.
      let isWaiting = laterStarts[nodeID]?.next != nil
      if !isWaiting, tried >= laterStartDelays.count, liveness == .absent {
        guard stopForMissingProvider(nodeID, failure) else { return }
        break
      }
      graph.nodes[id: nodeID]?.startTrouble = failure
      guard !isWaiting, let last = laterStartDelays.indices.last else { break }
      let next = once(after: laterStartDelays[min(tried, last)], "a loop being started again") {
        $0.startAgain(nodeID)
      }
      laterStarts[nodeID] = (tried + 1, next)
    }
    await broadcast()
  }

  /// The loop's session crashed. It is started again, or was the last time too often.
  func noteCrash(_ nodeID: UUID, limit: SessionLedger.CrashLimit?) async {
    guard !isRetired, let node = Self.locate(nodeID, in: graph)?.node, !node.isResolved else {
      return
    }
    let isLast = limit != nil
    let often =
      switch limit {
      case nil: ""
      case .hour: " several times in an hour"
      case .day: " more than \(SessionLedger.crashesADay) times in a day"
      }
    let failure = LaunchFailure(
      executable: node.backend.executableName ?? node.backend.displayName, backend: node.backend,
      reason: "\(node.backend.displayName) crashed\(often)",
      keepsConversation: true)
    if graph.nodes[id: nodeID] == nil {
      if isLast { onAnnounceError?("\(node.title) stays closed: \(failure.title)") }
    } else if isLast {
      stopForMissingProvider(nodeID, failure)
    } else {
      recordMemory(nodeID, "its session crashed — it is started again")
      graph.nodes[id: nodeID]?.startTrouble = failure
    }
    await broadcast()
  }

  /// `next` is `nil` while a start this one made is under way.
  private var laterStarts: [UUID: (count: Int, next: Task<Void, Never>?)] = [:]
  private var laterStartDelays = GraphStore.laterStarts

  /// Test seam.
  func setLaterStarts(_ delays: [Duration]) { laterStartDelays = delays }

  private func startAgain(_ nodeID: UUID) {
    guard let node = graph.nodes[id: nodeID], !node.isResolved, node.startTrouble != nil else {
      return
    }
    laterStarts[nodeID]?.next = nil
    ensureSession(node)
  }

  @discardableResult
  private func endStartTrouble(_ nodeID: UUID) -> Bool {
    laterStarts.removeValue(forKey: nodeID)?.next?.cancel()
    guard graph.nodes[id: nodeID]?.startTrouble != nil else { return false }
    graph.nodes[id: nodeID]?.startTrouble = nil
    return true
  }

  private func stopIfProviderMissing(_ node: LoopNode) async {
    guard let onFindMissingProvider,
      let failure = await onFindMissingProvider(node, graph.project.path),
      stopForMissingProvider(node.id, failure)
    else { return }
    await broadcast()
  }

  /// A stop rather than a failure: nothing the loop did went wrong, and the restart that
  /// follows the fix must be allowed (`restartNode`). Killed rather than asked, because
  /// there is no agent in the session to ask.
  @discardableResult
  private func stopForMissingProvider(_ nodeID: UUID, _ failure: LaunchFailure) -> Bool {
    guard let node = graph.nodes[id: nodeID], !node.isResolved else { return false }
    setNodeState(nodeID, .stopped)
    graph.nodes[id: nodeID]?.launchFailure = failure
    cancelGoalPoller(nodeID)
    cancelHeartbeat(nodeID)
    cancelTitleLaunchHold(for: nodeID)
    // Ending the session for good would forget the conversation too.
    if failure.keepsConversation == true {
      recordMemory(
        nodeID,
        "stopped: \(failure.title) — its conversation is kept, restart the loop to try again")
      fireOutgoingEdges(from: nodeID, sourceSucceeded: false)
      return true
    }
    recordMemory(
      nodeID,
      "stopped: \(failure.title) — install \(failure.backend.displayName) or add the folder "
        + "containing \(failure.executable) to the login shell's PATH, then restart the loop")
    terminateSession(node)
    fireOutgoingEdges(from: nodeID, sourceSucceeded: false)
    return true
  }

  /// The restart after the fix. `sessionRestarts` moves because it is the app's cue to
  /// remount the workspace it closed for the restart (`SessionRestart.pendingReopen`).
  private func relaunchAfterMissingProvider(_ node: LoopNode, _ failure: LaunchFailure) {
    graph.nodes[id: node.id]?.launchFailure = nil
    graph.nodes[id: node.id]?.sessionRestarts += 1
    setNodeState(node.id, node.runsUnattended ? .running : .idle)
    recordMemory(node.id, "restarted after \(failure.title) — launching again")
    guard node.runsUnattended || (failure.keepsConversation == true && node.backend == .nod),
      let relaunched = graph.nodes[id: node.id]
    else { return }
    if relaunched.loopType == .goalBased { armGoalPoller(for: relaunched) }
    armHeartbeat(for: relaunched)
    ensureSession(relaunched)
  }

  // MARK: - Template follows

  /// Asks the storage layer for the template a loop follows, when it can. Injected
  /// like every other side effect so tests can stand in a scratch directory; the
  /// production wiring reads home + the project's own `.graphcode/templates`,
  /// project winning on a filename collision.
  private var onResolveTemplate: (@Sendable (UUID, String?) -> PromptTemplate?)?
  /// Why loops of a backend ask before everything although nobody chose that. Only a host has
  /// a reason (`HostSettingsFile`).
  private let onReadStrictReason: (@Sendable (CLISessionBackendKind) -> String?)?
  /// Whether some client may hold a reason that no longer counts.
  private var hasSentStrictReasons = false

  /// Re-reads a following loop's template at a run boundary and returns the node to
  /// launch with — the design's "they re-read it and pick up edits on the next run",
  /// with the node's own fields as the fallback snapshot.
  ///
  /// Three refusals keep a resolve from mangling a loop:
  /// - The template's file is gone → the node keeps its snapshot and `missing` flips
  ///   on (once — the card warns, nothing fails).
  /// - The body still carries `{tokens}` nobody filled → the snapshot stands; a brief
  ///   with a hole in it is not a brief.
  /// - The template has since committed to a different shape → the snapshot stands;
  ///   a loop cannot change what it is underneath a running session.
  ///
  /// The refreshed node is written back to wherever it lives (top level or a
  /// composite's sub-graph) so the change survives a restart. Commands broadcast
  /// through `handle`; the two session sweeps are not commands and have to say so
  /// themselves — see `broadcastIfTemplatesRefreshed`.
  func resolvedForLaunch(_ node: LoopNode) -> LoopNode {
    guard let follow = node.templateFollow, let resolve = onResolveTemplate else { return node }
    guard let template = resolve(follow.id, graph.project.path) else {
      if !follow.missing, var stored = stored(node.id) {
        stored.templateFollow?.missing = true
        store(stored)
        templatesRefreshed = true
      }
      return node
    }
    guard var refreshed = refreshedCopy(of: node, from: template) else { return node }
    refreshed.templateFollow?.missing = false
    // Only a resolve that actually changed something is a write. The sweeps run on a
    // timer, so storing an identical node would persist the graph every tick for
    // bytes nobody's edited.
    if refreshed != node {
      store(refreshed)
      templatesRefreshed = true
    }
    return refreshed
  }

  /// Set by a resolve that changed a node, drained by the session sweeps. Without it
  /// a `missing` template — the one thing the design puts on the card — would sit in
  /// the daemon's memory and never reach a client, because nothing else in those
  /// sweeps broadcasts.
  private var templatesRefreshed = false

  private func broadcastIfTemplatesRefreshed() async {
    guard templatesRefreshed else { return }
    templatesRefreshed = false
    await broadcast()
  }

  /// For a host, whose settings have just arrived.
  func recheckStrictReasons() async {
    let reasons = strictReasons()
    guard hasSentStrictReasons || reasons != nil else { return }
    hasSentStrictReasons = false
    _ = await savePosts()
    revision += 1
    let event = DaemonEvent.graphChanged(snapshotToSend())
    _ = await notifyClients(event, envelopes: onGraphEvent?(event) ?? [:])
  }

  private func snapshotToSend() -> LoopGraph {
    var snapshot = graph.wireSnapshot(revision: revision)
    snapshot.strictReasons = strictReasons()
    if snapshot.strictReasons != nil { hasSentStrictReasons = true }
    return snapshot
  }

  private func strictReasons() -> [String: String]? {
    guard let onReadStrictReason else { return nil }
    var reasons: [String: String] = [:]
    for backend in Set(graph.nodesAtAnyDepth.map(\.backend)) {
      reasons[backend.rawValue] = onReadStrictReason(backend)
    }
    return reasons.isEmpty ? nil : reasons
  }

  /// For a host, whose templates can arrive after the loop that follows them.
  func recheckMissingTemplates() async {
    for node in graph.nodesAtAnyDepth {
      guard let follow = node.templateFollow, follow.missing,
        onResolveTemplate?(follow.id, graph.project.path) != nil, var found = stored(node.id)
      else { continue }
      found.templateFollow?.missing = false
      store(found)
      templatesRefreshed = true
    }
    await broadcastIfTemplatesRefreshed()
  }

  /// The node a template's current contents would launch — or the unchanged node
  /// when the resolve declines (refusals above). The recomposition preserves what
  /// the old prompt already knew: the cadence, unless the template now carries one
  /// of its own, and any trailing "Stop after …" the old brief promised.
  private func refreshedCopy(of node: LoopNode, from template: PromptTemplate) -> LoopNode? {
    let body = template.body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty, PromptTemplate.tokens(in: body).isEmpty else { return nil }
    if let shape = template.shape, shape != node.loopType { return nil }
    var refreshed = node
    if node.heartbeatIntervalSeconds != nil {
      // The daemon holds the timer, so the prompt is the bare task — recomposing a
      // /loop here would double-drive the loop.
      refreshed.triggerPrompt = body
      return refreshed
    }
    guard let old = node.triggerPrompt else {
      refreshed.triggerPrompt = body
      return refreshed
    }
    guard let recurrence = SessionPrompt.recurrence(of: old) else {
      refreshed.triggerPrompt = body
      return refreshed
    }
    let cadence =
      template.settings?.cadence.map { $0.trimmingCharacters(in: .whitespaces) }
      .flatMap { $0.isEmpty ? nil : $0 } ?? recurrence.interval
    var prompt = "/loop \(cadence) \(body)"
    if let stop = Self.stopAfterClause(of: old) { prompt += " Stop after \(stop)." }
    refreshed.triggerPrompt = prompt
    return refreshed
  }

  /// The "Stop after …" tail of a composed prompt, without its punctuation — so a
  /// refresh can carry the same promise forward rather than silently dropping it.
  /// Searched backwards: the clause the form appends is the last one, and a brief is
  /// perfectly entitled to use the words "stop after" in its own sentence.
  static func stopAfterClause(of prompt: String) -> String? {
    guard let range = prompt.range(of: "Stop after ", options: .backwards) else { return nil }
    let tail =
      prompt[range.upperBound...]
      .trimmingCharacters(in: CharacterSet(charactersIn: ". \n"))
    return tail.isEmpty ? nil : tail
  }

  /// A composite that follows its template re-reads the **graph** the template
  /// carries before a pilot — the pilot is the composite's next run. The template is
  /// the source of truth a following composite has chosen, and `Detach` is how a
  /// local re-arrangement opts out.
  ///
  /// Replacing the sub-graph is destructive in a way the rest of a follow is not:
  /// node ids are `zmx` session names, so re-identified children mean the previous
  /// pass's sessions are still running with nothing in the graph pointing at them,
  /// and their memory logs are stranded under ids no card can reach. So two rules:
  /// **nothing happens unless the template's graph actually differs from what is
  /// here** (compared on what a human authored, not on ids or run state), and when it
  /// does differ the outgoing children are torn down the way `removeSingleNode` tears
  /// down a deleted composite's workers.
  private func resolveCompositeFollow(_ nodeID: UUID) {
    guard let node = graph.nodes[id: nodeID], node.loopType == .composite,
      let follow = node.templateFollow, let resolve = onResolveTemplate,
      let template = resolve(follow.id, graph.project.path)
    else { return }
    // The template was found, so the follow is intact whatever it carries. A
    // composite template with no children is a template someone hasn't finished, not
    // a missing file — `missing` means the file is gone, and saying it here would put
    // the wrong warning on the card.
    graph.nodes[id: nodeID]?.templateFollow?.missing = false
    guard let carried = template.settings?.carriedGraph, !carried.nodes.isEmpty else { return }
    let current = node.subGraph
    guard Self.authoredShape(of: carried) != current.map(Self.authoredShape(of:)) else { return }
    for worker in current?.nodesAtAnyDepth ?? [] {
      terminateSession(worker)
      onRemoveMemory?(worker.id)
    }
    graph.nodes[id: nodeID]?.subGraph = carried.reIdentified()
  }

  /// A sub-graph reduced to what a person wrote — titles, types, briefs, agents and
  /// the edges between them, positionally. Ids, run state, usage and presence are all
  /// left out, because two copies of the same template's graph differ in every one of
  /// them and are still the same orchestration.
  static func authoredShape(of graph: LoopGraph) -> String {
    var position: [UUID: Int] = [:]
    for (index, node) in graph.nodes.enumerated() { position[node.id] = index }
    let nodes = graph.nodes.map { node in
      [
        node.title, String(describing: node.loopType), node.triggerPrompt ?? "",
        node.firstInstruction ?? "", node.goal?.summary ?? "", node.goal?.predicate ?? "",
        node.goal?.metricCommand ?? "", String(describing: node.backend),
        String(node.pausesBeforeWritesOnly),
      ].joined(separator: "\u{1}")
    }
    let edges =
      graph.edges
      .map { edge in
        "\(position[edge.from].map(String.init) ?? "?")>"
          + "\(position[edge.to].map(String.init) ?? "?"):\(String(describing: edge.kind))"
      }
      .sorted()
    return (nodes + ["--"] + edges).joined(separator: "\u{2}")
  }

  /// `GraphCommand.detachTemplate`: the follow is dropped and the node's own brief
  /// — which is already exactly what it has been running — becomes the whole truth.
  private func detachTemplate(_ nodeID: UUID) {
    guard var node = graph.nodes[id: nodeID], node.templateFollow != nil else { return }
    node.templateFollow = nil
    graph.nodes[id: nodeID] = node
    recordMemory(nodeID, "detached from its template — the current brief is now its own")
  }

  /// Where a node with this id actually lives — top level, or inside a composite's
  /// sub-graph. `nil` when it has been deleted under the resolve.
  private func stored(_ nodeID: UUID) -> LoopNode? {
    if graph.nodes[id: nodeID] != nil { return graph.nodes[id: nodeID] }
    for composite in graph.nodes {
      if let child = composite.subGraph?.nodes[id: nodeID] { return child }
    }
    return nil
  }

  /// The write-back half of `stored(_:)` — same search, assignment instead.
  private func store(_ node: LoopNode) {
    if graph.nodes[id: node.id] != nil {
      graph.nodes[id: node.id] = node
    } else {
      for composite in graph.nodes
      where composite.subGraph?.nodes[id: node.id] != nil {
        graph.nodes[id: composite.id]?.subGraph?.nodes[id: node.id] = node
      }
    }
  }

  // MARK: - Connections

  public func addConnection(
    id: UUID,
    connection: any DaemonConnection,
    mode: DaemonProtocolMode = .v1,
    clientID: UUID? = nil,
    subscription: DaemonWireSubscription? = nil,
    replayStore: DaemonReplayStore = DaemonReplayStore()
  ) async {
    let channel = DaemonConnectionChannel(
      connection: connection, mode: mode, clientID: clientID,
      subscription: subscription, replayStore: replayStore)
    await addConnection(id: id, channel: channel)
  }

  @discardableResult
  public func addConnection(
    id: UUID,
    channel: DaemonConnectionChannel,
    capabilities: Set<String> = []
  ) async -> LoopGraph {
    transferAuthorizations.removeValue(forKey: id)
    connections[id] = channel
    connectionCapabilities[id] = capabilities
    await channel.join(projectPath: graph.project.path)
    let snapshot = snapshotToSend()
    let event = DaemonEvent.graphChanged(snapshot)
    do {
      try await channel.sendConnectionSnapshot(event)
    } catch {
      evictConnection(id)
    }
    return snapshot
  }

  #if canImport(Darwin) || canImport(Glibc)
    /// Compatibility seam for the existing macOS tests and callers. Ownership inside
    /// the store is still a `DaemonConnectionChannel`; the descriptor is wrapped at the
    /// transport boundary and never retained as an integer here.
    public func addConnection(id: UUID, fileDescriptor: Int32) async {
      let connection: any DaemonConnection =
        RemoteDaemons.isServing
        ? BufferedUnixSocketConnection(
          id: id, fileDescriptor: fileDescriptor, closesDescriptorOnClose: true)
        : UnixSocketConnection(
          id: id, fileDescriptor: fileDescriptor, bufferedWrites: true)
      await addConnection(id: id, connection: connection)
    }
  #endif

  @discardableResult
  public func removeConnection(_ id: UUID, leaveReplay: Bool = false) async -> LoopGraph? {
    transferAuthorizations.removeValue(forKey: id)
    guard let channel = connections.removeValue(forKey: id) else { return graph }
    connectionCapabilities.removeValue(forKey: id)
    let snapshot = graph
    if leaveReplay {
      await channel.leave(projectPath: graph.project.path)
    }
    return snapshot
  }

  /// An announcement that arrived after the connection joined — see
  /// `ProjectRegistry`'s handling of `.announce`.
  public func setCapabilities(_ capabilities: Set<String>, for id: UUID) {
    guard connections[id] != nil else { return }
    connectionCapabilities[id] = capabilities
  }

  func activateProjectTransfer(using lease: ProjectTransferLease) -> Bool {
    guard subGraphDepth == 0, case .project(let project) = graph.scope,
      RemoteProjectLocation.parse(projectPath: project.path) == nil
    else { return false }
    return lease.withActive {
      guard projectTransferLease !== lease else { return }
      projectTransferLease = lease
      transferAuthorizations.removeAll()
    }
  }

  func invalidateProjectTransfer() {
    projectTransferLease?.invalidate()
    projectTransferLease = nil
    transferAuthorizations.removeAll()
  }

  /// The current graph as a v2 connection that has joined this store would be sent it,
  /// with no side effect: no join, no authorization, no revision bump, no broadcast.
  public func readSnapshot(
    connectionID: UUID, channel expectedChannel: DaemonConnectionChannel
  ) -> GraphStoreCommandResult {
    guard subGraphDepth == 0, let channel = connections[connectionID],
      channel === expectedChannel, case .v2 = channel.mode
    else {
      return .rejected(message: "The project is not joined by this v2 connection.", graph: graph)
    }
    let snapshot = snapshotToSend()
    guard Self.v2GraphChangeFits(snapshot, limit: FramedMessageIO.v2MaxPayloadBytes) else {
      return .rejected(message: "Project snapshot exceeds the v2 payload limit.", graph: graph)
    }
    return .applied(graph: snapshot)
  }

  public func snapshotForProjectTransfer(
    connectionID: UUID, token: UUID, channel expectedChannel: DaemonConnectionChannel? = nil
  ) -> GraphStoreCommandResult {
    let refusal = GraphStoreCommandResult.rejected(
      message: "Project transfer requires a live joined v2 root.", graph: graph)
    guard subGraphDepth == 0, let lease = projectTransferLease,
      let channel = connections[connectionID], case .v2 = channel.mode,
      expectedChannel == nil || expectedChannel === channel
    else { return refusal }
    let snapshot = snapshotToSend()
    guard Self.v2GraphChangeFits(snapshot, limit: FramedMessageIO.v2MaxPayloadBytes) else {
      return .rejected(message: "Project snapshot exceeds the v2 payload limit.", graph: graph)
    }
    var authorized = false
    _ = lease.withActive {
      transferAuthorizations[connectionID] = TransferAuthorization(
        token: token, graphID: graph.id, channel: channel, lease: lease)
      authorized = true
    }
    return authorized ? .applied(graph: snapshot) : refusal
  }

  public func validateProjectTransfer(
    expectedGraphID: UUID, snapshotToken: UUID, connectionID: UUID,
    channel: DaemonConnectionChannel? = nil
  ) -> GraphStoreCommandResult {
    let checked = CheckedImport(
      graphID: expectedGraphID, token: snapshotToken, connectionID: connectionID,
      channel: channel)
    guard hasTransferAuthorization(checked) else {
      return .rejected(message: "Project transfer snapshot is no longer current.", graph: graph)
    }
    let snapshot = snapshotToSend()
    guard Self.v2GraphChangeFits(snapshot, limit: FramedMessageIO.v2MaxPayloadBytes) else {
      return .rejected(message: "Project validation exceeds the v2 payload limit.", graph: graph)
    }
    guard projectTransferLease?.withActive({}) == true else {
      return .rejected(message: "Project transfer snapshot is no longer current.", graph: graph)
    }
    return .applied(graph: snapshot)
  }

  public func importProjectChecked(
    _ request: GraphImportRequest, expectedGraphID: UUID, snapshotToken: UUID,
    connectionID: UUID, channel: DaemonConnectionChannel? = nil
  ) async -> GraphStoreCommandResult {
    let wireRequest = DaemonWireEnvelope.request(
      id: UUID(),
      command: .importProjectChecked(
        path: graph.project.path, expectedGraphID: expectedGraphID,
        snapshotToken: snapshotToken, request: request))
    do {
      guard try JSONEncoder().encode(wireRequest).count <= FramedMessageIO.v2MaxPayloadBytes
      else {
        return .rejected(
          message: "Project import request exceeds the v2 payload limit.", graph: graph)
      }
    } catch {
      return .rejected(
        message: "Project import request could not be encoded: \(error)", graph: graph)
    }
    return await enqueueCommand(
      .importNodes(request), from: connectionID, serializeCommands: true,
      broadcastErrors: false, v2PayloadLimit: FramedMessageIO.v2MaxPayloadBytes,
      checkedImport: CheckedImport(
        graphID: expectedGraphID, token: snapshotToken, connectionID: connectionID,
        channel: channel))
  }

  private func hasTransferAuthorization(_ checked: CheckedImport) -> Bool {
    guard subGraphDepth == 0, let lease = projectTransferLease, lease.isActive,
      graph.id == checked.graphID,
      let channel = connections[checked.connectionID], case .v2 = channel.mode,
      checked.channel == nil || checked.channel === channel,
      let authorization = transferAuthorizations[checked.connectionID],
      authorization.token == checked.token, authorization.graphID == graph.id,
      authorization.channel === channel, authorization.lease === lease
    else { return false }
    return true
  }

  // MARK: - Commands

  public func handle(
    _ command: GraphCommand,
    from connectionID: UUID? = nil,
    serializeCommands: Bool = true,
    broadcastErrors: Bool = true,
    v2PayloadLimit: Int? = nil
  ) async -> GraphStoreCommandResult {
    await handle(
      command, from: connectionID, serializeCommands: serializeCommands,
      broadcastErrors: broadcastErrors, v2PayloadLimit: v2PayloadLimit, reply: nil)
  }

  /// `reply` hears of a refusal, and of a message that is accepted, before what is waiting is
  /// typed. The caller gives it the rest.
  func handle(
    _ command: GraphCommand, from connectionID: UUID?, serializeCommands: Bool = true,
    broadcastErrors: Bool = true, v2PayloadLimit: Int? = nil, reply: ReplySlip?
  ) async -> GraphStoreCommandResult {
    await enqueueCommand(
      command, from: connectionID, serializeCommands: serializeCommands,
      broadcastErrors: broadcastErrors, v2PayloadLimit: v2PayloadLimit, reply: reply)
  }

  private func enqueueCommand(
    _ command: GraphCommand, from connectionID: UUID?,
    serializeCommands: Bool, broadcastErrors: Bool, v2PayloadLimit: Int?,
    checkedImport: CheckedImport? = nil, reply: ReplySlip? = nil
  ) async -> GraphStoreCommandResult {
    // A loop inside a composite addresses itself by its own id; route it through the
    // composite that owns it before previewing or applying the command.
    let command = routeIntoSubGraph(command) ?? command
    guard !isRetired else {
      return .rejected(message: "The project is changing its owner. Try again.", graph: graph)
    }
    let id = work.begin("a command")
    defer { work.end(id) }
    let serializes =
      v2PayloadLimit != nil
      || (serializeCommands && !Self.allowsDrainRecoveryWhileHandling(command))
    guard serializes else {
      return await applyCommand(
        command, from: connectionID, broadcastErrors: broadcastErrors, reply: reply)
    }
    let previous = commandTail
    let commandID = nextCommandID
    nextCommandID = nextCommandID == UInt64.max ? 0 : nextCommandID + 1
    let operation = Task { [weak self] in
      _ = await previous?.value
      guard let self else {
        return GraphStoreCommandResult.rejected(
          message: "graph store is unavailable",
          graph: LoopGraph(project: ProjectRef(path: "", name: "Untitled")))
      }
      if let v2PayloadLimit {
        let preview = await self.preview(command, broadcastErrors: broadcastErrors)
        if case .applied(let projectedGraph) = preview,
          !Self.v2GraphChangeFits(projectedGraph, limit: v2PayloadLimit)
        {
          return .rejected(
            message: "resulting graph response exceeds the v2 payload limit",
            graph: await self.graph)
        }
      }
      return await self.applyCommand(
        command, from: connectionID, broadcastErrors: broadcastErrors,
        checkedImport: checkedImport, reply: reply)
    }
    commandTail = operation
    commandTailID = commandID
    let result = await operation.value
    if commandTailID == commandID {
      commandTail = nil
      commandTailID = nil
    }
    return result
  }

  /// The project is about to be deleted. A drain still typing must not save its mail after
  /// that, or it would put the graph file back.
  func finishQueuedCommands() async {
    _ = await commandTail?.value
    isClosed = true
    pendingFollowUps = []
    savedSends = []
    syncFollowUpPoller()
  }

  // MARK: - Settling

  /// Runs `body` in a task of its own that `settle` waits for.
  private func track(_ name: String, _ body: @escaping @Sendable () async -> Void) {
    let id = work.begin(name)
    Task { [work] in
      await body()
      work.end(id)
    }
  }

  /// Everything a timer or a poll starts comes through here, so that nothing does once the
  /// store settles, however late it wakes.
  @discardableResult
  private func tick(_ name: String, _ body: () async -> Void) async -> Bool {
    guard let id = work.beginUnlessClosed(name) else { return false }
    await body()
    work.end(id)
    return true
  }

  /// A timer that fires once keeps trying: a store that failed to settle still owes its work.
  private func once(
    after delay: Duration, _ name: String,
    _ body: @escaping @Sendable (isolated GraphStore) async -> Void
  ) -> Task<Void, Never> {
    Task { [weak self] in
      try? await Task.sleep(for: delay)
      while !Task.isCancelled {
        guard let self, await !self.tick(name, { await body(self) }), await !self.isRetired
        else { return }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  /// Ends what is under way, saves the graph with its queued mail durably, and leaves this
  /// store unable to change or start anything. When that takes longer than `limit` it throws
  /// what was still running, and the store goes on as before.
  ///
  /// The caller has stopped sending commands.
  func settle(within limit: Duration) async throws {
    let deadline = ContinuousClock.now + limit
    work.close()
    var isDone = false
    defer {
      if !isDone {
        isRetired = false
        work.reopen()
        syncFollowUpPoller()
      }
    }
    while !unsettled.isEmpty {
      guard ContinuousClock.now < deadline else {
        throw HandoverFailure.refused(
          "the project did not come to rest: \(unsettled.joined(separator: ", ")) still running")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    // No wait since the last look.
    isRetired = true
    let final = graph.carrying(queuedMail)
    if let onSaveDurably {
      let attempt = DeliveryAttempt()
      onSaveDurably(final) { saved in Task { await attempt.complete(saved) } }
      let left = max(ContinuousClock.now.duration(to: deadline), .seconds(1))
      guard await withDeadline(left, { await attempt.wait() }) == true else {
        throw HandoverFailure.refused("the project could not be saved to disk")
      }
    } else {
      onGraphChanged?(final)
    }
    isDone = true
  }

  /// The daemon was told to end, as at every update. What is being typed may arrive, nothing
  /// else is begun, and all that was accepted is saved for the next daemon.
  func prepareToEnd(within limit: Duration) async {
    guard !isRetired, ending == nil else { return }
    let deadline = ContinuousClock.now + limit
    ending = .typesNoMore
    work.close()
    while !(sessionTyping.isEmpty && drainOwner == nil && beingTyped.isEmpty),
      ContinuousClock.now < deadline
    {
      try? await Task.sleep(for: .milliseconds(10))
    }
    ending = .isSaved
    for (nodeID, text) in beingTyped { noteCutOff(text, to: nodeID) }
    let rest = acceptedSends.map(\.send) + acceptedForFinished
    acceptedSends = []
    acceptedForFinished = []
    await saveForNextStart(rest)
  }

  /// Typing it again could say it twice, so the loop reads it in its memory instead.
  private func noteCutOff(_ text: String, to nodeID: UUID) {
    if let followUp = drainInFlight, followUp.nodeID == nodeID, followUp.text == text {
      drainInFlight = nil
      return keepMaybeTyped(followUp)
    }
    let isIt: (SavedMail.Send) -> Bool = { $0.nodeID == nodeID && $0.text == text }
    if let index = acceptedSends.firstIndex(where: { isIt($0.send) }) {
      acceptedSends.remove(at: index)
    } else if let index = acceptedForFinished.firstIndex(where: isIt) {
      acceptedForFinished.remove(at: index)
    } else if let send = savedSends.first(where: isIt) {
      forgetHeld(send)
    } else {
      return
    }
    recordMemory(nodeID, "\(Self.mayBeThereTwice): \(text)")
  }

  private func saveForNextStart(_ sends: [SavedMail.Send]) async {
    for send in sends where !savedSends.contains(where: { $0.id == send.id }) {
      savedSends.append(send)
    }
    if !queuedMail.isEmpty { hasHeldMail = true }
    await secureQueuedMail()
  }

  private var unsettled: [String] {
    work.names + (sessionTyping.isEmpty ? [] : ["a message being typed"])
      + (drainOwner == nil ? [] : ["queued messages being delivered"])
      + (onHasSessionWork?() == true ? ["a session being started or ended"] : [])
  }

  private static func allowsDrainRecoveryWhileHandling(_ command: GraphCommand) -> Bool {
    switch command {
    case .messageNode, .broadcastMessage, .memoNode, .mailroomPost, .mailroomInbox,
      .mailroomWatch:
      return true
    default:
      return false
    }
  }

  /// Runs a command against a side-effect-free copy so a v2 request can be rejected
  /// before the real graph, persistence, or broadcast callbacks are touched.
  private func preview(
    _ command: GraphCommand,
    broadcastErrors: Bool
  ) async -> GraphStoreCommandResult {
    let shadow = GraphStore(graph: graph, subGraphDepth: subGraphDepth)
    return await shadow.handle(command, broadcastErrors: broadcastErrors)
  }

  private static func v2GraphChangeFits(_ graph: LoopGraph, limit: Int) -> Bool {
    guard limit >= 0 else { return false }
    let event = DaemonEvent.graphChanged(graph)
    let response = DaemonWireEnvelope.response(id: UUID(), event: event)
    let broadcast = DaemonWireEnvelope.event(sequence: UInt64.max, event: event)
    guard let responseData = try? JSONEncoder().encode(response),
      let broadcastData = try? JSONEncoder().encode(broadcast)
    else {
      return false
    }
    return responseData.count <= limit && broadcastData.count <= limit
  }

  private func applyCommand(
    _ command: GraphCommand,
    from connectionID: UUID? = nil,
    broadcastErrors: Bool = true,
    checkedImport: CheckedImport? = nil,
    reply: ReplySlip? = nil
  ) async -> GraphStoreCommandResult {
    let refusals = CommandRefusals(reply: reply)
    let result = await CommandRefusals.$current.withValue(refusals) {
      await carryOut(
        command, from: connectionID, broadcastErrors: broadcastErrors,
        checkedImport: checkedImport)
    }
    guard case .applied(let graph) = result else { return result }
    if let refusal = refusals.close() { return .rejected(message: refusal, graph: graph) }
    if let note = refusals.note { await reply?.give(.accepted(waitsForHost: nil, note: note)) }
    return result
  }

  private func carryOut(
    _ command: GraphCommand,
    from connectionID: UUID?,
    broadcastErrors: Bool,
    checkedImport: CheckedImport?
  ) async -> GraphStoreCommandResult {
    switch command {
    case .createNode(var draft):
      // A child inherits its creator's backend unless one was named: a Copilot loop
      // fanning work out must produce Copilot loops, not whatever the CLI's default
      // happened to be. Resolved here rather than in any client — the CLI can't see the
      // graph to look its parent up, and a rule only one client enforces isn't a rule.
      // Resolved *before* validation, so the pairing check judges the backend the node
      // will actually run on.
      if draft.backend == nil, let creator = draft.createdBy {
        draft.backend = graph.nodes[id: creator]?.backend
      }
      // Still nothing means nothing to inherit from: a human's shell has no creating
      // loop, and a session fanning out into *another* project names a creator this
      // graph has never heard of (`linkToCreator` drops that same id for the same
      // reason). Both used to land on Claude Code no matter what Settings → Sessions
      // said, which is how a human running Copilot got Copilot loops everywhere except
      // the ones their loops created.
      if draft.backend == nil { draft.backend = onDefaultBackend?() }
      if let refusal = refusalOfMoreLoops(byLoop: draft.createdBy != nil) {
        return await reject(refusal, broadcastErrors: broadcastErrors)
      }
      if draft.loopType == .composite && subGraphDepth >= Self.maxSubGraphDepth {
        return await reject(
          "composites are nested \(subGraphDepth) deep (limit \(Self.maxSubGraphDepth))",
          broadcastErrors: broadcastErrors)
      }
      if let refusal = NodAvailability.refusal(of: draft, forProjectAt: effectPath) {
        return await reject(
          "node creation refused: \(refusal.sentence)", broadcastErrors: broadcastErrors)
      }
      guard draft.isValid else {
        return await reject(
          "node creation refused: draft is invalid",
          broadcastErrors: broadcastErrors)
      }
      // The experiment's gate: a heartbeat loop created while the toggle is off would
      // sit silent looking broken, and refusal-with-a-pointer is the export precedent.
      if let interval = draft.heartbeatIntervalSeconds, interval > 0,
        !draft.effectiveBackend.capabilities.supportsDaemonRecurrence,
        onHeartbeatEnabled?() != true
      {
        return await reject(
          "heartbeat loops need the Daemon heartbeat experiment enabled in Settings "
            + GraphcodeSettingsStore.place(of: "daemonHeartbeatEnabled"),
          broadcastErrors: broadcastErrors)
      }

      var node = draft.makeNode()
      // A goal loop is born `.running`, which is right on a project canvas and a lie in a
      // sub-graph: nothing here has a session until the composite is piloted. Unfixed,
      // the first goal loop added rolled its composite up to RUNNING while `pilotState`
      // still read "Not piloted" and not one process existed — the card claimed the
      // routine was working, which is the exact opposite of what the pilot gate promises.
      if subGraphDepth > 0 { node.state = .idle }
      let holdsInitialLaunch =
        subGraphDepth == 0 && SessionNaming.isRampedOn && node.backend == .claudeCode
        && draft.awaitsSuggestedTitle && node.title == NodeDraft.untitledFallback
      if holdsInitialLaunch {
        node.awaitingTitleUntil = Date().addingTimeInterval(titleLaunchHoldSeconds)
      } else if node.backend == .claudeCode,
        let label = SessionNaming.label(forTitle: node.title)
      {
        onSyncSessionTitle?(node.id, label)
        if node.runsUnattended {
          node.sessionTitle = label
          onRecordAppliedSessionTitle?(node.id, label)
        }
      }
      // The draft's id is client-chosen now (see `NodeDraft.id`), so a re-sent command
      // must not become a second node — or a crash: `IdentifiedArray.append` traps on a
      // duplicate id, and this protocol is reachable from any client.
      guard graph.nodes[id: node.id] == nil else {
        return await reject(
          "node creation refused: a node with that id already exists",
          broadcastErrors: broadcastErrors)
      }
      graph.nodes.append(node)
      announceCreated(node)
      linkToCreator(of: node, declaredBy: draft)
      // A child is handed the report-back route at birth, verbatim. The briefing
      // describes `node send` in general terms, but a backend that only skims it
      // (Copilot reads the briefing as a pointed-at file, not a system prompt) was
      // observed inventing routes through its *own* platform's features when the time
      // came to report results. The exact command, with the real parent id, sits in
      // the child's memory before its session launches — so the wake digest opens
      // with it and there is nothing left to guess.
      if let creator = draft.createdBy, let parent = graph.nodes[id: creator] {
        recordMemory(
          node.id,
          "created by \(parent.title) — report results to it with: "
            + "graphcode node send \(effectPath) \(creator.uuidString) <message>"
            + (node.loopType == .goalBased
              ? "; once your goal is met, also run: graphcode node done "
                + "\(effectPath) \(node.id.uuidString) <result>"
              : ""))
      }
      if holdsInitialLaunch {
        armTitleLaunchHold(for: node.id, duration: titleLaunchHoldDuration)
      } else {
        launchCreatedNode(node, atOnce: draft.startsAtOnce == true)
      }

    case .createEdge(let from, let to, let spec):
      guard from != to else {
        return await reject(
          "edge creation refused: a loop cannot connect to itself",
          broadcastErrors: broadcastErrors)
      }
      // Refused out loud rather than dropped: routing has already sent pairs that
      // share a sub-graph down into it, so an endpoint missing from this graph's own
      // nodes is either a loop inside a composite — and no edge may span two graphs,
      // not even a sub-graph and its parent — or a loop that exists nowhere. Either
      // way the caller is waiting for an answer, and silence reads as a timeout, not
      // a refusal. (A duplicate of the same kind still collapses quietly, as before.)
      guard graph.nodes[id: from] != nil, graph.nodes[id: to] != nil else {
        let missing = graph.nodes[id: from] == nil ? from : to
        return await reject(
          graph.containsAtAnyDepth(missing)
            ? "edge refused: an edge may not span two graphs — \(missing) lives inside "
              + "a composite, so both of its endpoints must share that sub-graph"
            : "edge refused: no loop \(missing) in this graph",
          broadcastErrors: broadcastErrors)
      }
      // Duplicates are scoped per kind, not per pair: a `.handoff` and a `.message`
      // between the same two loops are different relationships (one sequences them,
      // one lets them talk mid-flight), so both are allowed to exist at once. Two
      // edges of the *same* kind between the same pair still collapse to one.
      guard !graph.edges.contains(where: { $0.from == from && $0.to == to && $0.kind == spec.kind })
      else {
        return await reject(
          "edge creation refused: duplicate \(spec.kind) edge",
          broadcastErrors: broadcastErrors)
      }
      // A guard that bounds nothing would turn a cycle into an unattended infinite loop
      // spending tokens forever. Refused outright rather than silently dropped, so the
      // edge doesn't quietly become a one-shot when the human asked for a loop.
      if let cycleGuard = spec.cycleGuard, !cycleGuard.isBounded {
        return await reject(
          "edge creation refused: cycle guards must be bounded",
          broadcastErrors: broadcastErrors)
      }
      graph.edges.append(LoopEdge(from: from, to: to, spec: spec))
      unblockIfStillIdle(to)

    case .updateEdge(let id, let from, let to, let expectedSpec, let spec):
      if let error = Self.updateEdge(
        in: &graph, id: id, from: from, to: to, expectedSpec: expectedSpec, spec: spec)
      {
        return await reject(error, broadcastErrors: broadcastErrors)
      }
      unblockIfStillIdle(to)

    case .retargetEdge(let id, let expectedFrom, let newFrom):
      if let refusal = graph.rewireEdge(id, expectedFrom: expectedFrom, newFrom: newFrom) {
        return await reject(refusal.message, broadcastErrors: broadcastErrors)
      }

    case .nodeCheckApproved(let nodeID):
      if await sessionPermitsResolution(nodeID, succeeded: true) {
        resolveNode(
          nodeID, succeeded: true, basis: .sessionExited, reason: "its pane's process finished")
      }

    case .nodeCheckRejected(let nodeID):
      if await sessionPermitsResolution(nodeID, succeeded: false) {
        resolveNode(
          nodeID, succeeded: false, basis: .sessionExited,
          reason: "its pane closed with the process still running")
      }

    case .messageNode(let nodeID, let text, let from, let followUp):
      await deliverAdHocMessage(to: nodeID, text: text, from: from, followUp: followUp ?? false)
    case .broadcastMessage(let text, let from):
      await broadcastMessage(text, from: from)
    case .mailroomPost(let text, let topic, let from):
      await mailroomPost(text: text, topic: topic, from: from)

    case .mailroomInbox:
      let message = legacyInboxRefusal()
      if let connectionID, connections[connectionID] != nil {
        _ = await send(.errorOccurred(message), to: connectionID)
      }
      onAnnounceError?(message)
      return .rejected(message: message, graph: graph)

    case .mailroomWatch(let on, let topic, let from):
      mailroomWatch(on: on, topic: topic, from: from)

    case .renameNode(let nodeID, let title):
      let before = graph.nodes[id: nodeID]?.title
      let wasAwaiting = graph.nodes[id: nodeID]?.awaitingTitleUntil != nil
      renameNode(nodeID, to: title)
      if let node = graph.nodes[id: nodeID] {
        if wasAwaiting {
          if node.backend == .claudeCode, let label = SessionNaming.label(forTitle: node.title) {
            onSyncSessionTitle?(node.id, label)
            if node.runsUnattended {
              graph.nodes[id: node.id]?.sessionTitle = label
              onRecordAppliedSessionTitle?(node.id, label)
            }
          }
          await releaseTitleLaunchHold(for: node.id, broadcastChange: false)
        } else if node.title != before {
          if node.backend == .claudeCode {
            if RemoteProjectLocation.parse(projectPath: effectPath) != nil {
              renameSession(of: node)
            } else if SessionNaming.isRampedOn,
              let label = SessionNaming.label(forTitle: node.title)
            {
              // Capture any in-session `/rename` that landed since the last 15s poll so the
              // next poll sees this sidebar rename as newer rather than reverting it.
              if let current = onReadCurrentSessionTitle?(node, effectPath)
                .flatMap(CLISessionBackendKind.sessionLabel),
                current != node.sessionTitle
              {
                graph.nodes[id: node.id]?.sessionTitle = current
                onRecordAppliedSessionTitle?(node.id, current)
              }
              onSyncSessionTitle?(node.id, label)
            }
          } else {
            renameSession(of: node)
          }
        }
      }

    case .releaseTitleLaunchHold(let nodeID):
      await releaseTitleLaunchHold(for: nodeID, broadcastChange: false)

    case .updateNode(let nodeID, let update):
      updateNode(nodeID, with: update)

    case .promoteNode(let nodeID, let promotion, let promotedBy):
      promoteNode(nodeID, promotion: promotion, promotedBy: promotedBy)

    case .detachTemplate(let nodeID):
      detachTemplate(nodeID)

    case .memoNode(let nodeID, let text, let from):
      memoNode(nodeID, text: text, from: from)
    case .completeNode(let nodeID, let result, let from):
      await completeNode(nodeID, result: result, from: from)

    case .refineNode(let nodeID, let text, let from):
      refineNode(nodeID, text: text, from: from)

    case .rollbackRefinement(let nodeID, let from):
      rollbackRefinement(nodeID, from: from)

    case .deleteNode(let nodeID):
      deleteNode(nodeID)

    case .deleteEdge(let edgeID):
      deleteEdge(edgeID)

    case .stopNode(let nodeID):
      await stopNode(nodeID)

    case .restartNode(let nodeID):
      await restartNode(nodeID, from: connectionID)

    case .restartSessions:
      await restartSessions()

    case .resumeSession(let nodeID):
      await resumeResolvedSession(nodeID)

    case .subGraphCommand(let nodeID, let inner):
      if case .updateEdge(let id, let from, let to, let expectedSpec, let spec) = inner {
        // No suspension between the current child snapshot and its writeback.
        // commandTail also orders this after queued legacy child-store writebacks.
        guard let node = graph.nodes[id: nodeID], node.loopType == .composite,
          var child = node.subGraph
        else {
          return await reject(
            "edge update refused: no direct composite \(nodeID)",
            broadcastErrors: broadcastErrors)
        }
        if let error = Self.updateEdge(
          in: &child, id: id, from: from, to: to, expectedSpec: expectedSpec, spec: spec)
        {
          return await reject(error, broadcastErrors: broadcastErrors)
        }
        if let state = Self.edgeTargetReadiness(to, in: child) {
          child.nodes[id: to]?.state = state
          child.nodes[id: to]?.stallReason = nil
          child.nodes[id: to]?.resolution = nil
        }
        graph.nodes[id: nodeID]?.subGraph = child
        rollUpComposite(nodeID)
      } else if Self.containsEdgeUpdate(inner) {
        return await reject(
          "edge update refused: only the root or one direct composite is supported",
          broadcastErrors: broadcastErrors)
      } else {
        if let error = await runInSubGraph(
          nodeID, inner, broadcastErrors: broadcastErrors)
        {
          return await reject(error, broadcastErrors: broadcastErrors)
        }
      }

    case .pilotComposite(let nodeID):
      await pilotComposite(nodeID)

    case .armComposite(let nodeID):
      armComposite(nodeID)

    case .importNodes(let request):
      if let checkedImport {
        guard request.asChildOf == nil, hasTransferAuthorization(checkedImport) else {
          return .rejected(message: "Project import snapshot is no longer current.", graph: graph)
        }
        let plan: GraphImportPlanner.Plan
        switch prepareImport(request) {
        case .accepted(let accepted): plan = accepted
        case .rejected(let message):
          onAnnounceError?(message)
          return .rejected(message: message, graph: graph)
        }
        var projected = plan.mergedGraph
        for newID in plan.idMapping.values {
          projected.nodes[id: newID]?.lastMailroomRead = nil
        }
        guard
          Self.v2GraphChangeFits(
            projected.wireSnapshot(revision: revision), limit: FramedMessageIO.v2MaxPayloadBytes)
        else {
          return .rejected(message: "Project import exceeds the v2 payload limit.", graph: graph)
        }
        guard let lease = projectTransferLease else {
          return .rejected(message: "Project import snapshot is no longer current.", graph: graph)
        }
        var committed = false
        _ = lease.withActive {
          transferAuthorizations.removeValue(forKey: checkedImport.connectionID)
          graph = projected
          committed = true
        }
        guard committed else {
          return .rejected(message: "Project import snapshot is no longer current.", graph: graph)
        }
        applyImportEffects(request, plan: plan)
      } else {
        importNodes(request)
      }

    case .refreshUsage:
      // The same command polls all three labels: they come off one session, over one
      // channel, and a second command on its own timer would triple the subprocess count
      // for the sake of separating three `zmx get`s.
      await refreshUsage()
      // Presence first: `refreshActivity` only asks the sessions that are working, so
      // asking it against last tick's readings would describe the wrong ones.
      await refreshPresence()
      await refreshActivity()
      await refreshSummary()
      // After the summary, never beside it: a board is drawn *from* the merged summary, so
      // a pass that ended this tick has to be counted before it can be drawn.
      await refreshBoards()
    }

    // Guarded re-fires need an `until` predicate answered first, which means a
    // subprocess — so they're queued during the synchronous pass and settled here,
    // before anyone is told what the graph looks like. Cycle re-entries run before
    // hand-off deliveries because a re-entry *queues* one; nudges last, since an
    // update's memory record must exist before its session is told to go look.
    // A `node send` is acknowledged before the drain, not after it: the drain types any
    // follow-up an idle target can take now, and the CLI's ten-second wait for its
    // verdict is not the place to spend that.
    if RelayApplication.current != nil {
      // Nothing is typed or broadcast until `applyRelayed` has it on the disk.
      markRelayed()
      return .applied(graph: graph)
    }
    if command.isFollowUpMessage, await !secureQueuedMail() {
      announceError(
        "queued, but not saved to disk: a follow-up waiting in \(graph.project.name) may be lost "
          + "if graphcoded restarts before it is delivered")
    }
    // What the drains below run into is no refusal of this command.
    _ = CommandRefusals.current?.close()
    var acknowledged: LoopGraph?
    if case .messageNode = command {
      if await !drainPendingErrors(broadcastErrors: broadcastErrors) {
        await broadcast()
        acknowledged = graph
      }
      await CommandRefusals.current?.giveReply()
    }
    let isShown = await drainAndBroadcast(
      broadcastErrors: broadcastErrors, unlessStillAt: acknowledged)
    if !isShown, let connectionID, CommandRefusals.current?.awaitsItsGraph == true {
      _ = await send(.graphChanged(snapshotToSend()), to: connectionID)
    }
    return .applied(graph: graph)
  }

  // MARK: - Composites

  private static func containsEdgeUpdate(_ command: GraphCommand) -> Bool {
    switch command {
    case .updateEdge: return true
    case .subGraphCommand(_, let inner): return containsEdgeUpdate(inner)
    default: return false
    }
  }

  private static func updateEdge(
    in graph: inout LoopGraph, id: UUID, from: UUID, to: UUID,
    expectedSpec: EdgeSpec, spec: EdgeSpec
  ) -> String? {
    guard let edge = graph.edges[id: id] else {
      return "edge update refused: no edge \(id) in this graph"
    }
    guard edge.from == from, edge.to == to, edge.spec == expectedSpec else {
      return "edge update refused: edge changed while editing"
    }
    guard from != to, graph.nodes[id: from] != nil, graph.nodes[id: to] != nil else {
      return "edge update refused: both distinct endpoints must remain in this graph"
    }
    guard
      !graph.edges.contains(where: {
        $0.id != id && $0.from == from && $0.to == to && $0.kind == spec.kind
      })
    else {
      return "edge update refused: duplicate \(spec.kind) edge"
    }
    if spec.cycleGuard != edge.cycleGuard, let guardValue = spec.cycleGuard,
      !guardValue.isBounded
    {
      return "edge update refused: changed cycle guards must be bounded"
    }
    graph.edges[id: id]?.kind = spec.kind
    graph.edges[id: id]?.condition = spec.condition
    graph.edges[id: id]?.payloadTransform = spec.payloadTransform
    graph.edges[id: id]?.cycleGuard = spec.cycleGuard
    graph.edges[id: id]?.spawnTargetProjectPath = spec.spawnTargetProjectPath
    return nil
  }

  /// Wraps a command whose target loop lives inside a composite's sub-graph, for
  /// dispatch through `runInSubGraph` — `nil` when the command needs no routing.
  ///
  /// Node commands used to resolve their target against this graph's own nodes only,
  /// which locked a composite's children out of the CLI: `node memo`, `node refine`,
  /// `node send`, `node delete`, `edge create` all answered "no loop <id> in this
  /// graph" for a child that plainly existed, and a piloted loop told to memo or
  /// refine itself could never succeed. The owner searched for here is the *top-level*
  /// composite holding the target; `runInSubGraph` and the child store's own routing
  /// descend the rest of the way, one hop each, so nesting costs nothing extra here.
  ///
  /// A command naming a loop that exists nowhere still returns `nil`: the command's
  /// own guard then refuses it with the message a caller expects.
  private func routeIntoSubGraph(_ command: GraphCommand) -> GraphCommand? {
    func subGraphOwner(of target: UUID) -> UUID? {
      guard graph.nodes[id: target] == nil,
        let owner = graph.nodes.first(where: { $0.subGraph?.containsAtAnyDepth(target) == true })
      else { return nil }
      return owner.id
    }
    switch command {
    case .createEdge(let from, let to, _):
      // An edge lives in the graph holding both of its endpoints, so only a pair that
      // shares one sub-graph can be routed there; anything else is refused below, as
      // it always was.
      guard from != to, let ownerID = subGraphOwner(of: from), subGraphOwner(of: to) == ownerID
      else { return nil }
      return .subGraphCommand(nodeID: ownerID, command: command)
    case .nodeCheckApproved(let id), .nodeCheckRejected(let id), .renameNode(let id, _),
      .releaseTitleLaunchHold(let id),
      .updateNode(let id, _), .promoteNode(let id, _, _), .memoNode(let id, _, _),
      .completeNode(let id, _, _),
      .refineNode(let id, _, _), .rollbackRefinement(let id, _), .messageNode(let id, _, _, _),
      .deleteNode(let id), .stopNode(let id), .restartNode(let id), .resumeSession(let id):
      guard let ownerID = subGraphOwner(of: id) else { return nil }
      return .subGraphCommand(nodeID: ownerID, command: command)
    default:
      return nil
    }
  }

  /// Runs a command against a composite node's sub-graph, then rolls the result up.
  ///
  /// The nested graph is orchestrated by a real `GraphStore` — the same type, the same
  /// rules — rather than a cut-down interpreter. docs/05 is explicit that a composite is
  /// "the orchestrator running a graph inside a graph"; a second implementation would be
  /// a second set of bugs about edge firing.
  private func runInSubGraph(
    _ nodeID: UUID,
    _ command: GraphCommand,
    broadcastErrors: Bool
  ) async -> String? {
    guard let node = graph.nodes[id: nodeID] else {
      // The id may name a composite further down — a composite inside a composite is the
      // shape docs/01 describes, and its contents are not in *this* graph's nodes. Ids
      // are unique across the whole tree, so a caller has no reason to know how deep its
      // target sits; wrap the command for the branch that holds it and let the child
      // store repeat the search. Without this, `node create --into <nested-composite>`
      // went nowhere at all.
      if let owner = graph.nodes.first(where: { $0.subGraph?.containsAtAnyDepth(nodeID) == true }) {
        return await runInSubGraph(
          owner.id,
          .subGraphCommand(nodeID: nodeID, command: command),
          broadcastErrors: broadcastErrors)
      }
      return "no loop \(nodeID) in this graph"
    }
    // Said out loud rather than returned silently: this is reachable from `node create
    // --into`, and a command that exits 0 having quietly done nothing is the one answer
    // worse than refusing.
    guard node.loopType == .composite, let subGraph = node.subGraph else {
      return "\(node.title) is not a composite, so it has no sub-graph to run in"
    }

    // Built fresh per command rather than cached: the sub-graph lives on the parent
    // node, which is the persisted source of truth, so a long-lived child store would
    // just be a copy that can drift from it.
    let effects = SubGraphEffects()
    let child = GraphStore(
      graph: subGraph,
      // Deliberately *not* forwarded. A loop inside a composite is a template with no
      // `zmx` session until the composite is piloted (`ProjectCanvasSubGraphs`), and
      // `createNode` starts a session for every unattended loop it makes — so forwarding
      // this would have adding a loop inside launch it on the spot, which is precisely
      // the un-piloted, un-armed running that `PilotState` exists to prevent. Piloting
      // starts them, and `pilotComposite` does that from here rather than through this
      // store. Stopping is still forwarded below: those sessions are real once piloted.
      onEnsureSession: nil,
      onTerminateSession: onTerminateSession,
      onRestartSession: onRestartSession,
      onEvaluatePredicate: onEvaluatePredicate,
      onCheckPredicate: onCheckPredicate,
      onDeliverMessage: onDeliverMessage,
      onDeliverHeartbeat: onDeliverHeartbeat,
      onAwaitRenameWindow: onAwaitRenameWindow,
      onCaptureScript: onCaptureScript,
      onReadSessionTitle: onReadSessionTitle,
      onReadCurrentSessionTitle: onReadCurrentSessionTitle,
      onAppendMemory: onAppendMemory,
      onRemoveMemory: onRemoveMemory,
      onSyncSessionTitle: onSyncSessionTitle,
      onReadAppliedSessionTitle: onReadAppliedSessionTitle,
      onRecordAppliedSessionTitle: onRecordAppliedSessionTitle,
      onRemoveSessionTitle: onRemoveSessionTitle,
      onRefinePlaybook: onRefinePlaybook,
      onRollbackPlaybook: onRollbackPlaybook,
      onAnnounceError: effects.errors.append,
      onLoopsCreated: onLoopsCreated,
      // The board's gate forwards like any other side effect: a loop inside a piloted
      // composite is a real loop whose session got the standard briefing — teaching
      // verbs the child store would refuse is exactly the incoherence the gate exists
      // to prevent, and worker communication should mirror to the sub-graph's board
      // the way any other loop's does. nil still means off (the ramp's default),
      // which is why forwarding, not a nil-means-on reading, is the fix.
      onMailroomEnabled: onMailroomEnabled,
      goalCache: goalCache,
      work: work,
      recurrence: effects.recurrence,
      followUps: effects.followUps,
      surroundings: surroundings ?? graph,
      remoteProjectPath: remoteProjectPathForSubGraphs,
      subGraphDepth: subGraphDepth + 1)
    // A loop added inside a composite with no backend named runs on the composite's —
    // a Copilot composite must produce Copilot workers, the same rule `createNode`
    // applies to a loop fanning out from inside its own session. A creator the tree
    // can find still wins, exactly as it would at the top level.
    var command = command
    if case .createNode(var draft) = command, draft.backend == nil {
      draft.backend = draft.createdBy.flatMap { stored($0)?.backend } ?? node.backend
      command = .createNode(draft)
    }
    let result = await child.handle(command, broadcastErrors: broadcastErrors)
    // Settled before the write-back and roll-up below, so a client sees the refusal
    // ahead of the broadcast it would otherwise time out against, and an update's
    // re-armed poller is in place before anyone sees the graph it belongs to.
    let rejectedMessage: String? =
      if case .rejected(let message, _) = result { message } else { nil }
    for message in effects.errors.drained where message != rejectedMessage {
      announceError(message)
    }
    processRecurrence(effects.recurrence)
    // Read first: an `await` inside the write would leave the node out of `graph` meanwhile.
    let written = await child.graph
    graph.nodes[id: nodeID]?.subGraph = written
    effects.followUps.drained.forEach(appendPendingFollowUp)
    effects.followUps.drainedSends.forEach(queueSend)
    if rejectedMessage == nil { markRelayed() }
    rollUpComposite(nodeID)
    return rejectedMessage
  }

  /// A composite's own state *is* its sub-graph's aggregate — the roll-up docs/05 asks
  /// for. When that aggregate reaches something terminal, the parent resolves for real,
  /// which is what lets a composite sit in an ordinary graph and hand off like any other
  /// node.
  private func rollUpComposite(_ nodeID: UUID) {
    guard let node = graph.nodes[id: nodeID], let subGraph = node.subGraph else { return }
    let rolled = subGraph.aggregateState
    guard graph.nodes[id: nodeID]?.state != rolled else { return }

    switch rolled {
    case .succeeded:
      resolveNode(
        nodeID, succeeded: true, basis: .workers, reason: "its workers rolled up to succeeded")
    case .failed, .stalled:
      resolveNode(
        nodeID, succeeded: false, basis: .workers, reason: "its workers rolled up to \(rolled)")
    case .idle, .running, .awaitingInput, .blocked, .waiting, .stopped:
      setNodeState(nodeID, rolled)
    }
  }

  /// The dry run docs/08 wants to be the path of least resistance: run the sub-graph
  /// once, now, so its cost is visible before anything is armed against a live trigger.
  ///
  /// "Against a small slice" is realised by running the sub-graph exactly as it stands —
  /// one pass, one item's worth of work — rather than by sampling some input set
  /// graphcode doesn't have. The point being served is that a human sees a real result
  /// and a real cost before hundreds of agents can be spawned, and one pass does that.
  private func pilotComposite(_ nodeID: UUID) async {
    guard let node = graph.nodes[id: nodeID], node.loopType == .composite,
      node.subGraph != nil
    else { return }
    // The template's edits land here, at the run boundary a following composite
    // has — see `resolveCompositeFollow`.
    resolveCompositeFollow(nodeID)
    graph.nodes[id: nodeID]?.pilotState = .piloting
    setNodeState(nodeID, .running)

    // Start every unattended loop inside the composite. That *is* the pilot: real
    // sessions, real output, real cost — just not wired to the recurring trigger yet.
    if let subGraph = graph.nodes[id: nodeID]?.subGraph {
      for child in subGraph.nodes where child.runsUnattended {
        ensureSession(child)
      }
      // The pilot is also the moment the composite's loops become real, so it is the
      // moment their recurrence becomes real: a goal child's stop condition and a time
      // child's cadence are armed here on this store, keyed by the child's id, ticking
      // into the sub-graph by descent (a per-command child store cannot hold a timer).
      armRecurrence(for: subGraph.nodes)
    }
    graph.nodes[id: nodeID]?.pilotState = .piloted
    await refreshUsage()
  }

  /// Arming is refused unless the node has been piloted. This is the enforcement behind
  /// docs/08's "proactive node armed against a live trigger → dry-run-on-a-slice is the
  /// default first step in the creation flow, not a separate manual command".
  private func armComposite(_ nodeID: UUID) {
    guard let node = graph.nodes[id: nodeID], node.loopType == .composite,
      node.pilotState.canArm
    else { return }
    graph.nodes[id: nodeID]?.pilotState = .armed
    setNodeState(nodeID, .running)
  }

  // MARK: - Usage

  /// Asks each node's backend what it has spent. Nodes whose backend reports nothing are
  /// left with `usage == nil` — "not reported" rather than zero, which is the difference
  /// between a cost panel a human can trust and one that quietly under-counts.
  private func refreshUsage() async {
    guard let onReadUsage else { return }
    for node in graph.nodes {
      guard let sample = await onReadUsage(node, graph.project.path) else { continue }
      graph.nodes[id: node.id]?.usage = sample
    }
  }

  /// Asks each *working* session what it is doing. Same shape and same honesty as
  /// `refreshUsage`: a session reporting nothing keeps `activity == nil`, and the card's
  /// live line falls back to what the loop was handed rather than to a stale line from
  /// twenty minutes ago.
  ///
  /// Unreported is written back too — that is what clears the label when a session ends,
  /// so a finished loop doesn't keep claiming to be editing a file.
  ///
  /// **Only sessions `refreshPresence` just found busy are asked.** A loop that has
  /// answered, stopped or gone is not doing anything, so its last reported activity is a
  /// sentence about the past whatever the label still holds — clearing it costs nothing
  /// and probing for it would cost a subprocess per quiet loop per tick, which on a remote
  /// project is an ssh round trip. The cost of the live line is therefore paid only by the
  /// loops that have something to say.
  @discardableResult
  private func refreshActivity() async -> Bool {
    guard let onReadActivity else { return false }
    var changed = false
    for node in graph.nodes {
      // A Nod loop waiting on a human says what it is waiting for, exactly.
      let working =
        node.presence?.presence == .busy
        || (node.backend == .nod && node.presence?.presence == .awaitingInput)
      let asks = node.presence?.presence == .awaitingInput && !node.isResolved
      var reported = asks ? onReadStrictReason?(node.backend) : nil
      if working {
        let path = graph.project.path
        let read = await Self.read("activity", of: node, within: presenceReadDeadline) {
          await onReadActivity(node, path)
        }
        guard let read else { continue }
        reported = read
      }
      guard graph.nodes[id: node.id]?.activity != reported else { continue }
      graph.nodes[id: node.id]?.activity = reported
      changed = true
    }
    return changed
  }

  /// Asks each unresolved session what it has narrated, and folds it into the node's own
  /// bounded store.
  ///
  /// **Not guarded on `busy`, unlike `refreshActivity`, and that was a real bug.** A
  /// turn's last beats are written and *then* the session goes idle, so the closing
  /// narration always landed after the final busy poll and was never read: the terminal
  /// showed a finished turn while the rail sat on a beat from minutes earlier. Activity
  /// can be guarded that way because a quiet session genuinely has no current tool call. A
  /// summary is the account of what happened, and the end of a turn is the part of it a
  /// human coming back most wants.
  ///
  /// What keeps that cheap is `TranscriptFreshness`: a quiet loop costs one `stat` and no
  /// read at all, because its transcript has not moved since the last poll.
  ///
  /// **Unlike `activity`, a nil reading does not clear the field.** The two say different
  /// things: `activity` is the tool call happening *now*, and a session between calls is
  /// genuinely doing none, so blanking it is the honest answer. A summary is the account
  /// of a run — the last thing a loop was doing is exactly what a human coming back wants
  /// on screen, and blanking it the moment the session goes quiet would empty the rail at
  /// precisely the moment it is most worth reading.
  ///
  /// **An *empty* reading is different from no reading, and it is what turns the feature
  /// off.** `nil` means nothing new was read — a quiet transcript, a remote loop, a
  /// backend with nothing to say — and the node keeps what it has. An empty one is the
  /// reader saying it will not be narrating this node at all, which is what
  /// `CLISessionBackend` answers when the human has switched the producer off, and the
  /// node's summary goes with it. Without that, switching the experiment off left every
  /// card showing a beat frozen at the moment it was switched, outranking the live
  /// activity line it had been standing in for. Resolved loops are swept too, which is why
  /// this loop is over every node.
  ///
  /// **Asked concurrently, unlike the other two readings.** Those are file reads and a
  /// `stat`, and a queue of them is nothing; this one may have the optional model pass
  /// behind it, which is a subprocess with a timeout on it. Sequentially that is one
  /// timeout *per loop* on a tick that presence rides on, so a canvas of six loops could
  /// stop reporting state for a minute over a caption. One task each bounds the whole
  /// sweep at a single timeout however many loops there are.
  @discardableResult
  private func refreshSummary() async -> Bool {
    guard let onReadSummary else { return false }
    let path = graph.project.path
    // A resolved loop is asked only while it still carries a summary to clear. Its session
    // is over, so a reading can tell it nothing new — but finding that out costs a
    // directory walk per backend, and Codex's is over every rollout on the machine.
    let nodes = graph.nodes.filter { !$0.isResolved || $0.summary != nil }
    let deadline = presenceReadDeadline
    let readings = await withTaskGroup(of: (UUID, SummaryReading?).self) { group in
      for node in nodes {
        group.addTask {
          let read = await Self.read("summary", of: node, within: deadline) {
            let reading = await onReadSummary(node, path)
            if Task.isCancelled { await TranscriptFreshness.shared.forget(node.id) }
            return reading
          }
          guard let read else {
            // The read may have marked the transcript seen before it ran out of time, and
            // its beats would then never be asked for again.
            await TranscriptFreshness.shared.forget(node.id)
            return (node.id, nil)
          }
          return (node.id, read)
        }
      }
      var collected: [UUID: SummaryReading] = [:]
      for await (id, reading) in group {
        guard let reading else { continue }
        collected[id] = reading
      }
      return collected
    }
    var changed = false
    for node in nodes {
      guard let reading = readings[node.id] else { continue }
      guard !reading.isEmpty else {
        guard graph.nodes[id: node.id]?.summary != nil else { continue }
        graph.nodes[id: node.id]?.summary = nil
        changed = true
        continue
      }
      guard !node.isResolved else { continue }
      if let closing = reading.closing, !closing.isEmpty {
        lastClosing[node.id] = closing
      }
      let merged = (graph.nodes[id: node.id]?.summary ?? LoopSummary()).merging(reading)
      guard graph.nodes[id: node.id]?.summary != merged else { continue }
      graph.nodes[id: node.id]?.summary = merged
      changed = true
    }
    return changed
  }

  /// Draws the passes that have ended since the last tick — the only reading here that
  /// costs money, and the only one that is allowed to skip work it could do.
  ///
  /// Three rules, and they are the whole of the bounding:
  ///
  /// 1. **Off means empty.** Asked fresh every tick, so switching the experiment off drops
  ///    every board within a poll rather than leaving pictures on nodes for a feature
  ///    nobody has switched on — the same clearing `refreshSummary` does for beats.
  /// 2. **A pass is drawn once.** `SummaryBoard.pass` records which pass a board describes,
  ///    and a node whose summary has not moved past it is not a candidate. This is what
  ///    turns "once per pass" from an intention into a property.
  /// 3. **At most `maxPerTick` a tick.** These are subprocesses with timeouts on them, run
  ///    concurrently, and a graph where ten loops finish together must not put ten CLI
  ///    processes on one poll — the poll every state dot in the app rides on. The rest are
  ///    drawn next tick; the candidate list is sorted by how far behind each board is, so
  ///    nothing waits indefinitely behind a loop that keeps finishing passes.
  ///
  /// A loop with no finished pass is never a candidate. A board is an account of work that
  /// happened, and a session thirty seconds into its first pass has none to account for.
  @discardableResult
  private func refreshBoards() async -> Bool {
    guard let onComposeBoard else { return false }
    guard onBoardsEnabled?() != false else {
      var cleared = false
      for node in graph.nodes where node.board != nil {
        graph.nodes[id: node.id]?.board = nil
        cleared = true
      }
      // Forgotten along with the boards, so switching the experiment back on draws the
      // current pass rather than waiting for the next one.
      boardAttempts.removeAll()
      lastClosing.removeAll()
      return cleared
    }
    let path = graph.project.path
    // Before anything else, so a graph that has lost half its loops does not keep paying
    // for them in memory.
    let living = Set(graph.nodes.map(\.id))
    boardAttempts = boardAttempts.filter { living.contains($0.key) }
    lastClosing = lastClosing.filter { living.contains($0.key) }
    let candidates =
      graph.nodes
      .compactMap { node -> (node: LoopNode, summary: LoopSummary, behind: Int)? in
        // A finished pass, by either account. `passes` is the pass *lines*, which a heavy
        // loop never has: they are built from beats read out of a 512KB tail, and a session
        // whose single pass fills that window has no older pass in it to summarise. Its
        // `currentPass` still counts the turns, and a loop on pass 40 has plainly finished
        // some — so the busiest loops in a graph, which are the ones with a shape worth
        // drawing, were the only ones never eligible to be drawn.
        guard let summary = node.summary,
          summary.currentPass > 1 || !summary.passes.isEmpty
        else { return nil }
        let settled = max(node.board?.pass ?? 0, boardAttempts[node.id] ?? 0)
        let behind = summary.currentPass - settled
        guard behind > 0 else { return nil }
        return (node, summary, behind)
      }
      .sorted { ($0.behind, $0.node.id.uuidString) > ($1.behind, $1.node.id.uuidString) }
      .prefix(SummaryBoardComposer.maxPerTick)
    guard !candidates.isEmpty else { return false }
    for candidate in candidates { boardAttempts[candidate.node.id] = candidate.summary.currentPass }

    let drawn = await withTaskGroup(of: (UUID, SummaryBoard?).self) { group in
      for candidate in candidates {
        group.addTask {
          (
            candidate.node.id,
            await self.compose(candidate.node, candidate.summary, path, with: onComposeBoard)
          )
        }
      }
      var collected: [UUID: SummaryBoard] = [:]
      for await (id, board) in group {
        guard let board else { continue }
        collected[id] = board
      }
      return collected
    }
    var changed = false
    for (id, board) in drawn {
      guard graph.nodes[id: id]?.board != board else { continue }
      graph.nodes[id: id]?.board = board
      changed = true
    }
    return changed
  }

  private func compose(
    _ node: LoopNode, _ summary: LoopSummary, _ path: String,
    with compose:
      @escaping @Sendable (LoopNode, LoopSummary, String?, String?) async
      -> SummaryBoard?
  ) async -> SummaryBoard? {
    let closing = lastClosing[node.id]
    return await work.check { await compose(node, summary, closing, path) } ?? nil
  }

  /// Asks each session what it is doing, the third reading on the same channel and the
  /// same trip as the other two.
  ///
  /// Written back unconditionally, `activity`-style rather than `usage`-style: a node
  /// whose session has ended must lose its last reading, or a loop that finished an hour
  /// ago keeps claiming to be working — which is the whole failure this reading exists to
  /// end, and it would be perverse to reintroduce it here.
  ///
  /// Resolved nodes are read too, because a finished loop's session may be answering a
  /// follow-up (`LoopNode.displayState`) — but only until a reading finds the session gone
  /// or cannot be taken, and again once someone opens the loop, so a graph of long-finished
  /// loops costs no subprocess per tick — and a hung backend does not spend a read
  /// deadline per finished loop on every tick.
  /// Returns whether any reading actually changed, which is what keeps the poller from
  /// telling every client the graph moved when nothing did.
  @discardableResult
  private func refreshPresence() async -> Bool {
    guard onReadPresence != nil else { return false }
    var changed = false
    for node in graph.nodes where readsPresence(of: node) && !work.isClosed {
      guard let reading = await presenceReading(of: node) else { continue }
      // Twice in a row: between two ends a session is there for a moment as well.
      if Self.isLive(reading), Self.isLive(graph.nodes[id: node.id]?.presence),
        endStartTrouble(node.id)
      {
        changed = true
      }
      guard graph.nodes[id: node.id]?.presence != reading else { continue }
      graph.nodes[id: node.id]?.presence = reading
      changed = true
      if node.isResolved, graph.nodes[id: node.id]?.presenceShowsLiveSession == true {
        resolvedSessionsOpened.removeValue(forKey: node.id)
      }
      // The backstop for a session no launch of ours checked: a zsh that exits 127 could
      // not find its command, and the probe says whether that command was the agent.
      if reading.exitCode == ProviderPath.commandNotFoundStatus, onFindMissingProvider != nil,
        !node.isResolved
      {
        track("a look for an agent's program") { await self.stopIfProviderMissing(node) }
      }
    }
    if refreshActiveDependents() { changed = true }
    return changed
  }

  private static func isLive(_ reading: PresenceReading?) -> Bool {
    guard let reading, reading.exitCode == nil else { return false }
    return reading.presence != .absent && reading.presence != .unknown
  }

  private func readsPresence(of node: LoopNode) -> Bool {
    guard node.isResolved else { return true }
    if let opened = resolvedSessionsOpened[node.id],
      Date().timeIntervalSince(opened) < Self.resolvedSessionOpenWindow
    {
      return true
    }
    switch node.presence?.presence {
    case .absent, .unknown: return false
    case .busy, .idle, .awaitingInput, nil: return true
    }
  }

  private func refreshActiveDependents() -> Bool {
    var changed = false
    for node in graph.nodes where !node.isResolved {
      let firedOutgoing = graph.edges.filter { $0.from == node.id && $0.fired }
      let hasActive =
        firedOutgoing.contains { edge in
          guard let target = graph.nodes[id: edge.to] else { return false }
          return !target.isResolved
        }
        // A leader whose own session died is dead, not waiting (#215's display).
        || (node.presence?.presence != .absent
          && spawnedDescendants(of: node.id).contains { !$0.isResolved })
      guard graph.nodes[id: node.id]?.hasActiveDependents != hasActive else { continue }
      graph.nodes[id: node.id]?.hasActiveDependents = hasActive
      changed = true
    }
    return changed
  }

  /// One tick of the presence poll (`ProjectRegistry.startPresencePolling`).
  ///
  /// Two guards, both of which exist to make this cost nothing when nobody is looking.
  ///
  /// **No connections, no poll.** A reading exists to be shown; with no client attached
  /// there is no surface to show it on, and the subprocesses would be spent to update a
  /// field that is thrown away before anyone reads it (`LoopNode` decodes `presence` as
  /// nil). The daemon keeps running loops with the app closed — it just stops asking them
  /// how they're doing.
  ///
  /// **Nothing changed, nothing sent.** And when something *has* changed this notifies
  /// clients without going through `broadcast()`, because that persists the graph — a
  /// write per tick, forever, of the one field that is deliberately never restored.
  /// How many of this graph's loops are running right now, sub-graphs included — what
  /// `ProjectRegistry` sums to decide whether the machine should be kept awake
  /// (`AwakeAssertion`). Only `.running`: a loop parked on a human's answer is not work
  /// in flight, and holding a sleepless machine overnight for one is the opposite of the
  /// point.
  public func runningLoopCount() -> Int {
    graph.nodesAtAnyDepth.count { $0.state == .running }
  }

  public func pollPresence() async {
    guard !connections.isEmpty, onReadPresence != nil else { return }
    await tick("a look at the sessions") { await readSessions() }
  }

  private func readSessions() async {
    // Both, and in this order, because they are one answer to a human: the pill says a
    // loop is working and the line under it says what at. Reading the second only when
    // someone presses refresh left every card describing the tool call its session made
    // whenever that happened to be.
    let before = graph.nodes
    var changed = await refreshPresence()
    if await refreshActivity() { changed = true }
    if await refreshSummary() { changed = true }
    let titlePersisted = await refreshSessionTitles()
    if titlePersisted { changed = true }
    // After the summary and never beside it: a board is drawn *from* the merged summary,
    // so a pass that ended on this tick has to be counted before it can be drawn.
    if await refreshBoards() { changed = true }
    // The poll that just learned a target went idle is the natural moment to hand it
    // what was waiting on exactly that.
    await drainPendingFollowUps()
    for id in Set(savedSends.map(\.nodeID))
    where hasHeld(id) && sessionTyping[id] == nil && Self.isLive(graph.nodes[id: id]?.presence) {
      typeInTurn(id) { await $0.typeHeld(id) }
    }
    guard changed else { return }
    if titlePersisted {
      await broadcast()
      return
    }
    // Only the loops the tick touched, never the whole graph: everything above edits
    // fields on top-level nodes, so the diff is exact, and a busy graph's fifteen-second
    // pulse becomes a kilobyte per loop that moved instead of the whole snapshot.
    let moved = Array(graph.nodes.filter { before[id: $0.id] != $0 })
    guard !moved.isEmpty else { return }
    await notifyClients(nodesChanged: moved)
  }

  /// Reconciles Claude Code's transcript `custom-title` with graphcode's loop title.
  ///
  /// Uses a three-way check (`node.sessionTitle`, on-disk `applied-title`, and `observed`)
  /// so `custom-title` records emitted by `--name` or our own hooks never overwrite a newer
  /// sidebar rename, while a human's `/rename` inside Claude updates the loop and persists.
  private func refreshSessionTitles() async -> Bool {
    guard SessionNaming.isRampedOn, let onReadSessionTitle else { return false }
    let path = graph.project.path
    var persisted = false
    // Include resolved loops too: their sessions stay open for follow-up questions (#704),
    // and `TranscriptFreshness.titles` keeps quiet loops at one `stat` per poll.
    for node in graph.nodes where node.backend == .claudeCode {
      guard let observed = await onReadSessionTitle(node, path),
        let observedLabel = CLISessionBackendKind.sessionLabel(observed),
        observedLabel != node.sessionTitle
      else { continue }
      let applied = onReadAppliedSessionTitle?(node.id)
      graph.nodes[id: node.id]?.sessionTitle = observedLabel
      persisted = true
      if observedLabel == applied { continue }
      renameNode(node.id, to: observedLabel)
      onSyncSessionTitle?(node.id, observedLabel)
      onRecordAppliedSessionTitle?(node.id, observedLabel)
    }
    return persisted
  }

  private var titleLaunchHoldSeconds: TimeInterval {
    let components = titleLaunchHoldDuration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
  }

  private func launchCreatedNode(_ node: LoopNode, atOnce: Bool = false) {
    let hasNote =
      node.firstInstruction?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    if node.runsUnattended || (atOnce && node.loopType == .sketch && hasNote) {
      // Start it now rather than waiting for someone to open it — the loop is supposed
      // to run whether or not the app is up, which is the whole reason `graphcoded`
      // exists (docs/03-architecture.md#background-daemons).
      ensureSession(node)
    }
    if node.loopType == .goalBased {
      armGoalPoller(for: node)
    }
    armHeartbeat(for: node)
  }

  private func armTitleLaunchHold(for nodeID: UUID, duration: Duration) {
    pendingTitleLaunches[nodeID]?.cancel()
    pendingTitleLaunches[nodeID] = once(after: duration, "a loop being started") {
      await $0.releaseTitleLaunchHold(for: nodeID, broadcastChange: true)
    }
  }

  private func cancelTitleLaunchHold(for nodeID: UUID) {
    pendingTitleLaunches.removeValue(forKey: nodeID)?.cancel()
    graph.nodes[id: nodeID]?.awaitingTitleUntil = nil
  }

  private func releaseTitleLaunchHold(for nodeID: UUID, broadcastChange: Bool) async {
    pendingTitleLaunches.removeValue(forKey: nodeID)?.cancel()
    guard let node = graph.nodes[id: nodeID], node.awaitingTitleUntil != nil else { return }
    graph.nodes[id: nodeID]?.awaitingTitleUntil = nil
    if !node.isResolved, let updated = graph.nodes[id: nodeID] {
      launchCreatedNode(updated)
    }
    if broadcastChange { await broadcast() }
  }

  // MARK: - Renaming

  /// A loop's title is the one thing about it a human is expected to change after the
  /// fact: it's written before the work exists, and what the loop turns out to be doing
  /// is known only once it's running.
  ///
  /// Deliberately does nothing else. The node keeps its `id`, so its `zmx` session, its
  /// edges, its saved terminal layout and its place in the graph are all untouched —
  /// renaming a running loop doesn't interrupt it. Nothing here re-derives a prompt
  /// either: what a session was launched with is what it's already working on, and
  /// rewriting that after the fact would say something to the agent that the human only
  /// meant for the card.
  ///
  /// Blank titles are refused instead of stored (mirroring `NodeDraft.isValid`, which
  /// refuses the same thing at creation): a card with no name is unreachable in the
  /// sidebar, and there is no undo to reach for.
  private func renameNode(_ nodeID: UUID, to title: String) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, graph.nodes[id: nodeID] != nil else { return }
    graph.nodes[id: nodeID]?.title = trimmed
  }

  /// Carries a new title into a live session as `/rename`, which takes effect even
  /// mid-turn without interrupting it. Without this, a blank-titled loop's session kept
  /// its launch-time name for good: the title is suggested only after the session has
  /// started. A resolved loop is renamed too: its session often stays up for follow-up
  /// questions, and the send's own liveness gate skips one that is gone. Never staged to
  /// memory — a rename is not something the loop should read at its next wake.
  private func renameSession(of node: LoopNode) {
    let isRemote = RemoteProjectLocation.parse(projectPath: effectPath) != nil
    guard let onDeliverMessage,
      let command = node.backend.renameCommand(
        displayName: SessionNaming.displayName(forTitle: node.title),
        sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
        isRemote: isRemote)
    else { return }
    let path = effectPath
    let window = node.backend == .copilotCLI ? onAwaitRenameWindow : nil
    guard subGraphDepth == 0 else {
      track("a session being renamed") {
        if let window, await !window(node, path) { return }
        _ = await onDeliverMessage(node, command, path)
      }
      return
    }
    let previous = sessionTyping[node.id]?.task
    let token = UUID()
    let task = Task { [self] in
      await previous?.value
      var open = true
      if let window {
        open = await window(node, path) && graph.nodes[id: node.id]?.title == node.title
      }
      if open {
        let id = work.begin("a session being renamed")
        _ = await withDeadline(deliveryDeadline) { [work] in
          defer { work.end(id) }
          return await onDeliverMessage(node, command, path)
        }
      }
      if sessionTyping[node.id]?.token == token {
        sessionTyping.removeValue(forKey: node.id)
      }
    }
    sessionTyping[node.id] = (token, task)
  }

  // MARK: - Updating a live loop

  /// Applies a partial edit to a node's configuration — `GraphCommand.updateNode`.
  ///
  /// Two classes of field, two behaviours. Observer-side fields (predicate, poll
  /// interval, stall bound, metric) change only what the daemon itself does, so they
  /// take effect immediately by re-arming the poller. Session-facing fields (goal
  /// summary, trigger prompt, check) were baked into the session's opening prompt at
  /// launch — so the change is *told* to a live session as a nudge, and is in the
  /// memory log either way for the next wake. Persisting a new goal the running
  /// session would never hear about would make the canvas lie about what the loop is
  /// doing, which is the failure this method exists to avoid.
  ///
  /// One rule with teeth: a loop may not change its **own** stop condition. The
  /// verifier stays outside the verified — the same reason maker and critic are
  /// separate sessions. Provenance comes from `NodeUpdate.updatedBy` (`ZMX_SESSION`
  /// attribution, honest-by-default rather than tamper-proof, matching the trust model
  /// every other CLI verb already has).
  private func updateNode(_ nodeID: UUID, with update: NodeUpdate) {
    guard var node = graph.nodes[id: nodeID], !update.isEmpty else { return }
    if update.touchesStopCondition, update.updatedBy == nodeID {
      announceError("update refused: \(node.title) may not change its own stop condition")
      recordMemory(nodeID, "update refused: a loop may not change its own stop condition")
      return
    }

    var sessionFacing: [String] = []
    var observerSide: [String] = []

    switch node.loopType {
    case .goalBased:
      var goal = node.goal ?? GoalSpec(summary: "")
      if let summary = update.goalSummary {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          announceError("update refused: a goal needs a non-empty summary")
          return
        }
        goal.summary = trimmed
        sessionFacing.append("goal is now: \(trimmed)")
      }
      if let predicate = update.goalPredicate {
        goal.predicate = predicate
        observerSide.append(
          goal.effectivePredicate.map { "predicate: `\($0)`" } ?? "predicate cleared")
      }
      if let poll = update.pollIntervalSeconds {
        goal.pollIntervalSeconds = max(1, poll)
        observerSide.append("poll interval: \(Int(goal.pollIntervalSeconds))s")
      }
      if let stall = update.stallAfterSeconds {
        goal.stallAfterSeconds = stall > 0 ? stall : nil
        observerSide.append(
          goal.stallAfterSeconds.map { "stall bound: \(Int($0))s" } ?? "stall bound cleared")
      }
      // Session-facing, not observer-side: the metric is part of what the session was
      // told at launch — how its performance is measured — so changing it has to reach
      // a live session the same way a changed goal does.
      if let metric = update.metricCommand {
        goal.metricCommand = metric
        sessionFacing.append(
          goal.effectiveMetricCommand.map { "you are now measured by: \($0)" }
            ?? "the metric was removed")
      }
      if let direction = update.metricDirection {
        goal.metricDirection = direction
        sessionFacing.append("for your metric, \(direction.displayName)")
      }
      // Session-facing like the metric is: the budget was written into the opening
      // prompt, and a loop pacing itself against the old number would be pacing
      // against a lie.
      if let budget = update.tokenBudget {
        goal.tokenBudget = budget > 0 ? budget : nil
        sessionFacing.append(
          goal.tokenBudget.map { "token budget: \($0)" } ?? "the token budget was removed")
      }
      if let skips = update.skipsUnchangedWorkspace {
        goal.skipsUnchangedWorkspace = skips
        observerSide.append(
          skips
            ? "predicate skips re-runs while the tree is unchanged"
            : "predicate runs every poll")
      }
      if update.goalSummary != nil || update.goalPredicate != nil {
        if update.goalSummary != nil { node.goalSetAt = Date() }
        if node.pendingCompletion != nil {
          node.pendingCompletion = nil
          observerSide.append("the held completion was discarded — the stop condition changed")
        }
      }
      node.goal = goal

    case .timeBased:
      if let prompt = update.triggerPrompt {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          announceError("update refused: a time-based loop needs a non-empty prompt")
          return
        }
        node.triggerPrompt = trimmed
        sessionFacing.append("prompt is now: \(trimmed)")
      }
      if let interval = update.heartbeatIntervalSeconds {
        guard interval.isFinite else {
          announceError("update refused: a heartbeat interval must be finite")
          return
        }
        // Setting an interval needs the experiment on; *clearing* one never does —
        // turning the toggle off must not strand a loop with a cadence nobody can
        // remove.
        if interval > 0,
          !node.backend.capabilities.supportsDaemonRecurrence,
          onHeartbeatEnabled?() != true
        {
          announceError(
            "update refused: heartbeats need the Daemon heartbeat experiment enabled "
              + "in Settings")
          return
        }
        node.heartbeatIntervalSeconds = interval > 0 ? interval : nil
        sessionFacing.append(
          node.heartbeatIntervalSeconds.map { "the daemon now drives you every \(Int($0))s" }
            ?? "the daemon heartbeat was removed — own your cadence again")
      }

    case .turnBased:
      if let check = update.checkDescription {
        node.checkDescription = check
        sessionFacing.append("each turn is now verified against: \(check)")
      }

    case .sketch, .composite:
      break
    }

    let capabilities = node.backend.capabilities
    if node.loopType == .timeBased, capabilities.supportsDaemonRecurrence,
      !capabilities.supportsInSessionRecurrence, node.effectiveHeartbeatInterval == nil
    {
      announceError(
        "update refused: \(node.backend.displayName) needs a positive heartbeat or a "
          + "leading /loop or /every directive with a parseable interval")
      return
    }

    if let tier = update.modelTier {
      node.modelTier = tier
      observerSide.append("model tier: \(tier.rawValue) (next launch)")
    }
    guard !sessionFacing.isEmpty || !observerSide.isEmpty else {
      // A sketch's refusal answers the obvious next question — "then what does?" —
      // instead of leaving the caller to discover promotion exists.
      announceError(
        node.loopType == .sketch
          ? "update refused: nothing in it applies to a main loop — give it a shape "
            + "first with `graphcode node promote`"
          : "update refused: nothing in it applies to a \(node.loopType) loop"
            + (node.loopType.retypeTarget == nil
              ? "" : " — change its type with `graphcode node promote`"))
      return
    }
    // A new goal on a resolved goal loop reopens it. The met goal stays in its history —
    // it is never pursued again — and the session carries on with the new one.
    let reopens = node.loopType == .goalBased && node.isResolved && update.goalSummary != nil
    if reopens, update.updatedBy == nodeID {
      announceError("update refused: \(node.title) may not hand itself a new goal once resolved")
      return
    }
    if reopens {
      recordMemory(
        nodeID,
        "reopened with a new goal — the earlier one stays "
          + (node.resolution.map { "\(node.state): \($0.displayLine)" } ?? "\(node.state)"))
      node.state = .running
      node.resolution = nil
      node.pendingCompletion = nil
      node.stallReason = nil
      resolvedSessionEnders.removeValue(forKey: nodeID)?.cancel()
      goalFollowUps.updateValue(nil, forKey: nodeID)
    }
    graph.nodes[id: nodeID] = node
    if node.loopType == .goalBased, update.goalSummary != nil, node.backend == .nod,
      !isRemoteProject, let onNodGoalChanged
    {
      let updatedNode = node
      let projectPath = effectPath
      notifyNodGoal(nodeID) {
        await onNodGoalChanged(updatedNode, projectPath)
      }
    }

    // Re-arm rather than patch: `armGoalPoller` replaces any existing poller, and an
    // update that removed both the predicate and the stall bound must also stop the
    // old one from polling a condition that no longer exists.
    if node.loopType == .goalBased, !node.isResolved {
      cancelGoalPoller(nodeID)
      armGoalPoller(for: node)
    }
    if node.loopType == .timeBased, !node.isResolved {
      cancelHeartbeat(nodeID)
      armHeartbeat(for: node)
    }

    let author = update.updatedBy.flatMap { graph.nodes[id: $0]?.title } ?? "a human"
    let changes = (sessionFacing + observerSide).joined(separator: "; ")
    recordMemory(nodeID, "instructions updated by \(author): \(changes)")
    if reopens, let prompt = node.sessionPrompt {
      track("a new goal being delivered") {
        await self.deliverReopenedGoal(nodeID, prompt: prompt)
      }
    } else if !sessionFacing.isEmpty {
      pendingNudges.append(
        (
          nodeID,
          "[graphcode] Your instructions were revised: "
            + sessionFacing.joined(separator: "; ")
        ))
    }
  }

  /// Gives a sketch a shape, or swaps a goal loop's stop condition for a cadence and
  /// back — `GraphCommand.promoteNode`.
  ///
  /// A mutation on the existing node, deliberately not a create + delete: the id is the
  /// zmx session name, the memory key, and every edge's endpoint, so keeping it is what
  /// makes "keep the session, add a shape" literally true. Only `loopType` and the one
  /// field the new type needs change.
  ///
  /// The live session (if any) is nudged the same way `updateNode` nudges — its
  /// transcript is the loop's context now, and a shape it was never told about would
  /// make the canvas lie about what the loop is doing.
  private func promoteNode(_ nodeID: UUID, promotion: SketchPromotion, promotedBy: UUID?) {
    guard var node = graph.nodes[id: nodeID] else {
      announceError("no loop \(nodeID) in this graph")
      return
    }
    let source = node.loopType
    let retypes = source != .sketch
    guard !retypes || source.retypeTarget == promotion.targetType else {
      announceError(
        "promotion refused: \(node.title) is a \(source) loop — a main loop takes any shape, "
          + "a goal loop can become time-based, and a time-based loop a goal loop")
      return
    }
    // Stopped is a human's hand on the loop; a new shape would restart work they paused.
    if retypes, node.state == .stopped {
      announceError("promotion refused: \(node.title) is stopped — resume it first")
      return
    }
    // Leaving goal is leaving a stop condition, and the loop under it may not do that:
    // the same verifier-inside-the-verified rule `updateNode` holds for predicates.
    if source == .goalBased, promotedBy == nodeID {
      announceError("promotion refused: \(node.title) may not drop its own goal")
      recordMemory(nodeID, "promotion refused: a loop may not drop its own goal")
      return
    }
    let reopens = retypes && node.isResolved
    let formerGoal = node.goal?.summary

    let nudge: String
    switch promotion {
    case .goal(var spec):
      spec.summary = spec.summary.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !spec.summary.isEmpty else {
        announceError("promotion refused: a goal loop needs what done looks like")
        return
      }
      // `updateNode`'s one rule with teeth, held at the other doorway: promotion is the
      // only other command through which a loop could hand itself a stop condition, and
      // a self-set predicate is a verifier inside the verified. Summary-only
      // self-promotion stays allowed — prose states the goal, it doesn't pass it.
      if spec.effectivePredicate != nil, promotedBy == nodeID {
        announceError("promotion refused: \(node.title) may not set its own stop condition")
        recordMemory(nodeID, "promotion refused: a loop may not set its own stop condition")
        return
      }
      node.loopType = .goalBased
      node.goal = spec
      // What creation gives a goal loop, promotion gives it too: born `.running`,
      // because its session works toward the goal with no human turn in between.
      node.state = .running
      if retypes {
        node.triggerPrompt = nil
        node.heartbeatIntervalSeconds = nil
        // A loop that was a goal loop before carries its old verdicts in the transcript.
        node.goalSetAt = Date()
      }
      nudge = "You are now a goal loop. Work toward this and stop when it's met: \(spec.summary)"

    case .turn(let beforeWritesOnly):
      node.loopType = .turnBased
      node.pausesBeforeWritesOnly = beforeWritesOnly
      nudge =
        beforeWritesOnly
        ? "You are now a turn-based loop. Stop for a human's review before anything that "
          + "changes files or state; reading and reasoning can run straight through."
        : "You are now a turn-based loop. Work in turns, stopping after each one for a "
          + "human's review before you continue."

    case .timed(let prompt):
      let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        announceError("promotion refused: a time-based loop needs a cadence to run on")
        return
      }
      node.loopType = .timeBased
      node.triggerPrompt = trimmed
      if retypes {
        node.goal = nil
        node.goalSetAt = nil
        node.pendingCompletion = nil
        node.state = .idle
      }
      let capabilities = node.backend.capabilities
      if capabilities.supportsDaemonRecurrence && !capabilities.supportsInSessionRecurrence {
        guard node.effectiveHeartbeatInterval != nil else {
          announceError(
            "promotion refused: \(node.backend.displayName) needs a leading /loop or "
              + "/every directive with a parseable interval")
          return
        }
        nudge =
          "You are now a time-based loop. The daemon owns your cadence; run one pass now: "
          + "\(node.heartbeatTask ?? trimmed)"
      } else {
        nudge = "You are now a time-based loop. Adopt this cadence by running it now: \(trimmed)"
      }
    }

    if reopens {
      recordMemory(
        nodeID,
        "reopened as a \(promotion.targetType.rawValue) loop — the earlier one stays "
          + (node.resolution.map { "\(node.state): \($0.displayLine)" } ?? "\(node.state)"))
      node.resolution = nil
      node.stallReason = nil
      resolvedSessionEnders.removeValue(forKey: nodeID)?.cancel()
    }
    graph.nodes[id: nodeID] = node
    if node.loopType == .goalBased, node.backend == .nod, !isRemoteProject,
      let onNodGoalChanged
    {
      let promotedNode = node
      let projectPath = effectPath
      notifyNodGoal(nodeID) {
        await onNodGoalChanged(promotedNode, projectPath)
      }
    }
    // Attributed the way `updateNode` attributes: the promoter's title when the command
    // came from inside a loop, "a human" otherwise — except a self-promotion, which is
    // worth naming as what it is rather than as a peer that happens to share the id.
    let promoter =
      promotedBy == nodeID
      ? "itself" : promotedBy.flatMap { graph.nodes[id: $0]?.title } ?? "a human"
    let from = retypes ? source.rawValue : "main"
    recordMemory(
      nodeID,
      "promoted from \(from) to \(promotion.targetType.rawValue) by \(promoter) — \(nudge)")

    if source == .goalBased {
      cancelGoalPoller(nodeID)
      goalFollowUps.removeValue(forKey: nodeID)
    }
    if source == .timeBased { cancelHeartbeat(nodeID) }
    if node.loopType == .goalBased {
      cancelGoalPoller(nodeID)
      armGoalPoller(for: node)
    }
    if node.loopType == .timeBased { armHeartbeat(for: node) }

    guard retypes else {
      pendingNudges.append((nodeID, "[graphcode] \(nudge)"))
      // What creation does for the type, promotion does too: an unattended loop's session
      // must exist whether or not anyone has the app open.
      if node.runsUnattended { ensureSession(node) }
      return
    }
    track("new instructions being delivered") { [node] in
      await self.deliverRetype(
        nodeID, messages: Self.retypeMessages(for: node, from: source, formerGoal: formerGoal))
    }
  }

  /// What a retyped session is told, in order: drop the old shape, then the new shape's
  /// own opening prompt — verbatim, so a `/goal` or `/loop` directive arms the way a fresh
  /// launch would arm it rather than arriving as prose about one.
  static func retypeMessages(
    for node: LoopNode, from source: LoopType, formerGoal: String?
  ) -> [String] {
    var messages: [String] = []
    if source == .goalBased {
      messages.append(
        "[graphcode] This loop is no longer a goal loop; stop working toward its goal"
          + (formerGoal.map { ": \($0)" } ?? "") + ". It is time-based now.")
      // `clear` is a verified subcommand only where `GoalSpec.directiveSubcommands` read it
      // off the CLI; elsewhere the line would arm a goal named "clear".
      if [.claudeCode, .codex].contains(node.backend),
        let directive = node.backend.capabilities.goalDirective
      {
        messages.append("\(directive) clear")
      }
    } else {
      messages.append(
        "[graphcode] This loop is no longer time-based: turn off any recurring schedule you "
          + "set up for it — a /loop, a scheduled wakeup, a cron entry — and do not start "
          + "another pass. Stay in the session: it is a goal loop now.")
    }
    if let prompt = node.sessionPrompt { messages.append(prompt) }
    return messages
  }

  /// A live session hears the change at once, the way a nudge does. An ended one is
  /// brought back first; a resumed conversation still needs the messages typed in, while
  /// a fresh launch already opens with the new shape's prompt.
  private func deliverRetype(_ nodeID: UUID, messages: [String]) async {
    guard let node = graph.nodes[id: nodeID] else { return }
    if node.loopType == .goalBased, let pending = nodGoalNotifications[nodeID] {
      await pending.value
    }
    let stillCurrent = { [self] in graph.nodes[id: nodeID]?.loopType == node.loopType }
    var remaining = messages[...]
    var known = await sessionLiveness(of: node)
    if known == .live {
      while let message = remaining.first {
        guard stillCurrent(), let target = graph.nodes[id: nodeID],
          MessageBus.deliverability(to: target) == nil
        else { return }
        // Typed only after the fresh answer above; the transport's send gate is the last check.
        let outcome = await deliverToSession(target, message, liveness: .live)
        if outcome == .maybe {
          recordMemory(nodeID, "\(Self.mayBeThereTwice): \(message)")
        } else if outcome != .delivered {
          break
        }
        remaining.removeFirst()
      }
      if remaining.isEmpty { return }
      // The final send was refused: what the session is now decides what happens to what is
      // left, not the answer it had a moment ago.
      known = await sessionLiveness(of: node)
    }
    guard stillCurrent() else { return }
    if known == .absent {
      guard let onResumeSession else {
        ensureSession(node)
        return
      }
      guard await onResumeSession(node, graph.project.path), stillCurrent() else { return }
    }
    // Live (a refused send), unknown, or just resumed: kept, never dropped, and typed by the
    // drain once the session reads idle. A session that turns out absent later is resumed
    // there (`resumesIfAbsent`).
    for message in remaining {
      appendPendingFollowUp(
        PendingFollowUp(
          id: UUID(), nodeID: nodeID, text: message, watchedPostID: nil, resumesIfAbsent: true))
    }
    await drainAndBroadcast()
  }
  /// A learned note into a node's memory log — `graphcode node memo`, the agent-written
  /// half of the log (the daemon's episode records being the objective half). The store
  /// only routes it; byte caps and formatting live in `NodeMemory`.
  private func memoNode(_ nodeID: UUID, text: String, from senderID: UUID?) {
    guard graph.nodes[id: nodeID] != nil else {
      announceError("memo not recorded: no loop \(nodeID) in this graph")
      return
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      announceError("memo not recorded: empty note")
      return
    }
    // A note from the loop itself is the normal case and needs no attribution; a peer's
    // note names its author, the way a message edge does.
    let sender = senderID.flatMap { $0 == nodeID ? nil : graph.nodes[id: $0]?.title }
    recordMemory(nodeID, "note\(sender.map { " (from \($0))" } ?? ""): \(trimmed)")
  }

  /// `graphcode node done`: a goal loop's report that its goal is met. Accepted from the
  /// loop itself, from the loop that created it, or from a human (`from == nil`) — never
  /// from an unrelated peer. A predicate, when the goal has one, still decides: the report
  /// runs it now instead of waiting for the next poll, and cannot resolve past it.
  private func completeNode(_ nodeID: UUID, result: String?, from senderID: UUID?) async {
    guard let node = graph.nodes[id: nodeID] else {
      announceError("done refused: no loop \(nodeID) in this graph")
      return
    }
    guard node.loopType == .goalBased else {
      announceError("done refused: \(node.title) is not a goal loop")
      return
    }
    if let senderID, senderID != nodeID, senderID != node.createdBy {
      announceError(
        "done refused: only \(node.title) itself or the loop that created it can report it done")
      return
    }
    let trimmed = result?.trimmingCharacters(in: .whitespacesAndNewlines)
    let detail = trimmed?.isEmpty == false ? trimmed : nil
    guard !node.isResolved else {
      recordMemory(nodeID, "done reported again, already \(node.state)")
      return
    }
    if let waiting = goalFollowUps[nodeID] {
      guard let followUpID = waiting, !hasWaitingFollowUp(where: { $0.id == followUpID })
      else {
        announceError(
          "done refused: \(node.title)'s new goal has not reached its session yet — "
            + "this report is about the goal it replaced")
        return
      }
      goalFollowUps.removeValue(forKey: nodeID)
    }
    // The predicate decides, on its own time: a minutes-long check must not hold this
    // project's command stream, and the unchanged-tree skip must not refuse a check that
    // watches something outside the tree.
    if let predicate = node.goal?.effectivePredicate {
      recordMemory(
        nodeID, "done reported\(detail.map { ": \($0)" } ?? "") — `\(predicate)` decides")
      track("a goal check") { await self.evaluateGoal(nodeID, forcePredicate: true) }
      return
    }
    // A human at the shell is overriding, not reporting: only the loop's own report waits.
    if let senderID,
      holdCompletion(nodeID, LoopResolution(basis: .agentReported, detail: detail), from: senderID)
    {
      return
    }
    resolveNode(
      nodeID, succeeded: true, basis: senderID == nil ? .human : .agentReported,
      reason: senderID == nil ? "marked done from the shell" : "its session reported the goal met",
      detail: detail, sessionMayStillBeLive: true)
  }

  /// Holds a completion while loops this one created are unresolved; returns whether it
  /// held. A leader that reports done the moment its own turn ends would fire its edges
  /// with its workers' results still outstanding. The creator marking a child done is
  /// not held on the child's own children — that is the creator's call to make.
  private func holdCompletion(
    _ nodeID: UUID, _ completion: LoopResolution, from senderID: UUID? = nil
  ) -> Bool {
    if let senderID, senderID != nodeID { return false }
    let waitingOn = spawnedDescendants(of: nodeID).filter { !$0.isResolved }
    guard !waitingOn.isEmpty else { return false }
    let firstHold = graph.nodes[id: nodeID]?.pendingCompletion == nil
    graph.nodes[id: nodeID]?.pendingCompletion = completion
    if firstHold {
      recordMemory(
        nodeID,
        "\(completion.displayLine), held until the loops it created resolve: "
          + waitingOn.map(\.title).joined(separator: ", "))
    }
    return true
  }

  /// Applies every held completion whose loop's created loops have all resolved. Repeats
  /// because a leader resolving can release the leader that created it.
  private func releaseHeldCompletions() {
    var released = true
    while released {
      released = false
      for node in graph.nodes where !node.isResolved {
        guard let held = node.pendingCompletion else { continue }
        let created = spawnedDescendants(of: node.id)
        guard created.allSatisfy(\.isResolved) else { continue }
        graph.nodes[id: node.id]?.pendingCompletion = nil
        released = true
        // Done on top of failed work is not done: the leader decides what the failures
        // mean, and reports again. Any verdict it recorded before now no longer counts.
        let unsuccessful = created.filter { $0.state != .succeeded }
        guard unsuccessful.isEmpty else {
          graph.nodes[id: node.id]?.goalSetAt = Date()
          let list = unsuccessful.map { "\($0.title) (\($0.state))" }.joined(separator: ", ")
          recordMemory(
            node.id, "held completion discarded — not every loop it created succeeded: \(list)")
          pendingNudges.append(
            (
              node.id,
              "[graphcode] Your done report was not applied: \(list) did not succeed. "
                + "Handle that, then run `graphcode node done` again."
            ))
          continue
        }
        resolveNode(
          node.id, succeeded: true, basis: held.basis,
          reason: "the loops it created have all succeeded", detail: held.detail,
          sessionMayStillBeLive: true)
      }
    }
  }

  /// Hands a reopened loop its new goal exactly once. A live session takes it as a
  /// follow-up; an ended one is brought back first — a resumed conversation still needs the
  /// goal typed in, while a fresh launch already opens with it.
  private func deliverReopenedGoal(_ nodeID: UUID, prompt: String) async {
    if let pending = nodGoalNotifications[nodeID] { await pending.value }
    guard let node = graph.nodes[id: nodeID], !node.isResolved else {
      goalFollowUps.removeValue(forKey: nodeID)
      return
    }
    let path = graph.project.path
    // `unknown` skips the resume (no second agent beside a session that may be live) and
    // queues the goal like a live session's: it is typed once the session reads idle.
    if await sessionLiveness(of: node) == .absent {
      guard let onResumeSession else {
        ensureSession(node)
        goalFollowUps.removeValue(forKey: nodeID)
        return
      }
      guard await onResumeSession(node, path) else {
        goalFollowUps.removeValue(forKey: nodeID)
        return
      }
    }
    guard graph.nodes[id: nodeID]?.goal?.summary == node.goal?.summary else { return }
    let followUp = PendingFollowUp(
      id: UUID(), nodeID: nodeID, text: prompt, watchedPostID: nil, resumesIfAbsent: true)
    appendPendingFollowUp(followUp)
    goalFollowUps[nodeID] = followUp.id
    await drainAndBroadcast()
  }

  /// Opening a resolved loop whose session was ended brings its conversation back. Panes
  /// that wait for the daemon — every Codex goal loop, an unattended loop with nothing
  /// banked, a remote loop — would otherwise wait for a launch that never comes. The met
  /// goal is never issued again: a session that cannot be resumed opens on a note instead.
  private func resumeResolvedSession(_ nodeID: UUID) async {
    if let node = graph.nodes[id: nodeID], !node.isResolved {
      await ensureChatSession(node)
      if hasHeld(nodeID) { typeInTurn(nodeID) { await $0.typeHeld(nodeID, isAsked: true) } }
      return
    }
    guard var node = graph.nodes[id: nodeID], node.isResolved, node.loopType != .composite,
      let onResumeSession
    else { return }
    resolvedSessionsOpened[nodeID] = Date()
    let path = graph.project.path
    // Reconcile any in-session `/rename` from before the resolved session ended so
    // resuming with `--name` carries that title rather than overwriting it.
    if SessionNaming.isRampedOn, node.backend == .claudeCode,
      let current = onReadCurrentSessionTitle?(node, path)
        .flatMap(CLISessionBackendKind.sessionLabel),
      current != node.sessionTitle
    {
      let applied = onReadAppliedSessionTitle?(node.id)
      graph.nodes[id: node.id]?.sessionTitle = current
      if current != applied {
        renameNode(node.id, to: current)
        onSyncSessionTitle?(node.id, current)
        onRecordAppliedSessionTitle?(node.id, current)
      }
      if let updated = graph.nodes[id: node.id] { node = updated }
    }
    // Live: nothing to bring back. Unknown: nothing may be launched into a session that
    // may be running; opening the loop again asks again.
    switch await sessionLiveness(of: node) {
    case .absent: break
    case .unknown:
      noteDeferredOnUnknown(nodeID, "resuming this loop's session")
      return
    case .live: return
    }
    var quiet = node
    quiet.loopType = .sketch
    quiet.firstInstruction =
      node.state == .stopped
      ? "[graphcode] This loop was stopped and its session ended; the earlier conversation "
        + "could not be resumed. Wait for the human's question."
      : "[graphcode] This loop's goal was met and its session ended; the earlier conversation "
        + "could not be resumed. Wait for the human's question."
    _ = await onResumeSession(quiet, path)
    scheduleSessionEnd(nodeID)
  }

  /// A chat-surface loop (Nod) has no terminal pane whose attach would start its session,
  /// so opening it, or sending to it with nothing running, asks for one here. So does an
  /// attended terminal loop where panes only attach (`panesLaunchAttendedSessions`).
  /// Unattended loops already run; this starts the rest, and is a no-op while a session is
  /// alive.
  private func ensureChatSession(_ node: LoopNode) async {
    guard launchesWhenOpened(node), node.state != .stopped else { return }
    switch await sessionLiveness(of: node) {
    case .absent: ensureSession(node)
    case .unknown: noteDeferredOnUnknown(node.id, "starting this loop's session")
    case .live: return
    }
  }

  /// At most one note a minute per loop, so a session that stays unknown tells its user
  /// that work is being held and will be retried without the memory filling up on every
  /// open, send or poll.
  private func noteDeferredOnUnknown(_ nodeID: UUID, _ what: String) {
    let now = Date()
    if let last = unknownNotedAt[nodeID], now.timeIntervalSince(last) < 60 { return }
    unknownNotedAt[nodeID] = now
    recordMemory(
      nodeID,
      "zmx could not tell whether this loop's session is running — \(what) is held and will be retried"
    )
  }

  private var isRemoteProject: Bool {
    RemoteProjectLocation.parse(projectPath: effectPath) != nil
  }

  private func launchesWhenOpened(_ node: LoopNode) -> Bool {
    if node.backend.surface == .chat { return true }
    return !panesLaunchAttendedSessions && !node.runsUnattended && node.loopType != .composite
  }

  /// Arms the end of a resolved loop's session, after the grace the Settings choose — long
  /// enough for the resolution ask to be answered. No grace configured keeps it.
  private func scheduleSessionEnd(_ nodeID: UUID, confirming: Bool = false) {
    guard subGraphDepth == 0, onEndSession != nil, let grace = onResolvedSessionGrace?() else {
      return
    }
    let wait = confirming ? min(grace, Self.sessionEndConfirmation) : grace
    resolvedSessionEnders[nodeID]?.cancel()
    resolvedSessionEnders[nodeID] = once(after: wait, "a finished session being ended") {
      await $0.endResolvedSession(nodeID)
    }
  }

  static let sessionEndConfirmation: Duration = .seconds(60)

  /// Ends a resolved loop's session only on affirmative evidence that nobody is using it:
  /// a reported (not guessed) idle, no terminal attached, and the same again a short while
  /// later — one idle reading can be the gap between a human's question and the answer.
  /// Anything less — unknown, busy, attached — waits another grace. Called by the scheduled
  /// end, and directly by tests.
  public func endResolvedSession(_ nodeID: UUID) async {
    resolvedSessionEnders[nodeID] = nil
    guard let node = graph.nodes[id: nodeID], node.isResolved, let onEndSession else { return }
    let reading = await presenceReading(of: node)
    if reading?.presence == .absent {
      sessionEndCandidates.remove(nodeID)
      return
    }
    var quiet = reading?.presence == .idle && reading?.confidence != .heuristic
    // Copilot reads the same after a finished turn as at an open question; its log knows.
    let asksLog =
      node.backend == .copilotCLI
      && (reading?.presence == .awaitingInput || reading?.presence == .idle)
    if quiet || asksLog, let onAttachedClients {
      quiet = await onAttachedClients(node, graph.project.path) == 0
    }
    if quiet, asksLog {
      quiet = await onRestsAtPrompt?(node, graph.project.path) == true
    }
    guard quiet, graph.nodes[id: nodeID]?.isResolved == true else {
      sessionEndCandidates.remove(nodeID)
      scheduleSessionEnd(nodeID)
      return
    }
    guard sessionEndCandidates.contains(nodeID) else {
      sessionEndCandidates.insert(nodeID)
      scheduleSessionEnd(nodeID, confirming: true)
      return
    }
    sessionEndCandidates.remove(nodeID)
    sessionsBeingEnded.insert(nodeID)
    let ended = await onEndSession(node, graph.project.path)
    sessionsBeingEnded.remove(nodeID)
    if ended {
      recordMemory(
        nodeID,
        node.state == .stopped
          ? "session ended after stopping — transcript kept; opening the loop resumes it"
          : "session ended after resolving — transcript kept; opening the loop resumes it")
    }
  }

  /// Replaces a node's playbook — `graphcode node refine`. Refusals are said out loud
  /// because the author will *work from* this document next wake: a refinement that
  /// silently didn't land is a loop following a playbook it believes it replaced.
  ///
  /// Note what is deliberately *not* guarded: a loop refining itself. Self-refinement
  /// is the feature — the verifier-stays-outside rule protects the stop condition
  /// (goal, predicate, budget), and the playbook is method, not verdict.
  private func refineNode(_ nodeID: UUID, text: String, from senderID: UUID?) {
    guard graph.nodes[id: nodeID] != nil else {
      announceError("playbook not refined: no loop \(nodeID) in this graph")
      return
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      announceError("playbook not refined: empty text — to undo, use node refine --rollback")
      return
    }
    guard trimmed.utf8.count <= NodeMemory.maxPlaybookBytes else {
      announceError(
        "playbook not refined: \(trimmed.utf8.count) bytes is over the "
          + "\(NodeMemory.maxPlaybookBytes)-byte bound — a playbook is distilled method, "
          + "not a transcript; move history to node memo instead")
      return
    }
    guard let onRefinePlaybook, onRefinePlaybook(nodeID, trimmed) else {
      announceError("playbook not refined: the write failed")
      return
    }
    let sender = senderID.flatMap { $0 == nodeID ? nil : graph.nodes[id: $0]?.title }
    recordMemory(
      nodeID,
      "playbook refined\(sender.map { " by \($0)" } ?? "") (\(trimmed.utf8.count) bytes) "
        + "— next wake works from the new version")
  }

  /// Restores the playbook's previous version — the undo half of `refineNode`.
  private func rollbackRefinement(_ nodeID: UUID, from senderID: UUID?) {
    guard graph.nodes[id: nodeID] != nil else {
      announceError("playbook not rolled back: no loop \(nodeID) in this graph")
      return
    }
    guard let onRollbackPlaybook, onRollbackPlaybook(nodeID) else {
      announceError("playbook not rolled back: no earlier version to restore")
      return
    }
    let sender = senderID.flatMap { $0 == nodeID ? nil : graph.nodes[id: $0]?.title }
    recordMemory(nodeID, "playbook rolled back\(sender.map { " by \($0)" } ?? "")")
  }

  // MARK: - Mailroom

  /// Whether the Mailroom is on, asked fresh at every gate with the refusal said out
  /// loud — the export precedent: a beta-ramped feature a loop reaches for while the
  /// ramp has it off must answer with the way to turn it on, because the sender cannot
  /// tell a silent no-op from a board nobody read.
  private func mailroomIsOn() -> Bool { onMailroomEnabled?() == true }

  /// Drops a note onto the shared board. Unaddressed by design: there is no target
  /// id, no edge, no delivery guarantee to any *specific* loop — the post lands on
  /// the graph, watchers get their best-effort ding, and every future reader finds
  /// it with one `mail inbox`.
  private func mailroomPost(text: String, topic: String?, from senderID: UUID?) async {
    guard mailroomIsOn() else {
      announceError(
        "the Mailroom is off — enable Mailroom in Settings "
          + GraphcodeSettingsStore.place(of: "mailroomEnabled"))
      return
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      announceError("mail post refused: empty note")
      return
    }
    guard trimmed.utf8.count <= MailroomPost.maxBodyBytes else {
      announceError(
        "mail post refused: \(trimmed.utf8.count) bytes is over the "
          + "\(MailroomPost.maxBodyBytes)-byte bound — a post is a note to a peer, not "
          + "a document; put the document in the repo and post the path")
      return
    }
    let trimmedTopic =
      topic.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      ?? Optional<String>.none
    if let trimmedTopic, trimmedTopic.isEmpty {
      announceError("mail post refused: an empty topic is no topic — omit it")
      return
    }
    guard trimmedTopic?.utf8.count ?? 0 <= MailroomPost.maxTopicBytes else {
      announceError(
        "mail post refused: topic over \(MailroomPost.maxTopicBytes) bytes")
      return
    }
    // A foreign loop's id (a sender from another graph, addressing this board
    // directly) is kept honestly but never reads as a member: attribution says
    // "outside" so no reader takes its post for a peer's.
    let author: String
    if let senderID, let title = graph.nodes[id: senderID]?.title {
      author = title
    } else {
      author = senderID == nil ? "a human" : "an outside loop"
    }
    let post = MailroomPost(
      id: Mailroom.nextID(after: graph.mailroom), at: Date(), authorID: senderID,
      author: author, topic: trimmedTopic, body: trimmed)
    graph.mailroom = Mailroom.pruned(graph.mailroom + [post])
    if subGraphDepth == 0 { RelayApplication.current?.posted(post) }
    if RelayApplication.current == nil, onSave != nil { unsavedPost = post.id }
    markRelayed()
    // The author's own log keeps a line — their next pass should know what they
    // already told the board, so it doesn't re-announce it.
    if let senderID, graph.nodes[id: senderID] != nil {
      recordMemory(
        senderID, "mailroom: posted #\(post.id)\(topicSuffix(post)) — \(post.body)")
    }
    // Nothing is awaited between the post and this: another command that saves in between
    // would take the failure with it. And no watcher hears of a post that can still be lost.
    if RelayApplication.current == nil, await !savePosts() {
      announceError(
        "posted, but not saved to disk: the note may be lost if graphcoded restarts")
    }
    await wakeMailroomWatchers(about: post)
  }

  /// The mailbox's ring. Every watcher whose subscription matches hears the post the
  /// way a `--follow-up` message arrives — typed into a live idle session, queued for
  /// one mid-turn, staged to memory otherwise — by riding `deliverAdHocMessage`, so
  /// the delivery rules and their staging guarantees are this store's, learned once.
  /// The sender id stays `nil` on purpose: the wake names the *post's* author in its
  /// text, and a watcher reading it later must not mistake the ding for the mail.
  private func wakeMailroomWatchers(about post: MailroomPost) async {
    for node in graph.nodes where node.id != post.authorID {
      guard let watch = node.mailroomWatch, watch.matches(post.topic) else { continue }
      let preview =
        post.body.utf8.count > 140
        ? String(post.body.prefix(140)) + "…" : post.body
      let nudge =
        "mailroom — new post #\(post.id)\(topicSuffix(post)) from \(post.author): "
        + "\(preview) — read it with: graphcode mail inbox \(effectPath)"
      await deliverAdHocMessage(
        to: node.id, text: nudge, from: nil, followUp: true, mirror: false,
        watchedPostID: post.id)
    }
  }

  private func topicSuffix(_ post: MailroomPost) -> String {
    post.topic.map { " (\($0))" } ?? ""
  }

  /// Writes a shared communication onto the mailroom — the durable record the
  /// board keeps of everything the graph's loops said to each other. Silent by
  /// design: the communication already reached its target (or is waiting in staged
  /// memory to), so mirroring must not ring the watchers, or a busy graph would have
  /// every direct message waking every listener on top of its real delivery.
  /// Gated like every board write; body carries the target so a reader can tell a
  /// note to the room from a note to a peer. Always a `.letter`, which is what keeps
  /// a talkative graph inside its own budget instead of evicting the notes.
  ///
  /// `wasWritten` is the other half, and the caller is the only one who knows it: the
  /// text of a `node send` is a loop talking, while "Author finished." is the board
  /// noticing that an edge fired. Only the first belongs in front of a reader.
  private func recordMailroomCommunication(
    from senderID: UUID?, to addressee: String, text: String, topic: String,
    wasWritten: Bool
  ) {
    guard onMailroomEnabled?() == true else { return }
    let sender = senderID.flatMap(senderTitle) ?? "a human"
    var body = "@\(addressee): \(text)"
    if body.utf8.count > MailroomPost.maxBodyBytes {
      // Room for the ellipsis itself, or the "1024-byte bound" would be 1026 in the
      // worst case.
      while body.utf8.count > MailroomPost.maxBodyBytes - 3 { body.removeLast() }
      body.append("…")
    }
    let post = MailroomPost(
      id: Mailroom.nextID(after: graph.mailroom), at: Date(), authorID: senderID,
      author: sender, topic: topic, body: body, kind: .letter, wasWritten: wasWritten)
    graph.mailroom = Mailroom.pruned(graph.mailroom + [post])
    if subGraphDepth == 0 { RelayApplication.current?.posted(post) }
  }

  /// Why a mailbox request was refused — the daemon's wording, for the asking
  /// connection alone rather than every client (`announceError` broadcasts).
  public struct MailboxRefusal: Error, Equatable {
    public let message: String
  }

  /// The room as a client asked for it — the read half of every mail verb, and the
  /// only way posts leave the daemon now that `.graphChanged` carries their digest
  /// instead (issue #288). Reading is not gated on the room being on — it never was,
  /// and a room switched off still shows what was said while it was on.
  ///
  /// With `advanceCursor`, also the acknowledgement: the reader's cursor moves to the
  /// highest post in the answer, in the same actor turn the answer was drawn — so no
  /// post can land between the read and the mark and be marked read unseen, and a
  /// page that stops short (`Mailroom.inboxPageSize`) leaves the rest unread for the
  /// next request. Persisted, never broadcast: a cursor is the reader's alone, and the
  /// next snapshot anything else causes carries it anyway.
  public func mailbox(_ query: MailboxQuery) throws -> Mailbox {
    let mailbox = Mailroom.serve(query, from: graph.mailroom) {
      graph.nodes[id: $0]?.lastMailroomRead
    }
    guard query.advanceCursor == true, case .unread(let readerID) = query.selection else {
      return mailbox
    }
    // A searched answer skips unread posts, and a cursor only moves through mail that
    // was handed over — `highestDeliveredID` already stops at the first miss, but the
    // pair is refused outright so no caller can lean on remembering that.
    guard query.search?.isEmpty ?? true else {
      throw MailboxRefusal(
        message: "a searched inbox cannot move the cursor — search with `mail list`, or "
          + "read the inbox unsearched")
    }
    guard mailroomIsOn() else {
      throw MailboxRefusal(
        message: "the Mailroom is off — enable Mailroom in Settings "
          + GraphcodeSettingsStore.place(of: "mailroomEnabled"))
    }
    guard graph.nodes[id: readerID] != nil else {
      throw MailboxRefusal(
        message: "mail inbox needs a loop identity — run it from a loop's session "
          + "($ZMX_SESSION); a human reading the board needs no cursor")
    }
    // Never moves backward, and never past what was handed over.
    let current = graph.nodes[id: readerID]?.lastMailroomRead ?? 0
    let delivered = mailbox.highestDeliveredID ?? current
    guard delivered > current else { return mailbox }
    guard !isRetired else {
      throw MailboxRefusal(message: "The project is changing its owner. Try again.")
    }
    graph.nodes[id: readerID]?.lastMailroomRead = delivered
    persistGraph()
    return mailbox
  }

  /// What `GraphCommand.mailroomInbox` does now: nothing to the cursor, and says why.
  ///
  /// This was "advance to the newest post" — the acknowledgement half of a `mail inbox`
  /// that read the posts off its snapshot. Snapshots no longer carry posts, so the one
  /// client still sending this is a CLI older than the daemon, which has just printed
  /// "no unread posts" off an empty snapshot and would now have its cursor moved past
  /// mail it never saw — permanently, upgrade or not. A cursor moves only through mail
  /// that was handed over, so the old command is refused loudly and the new one
  /// (`MailboxQuery.advanceCursor`) is the only thing that moves it.
  private func legacyInboxRefusal() -> String {
    return
      "this graphcode CLI predates the daemon's mailbox — nothing was marked read. "
      + "Upgrade graphcode (the app installs it beside graphcoded) and run the "
      + "inbox again"
  }

  /// Subscribes or unsubscribes the calling loop. Recorded to the loop's memory so a
  /// relaunched session knows it is the project's watcher — the subscription lives on
  /// the node, but knowing *why* it is set is the session's to inherit.
  private func mailroomWatch(on: Bool, topic: String?, from watcherID: UUID?) {
    guard mailroomIsOn() else {
      announceError(
        "the Mailroom is off — enable Mailroom in Settings "
          + GraphcodeSettingsStore.place(of: "mailroomEnabled"))
      return
    }
    guard let watcherID, graph.nodes[id: watcherID] != nil else {
      announceError(
        "mail watch needs a loop identity — run it from a loop's session "
          + "($ZMX_SESSION); the watcher is the loop the mail is delivered to")
      return
    }
    if on {
      let trimmed =
        topic.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        ?? Optional<String>.none
      if let trimmed, trimmed.isEmpty {
        announceError("mail watch refused: an empty topic is no topic — omit it")
        return
      }
      let watch = MailroomWatch(topic: trimmed)
      graph.nodes[id: watcherID]?.mailroomWatch = watch
      // Re-scoping is `--off` for the topic being left: a watch is one subscription, so
      // the wakes staged under the old topic are for posts this loop is no longer
      // asking about and arriving minutes later is the same defect turning the watch
      // off had (issue #304). A wake that still matches the new scope stays queued, and
      // a peer's `--follow-up` message is not a wake and is untouched.
      pendingFollowUps.removeAll { pending in
        guard pending.nodeID == watcherID, let postID = pending.watchedPostID else { return false }
        guard let post = graph.mailroom.first(where: { $0.id == postID }) else { return true }
        return !watch.matches(post.topic)
      }
      syncFollowUpPoller()
      recordMemory(
        watcherID, "mailroom: now watching \(trimmed.map { "'\($0)'" } ?? "all posts")")
    } else {
      // Idempotent, not an error: "stop watching" when nothing is watched is the
      // state the caller asked for, and an off state arriving twice is harmless in a
      // way a refusal isn't — the second call would be an agent retrying in a loop.
      if graph.nodes[id: watcherID]?.mailroomWatch != nil {
        recordMemory(watcherID, "mailroom: stopped watching")
      }
      graph.nodes[id: watcherID]?.mailroomWatch = nil
      // What `--off` is for: the wakes already staged for this watcher go with the
      // watch. A peer's `--follow-up` message to the same loop is not a wake and stays.
      pendingFollowUps.removeAll { $0.nodeID == watcherID && $0.watchedPostID != nil }
      syncFollowUpPoller()
    }
  }

  // MARK: - Import

  /// Splices an export bundle's loops into this graph — the daemon half of
  /// `graphcode node import` and the canvas's Import Loops…, with the merge itself in
  /// `GraphImportPlanner` so it stays testable without a store.
  ///
  /// Memory restoration goes through `recordMemory` like every other episode record,
  /// which is what keeps this store unaware of where memory lives on disk. Entries
  /// arrive already timestamped from their source loop; re-stamping on append is fine
  /// because the original line, timestamp included, is the entry's text.
  private func importNodes(_ request: GraphImportRequest) {
    switch prepareImport(request) {
    case .accepted(let plan):
      commitImportGraph(plan)
      applyImportEffects(request, plan: plan)
    case .rejected(let message):
      announceError(message)
    }
  }

  private enum PreparedImport {
    case accepted(GraphImportPlanner.Plan)
    case rejected(String)
  }

  private func prepareImport(_ request: GraphImportRequest) -> PreparedImport {
    let arriving = request.snapshot.nodes.filter { !$0.isResolved }.count
    let unfinished = unfinishedLoops
    guard arriving == 0 || unfinished + arriving <= Self.maxUnfinishedLoops else {
      return .rejected(
        "import refused: \(arriving) arriving unfinished loops would exceed this graph's limit "
          + "of \(Self.maxUnfinishedLoops) (currently \(unfinished)). "
          + "Stop or remove some first; finished loops do not count")
    }
    if let parent = request.asChildOf, graph.nodes[id: parent] == nil {
      return .rejected("import refused: no loop \(parent) in this graph to import under")
    }
    if let refusal = NodAvailability.placeRefusal(
      of: request.snapshot, forProjectAt: effectPath)
    {
      return .rejected("import refused: \(refusal.sentence)")
    }
    guard let plan = GraphImportPlanner.merge(request, into: graph) else {
      return .rejected("import refused: the bundle contains no loops")
    }
    return .accepted(plan)
  }

  private func commitImportGraph(_ plan: GraphImportPlanner.Plan) {
    graph = plan.mergedGraph
    // An imported loop's cursor describes the board it came from. On this board it is
    // worse than meaningless: until this graph's ids overtake that number, sync keeps
    // reporting nothing new — mail that exists and is never shown. A fresh identity
    // starts with no reading history; the watch subscription is a preference and
    // travels as one.
    for newID in plan.idMapping.values {
      graph.nodes[id: newID]?.lastMailroomRead = nil
    }
  }

  private func applyImportEffects(_ request: GraphImportRequest, plan: GraphImportPlanner.Plan) {
    for (oldID, entries) in request.memoryByNodeID {
      guard let newID = plan.idMapping[oldID] else { continue }
      for entry in entries {
        recordMemory(newID, entry)
      }
      recordMemory(newID, "imported into \(effectPath) with a fresh identity")
    }
    // What creation gives an unattended loop, import gives it too: a session, its goal
    // poller, its heartbeat, and a state that says so. Landing everything `.idle` and
    // starting nothing read as "dormant until opened", but wasn't: every ensure path
    // treats an unresolved unattended node as one that should be alive, so on a remote
    // project the liveness sweep started imported loops within a minute anyway — with
    // no poller to ever resolve them, a card still claiming IDLE, and a pane that
    // could only say "waiting for graphcoded". Sub-graph imports stay template-idle
    // the same way created ones do: the child store's ensure hook is deliberately nil,
    // and piloting is what starts those.
    for newID in plan.idMapping.values {
      guard let node = graph.nodes[id: newID], node.runsUnattended, !node.isResolved
      else { continue }
      if subGraphDepth == 0 { setNodeState(newID, .running) }
      ensureSession(node)
      if node.loopType == .goalBased { armGoalPoller(for: node) }
      armHeartbeat(for: node)
    }
  }

  // MARK: - Deletion

  /// Removing a node also removes every edge touching it — a dangling edge whose
  /// endpoint no longer exists would render as a line to nowhere and, worse, keep its
  /// target blocked on a handoff that can never arrive. Downstream targets are
  /// re-evaluated afterwards for exactly that reason.
  private func deleteNode(_ nodeID: UUID) {
    guard let node = graph.nodes[id: nodeID] else { return }
    // Children go with the parent: deleting a coordinator must not strand the workers
    // it fanned out, still running against a plan nobody owns anymore. Custody comes
    // from `createdBy`, never from edges — a drawn handoff to a peer is a
    // relationship, not ownership, and stays out of the blast radius.
    for child in spawnedDescendants(of: nodeID) {
      removeSingleNode(child)
    }
    removeSingleNode(node)
  }

  private func removeSingleNode(_ node: LoopNode) {
    let downstream = Set(graph.edges.filter { $0.from == node.id }.map(\.to))
    graph.edges.removeAll { $0.from == node.id || $0.to == node.id }
    graph.nodes.remove(id: node.id)
    heldTries.removeValue(forKey: node.id)?.next?.cancel()
    savedSends.filter { $0.nodeID == node.id && heldSends.contains($0.id) }.forEach(forgetHeld)
    cancelGoalPoller(node.id)
    cancelHeartbeat(node.id)
    cancelTitleLaunchHold(for: node.id)
    // The summary reader keeps one modification date per node so a quiet transcript costs
    // a `stat` and no read; a deleted loop should not keep one for the life of the daemon.
    let deletedID = node.id
    Task {
      await TranscriptFreshness.shared.forget(deletedID)
      await TranscriptFreshness.titles.forget(deletedID)
      NodSessionLog.forget(deletedID)
    }
    onRemoveSessionTitle?(deletedID)
    for targetID in downstream {
      unblockIfStillIdle(targetID)
    }

    // The graph was the only handle on a detached session; dropping the node without
    // this would leave a `claude` running with nothing in the UI pointing at it. Its
    // memory goes the same way — a log for a loop that no longer exists is litter.
    terminateSession(node)
    onRemoveMemory?(node.id)
    // Its mailroom posts stay, with the handle to their author taken off them.
    // Deleting the loop was never meant to retract what it *told other loops*: a note
    // on the board is addressed to whoever comes next, peers may already have acted on
    // it, and a board that un-says things is not a board. What the delete does take is
    // the id — nothing should be able to address a loop that no longer exists — and
    // the byline says plainly that the author is gone.
    for post in graph.mailroom where post.authorID == node.id {
      guard let index = graph.mailroom.firstIndex(where: { $0.id == post.id }) else {
        continue
      }
      graph.mailroom[index] = post.withAuthorDeleted()
    }

    // A composite's workers live in its sub-graph, on this node rather than in
    // `graph.nodes` — the same blind spot `requestStop` covers when stopping, and the
    // sessions `pilotComposite` and `spawnInstance` started for them are just as real.
    // Killed rather than asked, unlike a stop: the nodes cease to exist with their
    // parent, so there is nothing left for a polite stop request to resolve. Their
    // recurrence is cancelled here too — the pollers and heartbeats live on the
    // project store keyed by the workers' own ids, and a deleted loop must not keep
    // being polled.
    for worker in node.subGraph?.nodesAtAnyDepth ?? [] {
      terminateSession(worker)
      onRemoveMemory?(worker.id)
      onRemoveSessionTitle?(worker.id)
      cancelGoalPoller(worker.id)
      cancelHeartbeat(worker.id)
    }
  }

  /// The fan-out descendants of a node — the loops it created, theirs, and so on,
  /// walked through `LoopNode.createdBy`.
  private func spawnedDescendants(of nodeID: UUID) -> [LoopNode] {
    var found: [LoopNode] = []
    var queue = [nodeID]
    var visited: Set<UUID> = [nodeID]
    while let current = queue.popLast() {
      for node in graph.nodes
      where node.createdBy == current && visited.insert(node.id).inserted {
        found.append(node)
        queue.append(node.id)
      }
    }
    return found
  }

  /// The stop/kill affordance from docs/05-orchestrator.md#monitoring-surface — "a
  /// proactive routine runs until you turn it off", so there has to be an off.
  ///
  /// Downstream edges fire as if the loop failed. Not because stopping *is* a failure,
  /// but because the alternative is every node waiting on this one sitting blocked
  /// forever with no way to proceed — the same reasoning as a stall.
  private func stopNode(_ nodeID: UUID) async {
    guard let node = graph.nodes[id: nodeID], !node.isResolved else { return }
    cancelTitleLaunchHold(for: nodeID)
    await requestStop(of: node, reason: "stopped by request")

    // A stopped coordinator must not leave the workers it fanned out running headless.
    // Custody (`createdBy`), not edges: stopping one side of a drawn maker→critic pair
    // must not stop the other. Already-resolved children are left as they ended.
    for child in spawnedDescendants(of: nodeID) where !child.isResolved {
      await requestStop(of: child, reason: "stopped with \(node.title), which created this loop")
    }
  }

  /// Kills a loop's session and brings it back on the same transcript — see
  /// `GraphCommand.restartNode`. A resolved loop has no session worth bringing back and
  /// a stopped one was told to stay down, so both are refused rather than revived — except
  /// a loop stopped for a missing CLI, which nobody told to stay down and whose restart
  /// is exactly what its dialog asks the human for once the CLI is installed.
  private func restartNode(_ nodeID: UUID, from connectionID: UUID?) async {
    guard let node = graph.nodes[id: nodeID] else {
      await refuse("no loop \(nodeID) in this graph", to: connectionID)
      return
    }
    if node.state == .stopped, let failure = node.launchFailure {
      relaunchAfterMissingProvider(node, failure)
      return
    }
    guard !node.isResolved else {
      let isStopped = node.state == .stopped
      await refuse(
        "\(node.title) \(isStopped ? "was stopped" : "has finished") — there is no session to restart",
        to: connectionID)
      return
    }
    if node.loopType == .composite {
      await runInSubGraph(nodeID, .restartSessions, broadcastErrors: false)
      return
    }
    if await renewal.isRenewing(nodeID) { return }
    await restart([node])
  }

  private func noteRestart(_ nodeID: UUID) {
    graph.nodes[id: nodeID]?.sessionRestarts += 1
    recentRestarts[nodeID] = Date()
    recordMemory(nodeID, "session restarted in place, resumed from its transcript")
  }

  @discardableResult
  private func renewChat(_ node: LoopNode, because reason: NodRenewal.Reason) async -> Bool {
    guard node.backend == .nod, let onRestartSession else { return false }
    let path = effectPath
    return await renewal.renew(node, projectPath: path, because: reason) {
      guard await onRestartSession(node, path) else { return false }
      await self.noteRestart(node.id)
      return true
    }
  }

  /// One at most, so an update does not start every chat at once.
  func renewNextChat() async -> Bool {
    for node in graph.nodes where await renewChat(node, because: .update) {
      await broadcast()
      return true
    }
    return false
  }

  private func restartSessions() async {
    let live = graph.nodes.filter { !$0.isResolved }
    for composite in live where composite.loopType == .composite {
      await runInSubGraph(composite.id, .restartSessions, broadcastErrors: false)
    }
    let loops: [LoopNode] = live.filter { $0.loopType != .composite }
    await restart(loops, asleep: await chatsAsleep(among: loops))
  }

  /// Chats that nothing runs behind. Restarting every session is no reason to start them.
  private func chatsAsleep(among nodes: [LoopNode]) async -> Set<UUID> {
    var asleep: Set<UUID> = []
    for node in nodes where node.backend == .nod && !node.runsUnattended {
      if await sessionLiveness(of: node) == .absent { asleep.insert(node.id) }
    }
    return asleep
  }

  /// The kills run concurrently: each one waits on `zmx` to confirm a death, and a dozen
  /// loops in sequence would hold this actor for as long as their kills add up to. The
  /// bump is written only for a confirmed kill — it is the app's cue to reattach, and a
  /// pane reattached to a session that would not die reads the eventual exit as the
  /// loop resolving.
  private func restart(_ nodes: [LoopNode], asleep: Set<UUID> = []) async {
    guard let onRestartSession else { return }
    let path = effectPath
    let confirmed = await withTaskGroup(of: (UUID, Bool).self) { group in
      for node in nodes where !asleep.contains(node.id) {
        group.addTask { (node.id, await onRestartSession(node, path)) }
      }
      var results: [UUID: Bool] = [:]
      for await (id, died) in group { results[id] = died }
      return results
    }
    for node in nodes {
      if asleep.contains(node.id) {
        graph.nodes[id: node.id]?.sessionRestarts += 1
      } else if confirmed[node.id] == true {
        noteRestart(node.id)
      } else {
        announceError("could not restart \(node.title): its session did not die")
      }
    }
  }

  /// Stops one loop: the session is *asked* to stop rather than killed.
  ///
  /// Killing the PTY took the whole agent with it — the transcript, the scrollback, and
  /// any chance of asking the loop where it got to — for what is meant to be the
  /// reversible verb (delete is the irreversible one). Worse, the cadence a loop runs on
  /// generally lives outside its PTY: a cron entry or a scheduled wakeup it created
  /// survives the kill and keeps firing against a loop the graph shows as stopped. Only
  /// the loop can cancel those, so it has to be told rather than shot.
  ///
  /// The kill stays as the fallback for a session that cannot be spoken to at all — not
  /// live, or a backend that takes no mid-session input. "Stopped" has to mean stopped,
  /// and a request nobody received would leave the loop running.
  private func requestStop(of node: LoopNode, reason: String) async {
    // A composite's workers are its sub-graph's, and those nodes live on this one rather
    // than in `graph.nodes` — so the custody walk in `stopNode` cannot see them, and
    // without this the sessions `pilotComposite` and `spawnInstance` started for them
    // keep running under a node that reads stopped. Recursion comes free: the sub-graph
    // is driven by a real `GraphStore`, so a nested composite gets the same treatment.
    //
    // Descended *before* this node's own state is written, because the roll-up that
    // every sub-graph command ends with would otherwise land on top of the `.stopped`
    // set below — a graph whose nodes have all stopped aggregates to `.idle`.
    if node.loopType == .composite, let subGraph = node.subGraph {
      for child in subGraph.nodes where !child.isResolved {
        await runInSubGraph(
          node.id, .stopNode(child.id), broadcastErrors: false)
      }
    }

    // Asked before the state changes: `MessageBus.deliverability` reads that state, and a
    // node already marked `.stopped` reads as unreachable — which would fall straight
    // through to the kill this exists to avoid.
    var asked = false
    var undecided = false
    var maybeAsked = false
    if MessageBus.deliverability(to: node) == nil {
      switch await deliverToSession(node, MessageBus.stopRequest) {
      case .delivered: asked = true
      case .maybe: maybeAsked = true
      case .deferredUnknown: undecided = true
      case .failed: break
      }
    }
    setNodeState(node.id, .stopped)
    graph.nodes[id: node.id]?.pendingCompletion = nil
    cancelGoalPoller(node.id)
    // The experiment's clean-stop dividend: a heartbeat loop's cadence dies here, with
    // the timer — no typed request needed for a schedule the agent never owned.
    cancelHeartbeat(node.id)
    // Only a session shown to be unreachable is killed. One zmx could not classify is left
    // alone and the memo says so: killing it would end a session that may be running.
    recordMemory(
      node.id,
      asked
        ? "\(reason) — its session was asked to stop looping"
        : maybeAsked
          ? "\(reason) — its session was asked to stop looping, but may not have got the "
            + "request"
          : undecided
            ? "\(reason) — zmx could not tell whether its session is running, so it was not "
              + "killed or asked to stop"
            : "\(reason) — its session could not be reached, so it was killed")
    sessionEndCandidates.remove(node.id)
    if !asked && !undecided && !maybeAsked {
      terminateSession(node)
    } else {
      scheduleSessionEnd(node.id)
    }
    fireOutgoingEdges(from: node.id, sourceSucceeded: false)
  }

  private func deleteEdge(_ edgeID: UUID) {
    guard let edge = graph.edges[id: edgeID] else { return }
    graph.edges.remove(id: edgeID)
    unblockIfStillIdle(edge.to)
  }

  // MARK: - Resolution + automatic edge firing

  /// What is known about the node's local session — the three-way form every decision that
  /// would launch, kill, resolve or forget on a `false` uses. Without an
  /// `onSessionLiveness` it is derived from `onSessionAlive` (live or absent, never
  /// unknown); with neither, absent, which is what `onSessionAlive?(…) == true` was.
  private func sessionLiveness(of node: LoopNode) async -> SessionLiveness {
    let path = effectPath
    if let onSessionLiveness {
      let read = onSessionLiveness
      return await withDeadline(livenessDeadline) { await read(node, path) } ?? .unknown
    }
    return await onSessionAlive?(node, path) == true ? .live : .absent
  }

  /// Whether a resolution reported by a *surface* may be believed. Always, for a local
  /// project: the surface owned the process, and its exit is the fact being recorded.
  ///
  /// For a remote project the surface only ever held an ssh attach to a session that
  /// lives on the other machine, and its exit is a claim relayed over the very link
  /// whose failure is being handled — an interrupted dial closes the pane with the
  /// session running fine. So the session itself is asked first, and resolution — which
  /// fires outgoing edges and is irreversible — proceeds only on a confirmed `.absent`:
  /// ssh answered, no such session. Both a live session and an unreachable host refuse
  /// it; the presence poll keeps the card honest either way, and reopening the loop
  /// reattaches. The one probe (bounded by ssh's own ConnectTimeout) is deliberately
  /// not retried: this actor serializes a project's commands, and a resolution can
  /// simply arrive again once the link is back. Every refusal is written to the node's
  /// memory, so a state nobody expected can be traced to the report that caused it.
  private func sessionPermitsResolution(_ nodeID: UUID, succeeded: Bool) async -> Bool {
    guard let node = graph.nodes[id: nodeID], !node.isResolved else { return true }
    // An agent the launch shell could not find exits at once, which a pane reports exactly
    // like an agent that finished — the loop resolved SUCCEEDED having never run. Asked
    // before the restart grace, because a restart whose CLI is still missing exits in it.
    if succeeded, let onFindMissingProvider,
      let failure = await onFindMissingProvider(node, graph.project.path)
    {
      stopForMissingProvider(nodeID, failure)
      return false
    }
    let report =
      "surface reported its pane "
      + (succeeded ? "finished" : "closed with its process still running")
    // The restart's own kill: the pane that watched it die reports an exit that
    // means nothing about the work. Every restarted loop showed FAILED or SUCCEEDED
    // for exactly this reason before the grace existed.
    if let restarted = recentRestarts[nodeID],
      Date().timeIntervalSince(restarted) < Self.restartResolutionGrace
    {
      let seconds = Int(Date().timeIntervalSince(restarted))
      recordMemory(
        nodeID, "\(report) \(seconds)s after a restart — the restart's own kill, not resolved")
      return false
    }
    if RemoteProjectLocation.parse(projectPath: effectPath) != nil {
      guard let reading = await presenceReading(of: node) else { return true }
      if reading.presence == .absent { return true }
      recordMemory(
        nodeID,
        "\(report), but the remote session was "
          + "\(reading.presence == .unknown ? "unreachable" : "still live") — not resolved")
      return false
    }
    // A pane closing is not the loop finishing: ⌘W in a running agent pane (Ghostty's
    // own close binding, live whenever the app's Close Tab item is disabled) marked the
    // loop failed while its session carried on headless.
    switch await sessionLiveness(of: node) {
    case .live:
      recordMemory(nodeID, "\(report), but the session is still live — not resolved")
      return false
    case .unknown:
      // Resolution is irreversible and fires edges: it needs a session shown to be gone.
      recordMemory(
        nodeID, "\(report), but zmx could not tell whether the session is running — not resolved")
      return false
    case .absent:
      guard await onSessionCrashed?(nodeID) == true else { return true }
      recordMemory(nodeID, "\(report), because its session crashed — not resolved")
      return false
    }
  }

  /// `sessionMayStillBeLive` is true only for predicate-driven resolutions: the goal
  /// poller proved the goal met while the session runs on, which is the one moment an
  /// agent is both finished and present. The other resolution paths
  /// (`nodeCheckApproved`, composite roll-up) fire *because* the session ended, so
  /// there is nobody left to speak to.
  ///
  /// A verdict resolves once. A verdict re-read on the next poll is ignored, and a stale
  /// surface report cannot overturn a verdict already recorded — either would fire the
  /// loop's edges again. Surface reports over surface reports keep their old behaviour:
  /// a turn-based loop's check is approved once per pass.
  private func resolveNode(
    _ nodeID: UUID, succeeded: Bool, basis: LoopResolution.Basis, reason: String,
    detail: String? = nil, sessionMayStillBeLive: Bool = false
  ) {
    guard let node = graph.nodes[id: nodeID] else { return }
    if node.isResolved, basis.isVerdict || node.resolution?.basis.isVerdict == true { return }
    setNodeState(nodeID, succeeded ? .succeeded : .failed)
    graph.nodes[id: nodeID]?.resolution = LoopResolution(basis: basis, detail: detail)
    cancelGoalPoller(nodeID)
    if succeeded, basis != .nativeGoal, node.backend == .nod, node.loopType == .goalBased,
      !isRemoteProject, let onNodGoalDone
    {
      let resolvedNode = graph.nodes[id: nodeID] ?? node
      let projectPath = effectPath
      notifyNodGoal(nodeID) {
        await onNodGoalDone(resolvedNode, projectPath)
      }
    }
    recordMemory(nodeID, "resolved: \(succeeded ? "succeeded" : "failed") — \(reason)")
    // Two asks ride resolution, in one interruption. Skill distillation: a goal loop
    // that just succeeded is the one agent holding a proven method in context, and
    // success is load-bearing there — a failed loop's method is not a recipe. The
    // board post: whatever this loop learned, including *why it failed*, which is the
    // finding a successor would otherwise pay for twice. Its own queue rather than
    // `pendingNudges`, because the state written above is exactly what
    // `MessageBus.deliverability` reads — a resolved node is "not live" to the graph
    // while its PTY is still very much there (the `requestStop` ordering lesson).
    if sessionMayStillBeLive,
      let ask = MessageBus.resolutionAsk(
        distillSkill: succeeded && node.loopType == .goalBased,
        mailroomProjectPath: mailroomIsOn() ? effectPath : nil)
    {
      pendingResolutionNudges.append((nodeID, ask))
    }
    fireOutgoingEdges(from: nodeID, sourceSucceeded: succeeded)
    if sessionMayStillBeLive { scheduleSessionEnd(nodeID) }
  }

  private func notifyNodGoal(
    _ nodeID: UUID, _ body: @escaping @Sendable () async -> Void
  ) {
    let previous = nodGoalNotifications[nodeID]
    nodGoalNotifications[nodeID] = Task {
      await previous?.value
      await body()
    }
  }

  public func finishNodGoalNotifications() async {
    while true {
      let pending = Array(nodGoalNotifications.values)
      guard !pending.isEmpty else { return }
      nodGoalNotifications.removeAll()
      for task in pending { await task.value }
    }
  }

  /// The Phase 3 half of docs/07-roadmap.md's "automatic edge evaluation and firing":
  /// evaluates every eligible outgoing `.handoff` edge's `EdgeCondition` against how the
  /// source node resolved, firing the ones that match and unblocking their targets.
  ///
  /// "Eligible" is `mayFireAgain`, which is where cycles enter: an unguarded edge is
  /// eligible only while it has never fired (exactly the pre-Phase-5 behaviour), and a
  /// guarded one stays eligible until its bound is reached.
  private func fireOutgoingEdges(from nodeID: UUID, sourceSucceeded: Bool) {
    let outgoing = graph.edges.filter {
      $0.from == nodeID && $0.kind.isExecutable && $0.mayFireAgain
    }
    for edge in outgoing where edge.condition.isSatisfied(sourceSucceeded: sourceSucceeded) {
      switch edge.kind {
      case .message:
        // Delivery needs a live session and possibly a script run, both of which mean
        // awaiting — queued and settled in the same drain as guarded re-fires.
        pendingMessages.append(edge.id)
        continue
      case .spawn:
        graph.edges[id: edge.id]?.fireCount += 1
        if let targetProject = edge.spawnTargetProjectPath {
          spawnIntoProject(targetProject, templateID: edge.to, from: edge.from)
        } else {
          spawnInstance(of: edge.to, through: edge.id)
        }
        continue
      case .handoff:
        break
      }
      if edge.cycleGuard != nil {
        // Every guarded fire goes through the drain: a re-fire has to clear the `until`
        // predicate and the plateau bound first (subprocesses, so async), and even the
        // unconditional *first* fire owes the pass its metric reading — pass one's
        // number is the baseline every later trend decision compares against.
        pendingCycleReentries.append(edge.id)
        continue
      }
      commitFiring(edge.id)
    }
  }

  private func announceCreated(_ node: LoopNode) {
    onLoopsCreated?([node.backend] + (node.subGraph?.nodesAtAnyDepth.map(\.backend) ?? []))
  }

  /// Draws the loop that asked for a node to the node it asked for.
  ///
  /// Without this, five loops a session fans out to are five nodes with no inbound edge —
  /// which `LoopGraph.startAnchors` reads as five separate entry points, so every canvas
  /// hangs them off the graph's origin as though nothing had produced them. The
  /// relationship is real; it just had nowhere to live until `NodeDraft.createdBy`.
  ///
  /// The edge is created **already fired**. It is a `.handoff` because that is what
  /// happened — work moved from one loop to another — but an unfired handoff *blocks* its
  /// target (`EdgeKind.blocksTarget`), and these children are already running: the daemon
  /// starts an unattended loop the moment it is created. Recording the hand-off as
  /// complete says the true thing and leaves the child alone.
  ///
  /// A creator that isn't in this graph is ignored rather than invented — a session in
  /// one project can name a loop in another, and a dangling edge would be worse than none.
  private func linkToCreator(of node: LoopNode, declaredBy draft: NodeDraft) {
    guard let creator = draft.createdBy, creator != node.id,
      graph.nodes[id: creator] != nil
    else { return }
    graph.edges.append(
      LoopEdge(from: creator, to: node.id, spec: EdgeSpec(kind: .handoff), fireCount: 1))
  }

  /// `.spawn` instantiates rather than unblocks (docs/02-graph-of-loops.md): the target
  /// is a *template*, and firing produces a fresh running copy of it while leaving the
  /// template itself untouched for the next spawn.
  ///
  /// The copy deliberately carries no inbound/outbound edges. A spawned instance is a
  /// unit of work, not a new participant in the template's relationships — wiring its
  /// edges up too would make every spawn multiply the graph's structure rather than just
  /// its work.
  private func spawnInstance(of templateID: UUID, through edgeID: UUID) {
    guard let template = graph.nodes[id: templateID] else { return }
    let refusal = refusalOfMoreLoops(byLoop: true)
    graph.edges[id: edgeID]?.spawnRefusal = refusal
    if let refusal {
      if let source = graph.edges[id: edgeID]?.from {
        recordMemory(source, "did not start another \(template.title): \(refusal)")
      }
      DaemonLog.shared.record("spawn-refused", [("edge", edgeID.uuidString), ("reason", refusal)])
      return
    }
    let isComposite = template.loopType == .composite
    let instance = LoopNode(
      title: Self.instanceTitle(for: template, existing: graph.nodes.map(\.title)),
      loopType: template.loopType,
      checkDescription: template.checkDescription,
      triggerPrompt: template.triggerPrompt,
      goal: template.goal,
      backend: template.backend,
      modelTier: template.modelTier,
      nodPick: template.nodPick,
      worktreeBinding: template.worktreeBinding,
      // `reIdentified()` rather than a plain copy: node ids are `zmx` session names, so
      // sharing them would have every instance driving the template's own terminals.
      subGraph: template.subGraph?.reIdentified(),
      // A spawned composite is one live run, not a routine awaiting a schedule. The
      // pilot gate exists to stop a human arming a recurring trigger they've never
      // tried; something the graph deliberately instantiated has already cleared that
      // bar, and leaving it `.notPiloted` would spawn a composite that can't run.
      pilotState: isComposite ? .armed : .notPiloted,
      state: template.loopType == .goalBased || isComposite ? .running : .idle)
    graph.nodes.append(instance)
    announceCreated(instance)

    if instance.runsUnattended { ensureSession(instance) }
    if instance.loopType == .goalBased { armGoalPoller(for: instance) }
    // A composite's work is its sub-graph's, so instantiating one has to start what's
    // inside it — otherwise the spawn produces a node that merely looks busy. The
    // instance is armed rather than awaiting a pilot, so its loops' recurrence starts
    // with them.
    if let subGraph = instance.subGraph {
      for child in subGraph.nodes where child.runsUnattended {
        ensureSession(child)
      }
      armRecurrence(for: subGraph.nodes)
    }
  }

  /// The cross-graph half of `.spawn` — the mechanism the global Orchestrator Graph uses
  /// to dispatch work into whichever project it concerns
  /// (docs/02-graph-of-loops.md#the-orchestrator-graph--global-vs-project-scope).
  ///
  /// The template stays here; only a draft of it travels. Sending a `NodeDraft` rather
  /// than a `LoopNode` matters: the receiving graph mints its own id and applies its own
  /// validation, so a spawn can't smuggle in a node the target graph would have refused
  /// to create itself.
  private func spawnIntoProject(_ projectPath: String, templateID: UUID, from source: UUID) {
    guard let template = graph.nodes[id: templateID], let onSpawnIntoProject else { return }
    onSpawnIntoProject(
      projectPath,
      NodeDraft(
        title: template.title,
        loopType: template.loopType,
        checkDescription: template.checkDescription,
        triggerPrompt: template.triggerPrompt,
        goal: template.goal,
        backend: template.backend,
        modelTier: template.modelTier,
        nodPick: template.nodPick,
        worktree: template.worktreeBinding,
        // The routine travels with the draft; without it the receiving project would
        // get an empty composite that looks right and does nothing.
        subGraph: template.subGraph,
        createdBy: source))
  }

  private var unfinishedLoops: Int { graph.nodes.filter { !$0.isResolved }.count }

  private func refusalOfMoreLoops(byLoop: Bool) -> String? {
    let unfinished = unfinishedLoops
    if unfinished >= Self.maxUnfinishedLoops {
      return "this graph already has \(unfinished) unfinished loops "
        + "(limit \(Self.maxUnfinishedLoops)). Stop or remove some first; "
        + "finished loops do not count"
    }
    if byLoop, graph.nodes.count >= Self.maxLoopsAddedByLoops {
      return "this graph already has \(graph.nodes.count) loops with the finished ones, and a loop "
        + "may add more only below \(Self.maxLoopsAddedByLoops). "
        + "Remove finished ones first; a person can still add loops"
    }
    return nil
  }

  /// "Triage2", "Triage3" — a spawned instance needs to be tellable apart from its
  /// template at a glance in the sidebar, which is the only place many of them will
  /// ever be seen. The index joins the name without a space, the same one-word shape
  /// every other loop name has.
  static func instanceTitle(for template: LoopNode, existing: [String]) -> String {
    var index = 2
    while existing.contains("\(template.title)\(index)") { index += 1 }
    return "\(template.title)\(index)"
  }

  private func commitFiring(_ edgeID: UUID) {
    guard let edge = graph.edges[id: edgeID] else { return }
    graph.edges[id: edgeID]?.fireCount += 1
    if edge.cycleGuard != nil {
      reenterCycle(through: edge)
      pendingHandoffDeliveries.append((edgeID, true))
    } else {
      unblockIfStillIdle(edge.to)
      pendingHandoffDeliveries.append((edgeID, false))
    }
  }

  /// Firing a guarded edge into an already-resolved target is what starts the cycle's
  /// next pass. Resetting only that target isn't enough: every node *on the cycle* has
  /// already resolved and every edge between them has already fired, so without clearing
  /// those the second pass would stall one hop in.
  ///
  /// The cycle is computed rather than declared — the nodes reachable forward from the
  /// target that can also reach back to this edge's source. The guarded edge's own
  /// `fireCount` is deliberately *not* reset; it's the thing enforcing the bound.
  private func reenterCycle(through edge: LoopEdge) {
    let members = cycleMembers(from: edge.to, backTo: edge.from)
    let reentry = graph.edges[id: edge.id]?.fireCount ?? 0
    let bound = edge.cycleGuard?.maxIterations.map { " of \($0)" } ?? ""
    for nodeID in members {
      setNodeState(nodeID, .idle)
      graph.nodes[id: nodeID]?.pendingCompletion = nil
      cancelGoalPoller(nodeID)
      recordMemory(nodeID, "cycle re-entry \(reentry)\(bound): pass restarting")
    }
    for other in graph.edges where other.id != edge.id {
      guard members.contains(other.from), members.contains(other.to) else { continue }
      graph.edges[id: other.id]?.fireCount = 0
    }
    for nodeID in members {
      unblockIfStillIdle(nodeID)
    }
    // Relaunch whatever the pass needs running again. `ZmxSessionLauncher` leaves a live
    // session alone, so this only revives loops whose session actually ended.
    for nodeID in members {
      guard let node = graph.nodes[id: nodeID] else { continue }
      if node.loopType == .goalBased { armGoalPoller(for: node) }
      if node.runsUnattended { ensureSession(node) }
    }
  }

  /// Nodes on the cycle closed by an edge `from → start`: reachable forward from `start`
  /// and able to reach `from` again, following executable edges only.
  private func cycleMembers(from start: UUID, backTo target: UUID) -> Set<UUID> {
    var forward: Set<UUID> = []
    var stack = [start]
    while let current = stack.popLast() {
      guard forward.insert(current).inserted else { continue }
      for edge in graph.edges where edge.from == current && edge.kind.blocksTarget {
        stack.append(edge.to)
      }
    }

    var backward: Set<UUID> = []
    stack = [target]
    while let current = stack.popLast() {
      guard backward.insert(current).inserted else { continue }
      for edge in graph.edges where edge.to == current && edge.kind.blocksTarget {
        stack.append(edge.from)
      }
    }

    var members = forward.intersection(backward)
    // Both endpoints belong to the cycle by construction, even in the degenerate case
    // where the graph has no other path between them.
    members.insert(start)
    members.insert(target)
    return members
  }

  /// Delivers the `.message` edges queued during the synchronous pass.
  ///
  /// An edge is marked fired only when the text actually landed. A message that couldn't
  /// be delivered is recorded in `undeliveredMessages` and left unfired, so it isn't
  /// quietly counted as having been sent — the difference matters when the whole point
  /// of the edge is that a peer was told something.
  private func drainPendingMessages() async {
    while !pendingMessages.isEmpty {
      let edgeID = pendingMessages.removeFirst()
      guard let edge = graph.edges[id: edgeID],
        let source = graph.nodes[id: edge.from],
        let target = graph.nodes[id: edge.to]
      else { continue }

      let refusal = MessageBus.deliverability(to: target)
      let waitsForAnswer = refusal == .targetBusyWithACheck && waitsForSession(target.id)
      if let refusal, !waitsForAnswer {
        undeliveredMessages.append((edgeID, refusal))
        continue
      }
      guard
        let text = await MessageBus.messageText(
          for: edge, from: source, runScript: onCaptureScript)
      else {
        undeliveredMessages.append((edgeID, .emptyMessage))
        continue
      }
      let outcome: DeliveryOutcome?
      if waitsForAnswer {
        queueUntilIdle(text, for: target.id)
        outcome = nil
      } else {
        outcome = await deliverOrHold(text, to: target)
      }
      switch outcome {
      case .delivered, nil: break
      case .maybe: recordMemory(target.id, "\(Self.mayBeThereTwice): \(text)")
      case .failed, .deferredUnknown:
        undeliveredMessages.append((edgeID, .transportFailed))
        continue
      }
      // Delivered is what counts here, unlike the ad-hoc path: an edge message that
      // failed transport was never sent, and the mailroom is a record of what
      // actually was. The transport text carries routing prefixes ("[graphcode] ",
      // the sender's name) that the record replaces with its own author/target
      // fields, so they are stripped before mirroring.
      var record = text
      if record.hasPrefix("[graphcode] ") { record.removeFirst("[graphcode] ".count) }
      if record.hasPrefix("\(source.title): ") {
        record.removeFirst("\(source.title): ".count)
      }
      recordMailroomCommunication(
        from: source.id, to: target.title, text: record, topic: "direct",
        // An edge with no transform says only that the upstream finished — the board's
        // own observation, not the loop's. A template or a captured script is content
        // somebody put there.
        wasWritten: edge.payloadTransform != .none)
      graph.edges[id: edgeID]?.fireCount += 1
    }
  }

  /// Resolves the deferred re-fires from `fireOutgoingEdges`, asking each guard's
  /// `until` predicate whether the cycle should stop. A guard with no predicate is
  /// bounded by count alone and re-fires immediately.
  private func drainPendingCycleReentries() async {
    while !pendingCycleReentries.isEmpty {
      let edgeID = pendingCycleReentries.removeFirst()
      guard let edge = graph.edges[id: edgeID], edge.mayFireAgain else { continue }

      // One metric reading per pass, taken at the same boundary the stop decisions run —
      // before them, so even a final pass gets its number recorded.
      await captureMetric(forNode: edge.from)

      // The vetoes apply to *re*-fires only: the first fire is what starts the cycle,
      // unconditionally — the guard governs whether another pass is earned, not whether
      // the cycle may begin.
      if edge.fireCount > 0 {
        if let until = edge.cycleGuard?.effectiveUntil, let onEvaluatePredicate {
          let workingDirectory = graph.nodes[id: edge.from].flatMap(predicateWorkingDirectory)
          let satisfied = await onEvaluatePredicate(
            ShellPredicate(command: until, workingDirectory: workingDirectory))
          // The condition holds, so the loop is done — stop without another pass.
          if satisfied {
            recordMemory(edge.from, "cycle stopped: until predicate held (`\(until)`)")
            continue
          }
        }
        // The plateau bound: kept running, stopped getting better. Decided on the
        // pass-end samples just captured, so "no improvement in K passes" means K real
        // passes.
        if let passes = edge.cycleGuard?.stopAfterPassesWithoutImprovement, passes > 0,
          let source = graph.nodes[id: edge.from], let goal = source.goal,
          MetricTrend.plateaued(
            source.metricHistory.map(\.value), direction: goal.metricDirection, passes: passes)
        {
          let note = "cycle stopped: metric showed no improvement across \(passes) passes"
          recordMemory(edge.from, note)
          recordMemory(edge.to, note)
          continue
        }
      }
      guard graph.edges[id: edgeID] != nil else { continue }
      commitFiring(edgeID)
    }
  }

  /// Runs the node's metric command (when it has one) and appends the reading to its
  /// bounded on-node history and its memory log. A failed run or a non-numeric answer
  /// records "not measured" — never a guessed zero, the `UsageSample` rule.
  private func captureMetric(forNode nodeID: UUID) async {
    guard let node = graph.nodes[id: nodeID], let goal = node.goal,
      let command = goal.effectiveMetricCommand, let onCaptureScript
    else { return }
    let output = await onCaptureScript(
      ShellPredicate(command: command, workingDirectory: predicateWorkingDirectory(for: node)))
    guard let output, let value = MetricTrend.value(fromScriptOutput: output) else {
      recordMemory(nodeID, "metric: not measured (command failed or printed no number)")
      return
    }
    guard graph.nodes[id: nodeID] != nil else { return }
    graph.nodes[id: nodeID]?.metricHistory.append(MetricSample(value: value))
    if let count = graph.nodes[id: nodeID]?.metricHistory.count,
      count > LoopNode.maxMetricSamples
    {
      graph.nodes[id: nodeID]?.metricHistory.removeFirst(count - LoopNode.maxMetricSamples)
    }
    recordMemory(nodeID, "metric: \(value) (\(goal.metricDirection.displayName))")
  }

  /// Tells a fired hand-off's target what just happened: a nudge naming the pass (so a
  /// still-live session actually starts it — without this, a cycle re-entry was
  /// bookkeeping the agent never heard about), plus the edge's payload when it carries
  /// one. Delivered into a live session, or staged into the target's memory so its next
  /// wake reads it — a hand-off is never quietly dropped, which is what separates it
  /// from a `.message`.
  private func drainPendingHandoffDeliveries() async {
    while !pendingHandoffDeliveries.isEmpty {
      let pending = pendingHandoffDeliveries.removeFirst()
      guard let edge = graph.edges[id: pending.edgeID], edge.kind == .handoff,
        let source = graph.nodes[id: edge.from],
        let target = graph.nodes[id: edge.to]
      else { continue }

      let payload = await handoffPayload(for: edge, from: source)
      var parts: [String] = []
      if pending.isCycleReentry {
        let bound = edge.cycleGuard?.maxIterations.map { " of \($0)" } ?? ""
        parts.append(
          "Cycle re-entry \(edge.fireCount)\(bound) — the stop condition is not yet met. "
            + "Continue toward your goal.")
      } else {
        parts.append("\(source.title)\(Mailroom.handedOffWithNothingToSay)")
        // The handoff itself is shared communication and gets its record — with its
        // payload, which is the part a later reader actually needs. Cycle re-entries
        // are the daemon's own metronome, not a loop saying anything, so they stay
        // out of the record the same way heartbeat ticks stay out of memory logs.
        var record = parts.joined(separator: " ")
        if let payload { record += " " + payload }
        recordMailroomCommunication(
          from: source.id, to: target.title, text: record, topic: "handoff",
          wasWritten: payload != nil)
      }
      if let payload {
        parts.append(payload)
      }
      let message = "[graphcode] " + parts.joined(separator: " ")

      var outcome: DeliveryOutcome? = .failed
      let refusal = MessageBus.deliverability(to: target)
      if refusal == nil {
        outcome = await deliverOrHold(message, to: target)
      } else if refusal == .targetBusyWithACheck, waitsForSession(target.id) {
        queueUntilIdle(message, for: target.id)
        outcome = nil
      }
      // Staged, not dropped: the wake digest carries it into the next session.
      switch outcome {
      case nil: break
      case .delivered: recordMemory(target.id, "delivered: \(message)")
      case .maybe: recordMemory(target.id, "\(Self.mayBeThereTwice): \(message)")
      case .failed, .deferredUnknown:
        recordMemory(target.id, "while you were away: \(message)")
      }
    }
  }

  /// What a hand-off carries across, per its transform — the same three shapes a
  /// `.message` edge's content has (`MessageBus.messageText`), minus the "finished"
  /// boilerplate the nudge already says.
  private func handoffPayload(for edge: LoopEdge, from source: LoopNode) async -> String? {
    switch edge.payloadTransform {
    case .none:
      return nil
    case .template(let text):
      return text.isEmpty ? nil : text
    case .script(let command):
      guard let onCaptureScript else { return nil }
      return await onCaptureScript(
        ShellPredicate(command: command, workingDirectory: predicateWorkingDirectory(for: source)))
    }
  }

  private func queueUntilIdle(_ message: String, for nodeID: UUID) {
    appendPendingFollowUp(
      PendingFollowUp(id: UUID(), nodeID: nodeID, text: message, watchedPostID: nil))
  }

  private func drainPendingNudges() async {
    while !pendingNudges.isEmpty {
      let (nodeID, text) = pendingNudges.removeFirst()
      guard let target = graph.nodes[id: nodeID] else { continue }
      switch MessageBus.deliverability(to: target) {
      case nil: _ = await deliverOrHold(text, to: target)
      case .targetBusyWithACheck where waitsForSession(nodeID): queueUntilIdle(text, for: nodeID)
      default: continue
      }
    }
    while !pendingResolutionNudges.isEmpty {
      let (nodeID, text) = pendingResolutionNudges.removeFirst()
      guard let target = graph.nodes[id: nodeID],
        target.backend.capabilities.supportsMidSessionInput
      else { continue }
      _ = await deliverToSession(target, text)
    }
  }

  /// One loop telling another something, now — `graphcode node send`'s half of the
  /// `.message` machinery. Same deliverability judgement and same transport as a
  /// message edge (`MessageBus`, the target backend's `sendInput`), so there is one
  /// definition of "may this session be typed into", not two.
  ///
  /// A message that cannot be typed now is said out loud rather than swallowed: an
  /// `.errorOccurred` goes to every connection, which the app shows as its error banner
  /// and the CLI prints. One that can is acknowledged once it is on the board and queued
  /// for its session, and typed after — see `typeAfterAcknowledging`.
  private func deliverAdHocMessage(
    to nodeID: UUID, text: String, from senderID: UUID?, followUp: Bool = false,
    mirror: Bool = true, watchedPostID: Int? = nil
  ) async {
    guard let target = graph.nodes[id: nodeID] else {
      announceError("message not delivered: no loop \(nodeID) in this graph")
      return
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      announceError("message to \(target.title) not delivered: empty message")
      return
    }
    // The mailroom is the durable record of the graph's shared communication, so
    // every direct message lands on it — whether the live session takes it now, a
    // busy one takes it at its next idle, or a dead one reads it at its next wake.
    // The internal watcher-wake passes `mirror: false`: the wake is *about* a post
    // that already exists, and recording it would have the board record itself.
    if mirror {
      recordMailroomCommunication(
        from: senderID, to: target.title, text: trimmed, topic: "direct", wasWritten: true)
    }
    // Attributed when the sender is a loop in this graph, the way a message edge names
    // its source — the target should know who's talking without guessing.
    let sender = senderID.flatMap(senderTitle)
    let message = "[graphcode] \(sender.map { "\($0): " } ?? "")\(trimmed)"

    // `--follow-up`: the sender chose deference over immediacy. A live target keeps its
    // current turn uninterrupted and hears this when it next goes idle; the memory log
    // gets it first, the way every deferred word does (`pendingNudges`), so a queue
    // lost to a daemon restart delays the message to the next wake instead of
    // dropping it.
    if followUp, deliversLater(to: target) {
      appendPendingFollowUp(
        PendingFollowUp(
          id: UUID(), nodeID: nodeID, text: message, watchedPostID: watchedPostID,
          isDirect: watchedPostID == nil))
      markRelayed()
      return
    }

    if RelayApplication.current != nil {
      queueSend(
        SavedMail.Send(id: UUID(), nodeID: nodeID, text: message, isBroadcast: false))
      markRelayed()
      return
    }

    // Not live, or the transport failed — stage rather than drop. The refusal used to
    // be final, which was designed before loops had memory, and its sharpest edge was
    // a child reporting results to a parent that had already resolved: the report
    // simply vanished. The message now lands in the target's log, its next wake reads
    // it, and the sender is told the truth about what happened rather than either
    // "delivered" or a dead end.
    // A direct send reaches any loop whose session is still up, whatever its state.
    // The graph calls a finished, stopped or blocked loop "not live" so edges and wakes
    // leave it alone, but a sender addressing one loop by id is asking for exactly that
    // session; the message changes nothing about the loop's state (#346). Liveness is
    // asked before the acknowledgement so a sender reporting to a parent whose session
    // has gone still hears "staged" — one `zmx ls`, not a typing of the message.
    if MessageBus.deliverability(to: target) != nil,
      target.backend.capabilities.supportsMidSessionInput,
      await hasSessionToTypeInto(target)
    {
      await typeAfterAcknowledging(
        message, to: target, resolved: true, mayWake: watchedPostID == nil)
      return
    }
    if watchedPostID == nil, await canReachByWaking(target) {
      await typeAfterAcknowledging(message, to: target, resolved: true, mayWake: true)
      return
    }
    if MessageBus.deliverability(to: target) != nil {
      recordMemory(nodeID, "while you were away: \(message)")
      // The post is on the board all the same.
      if watchedPostID != nil {
        CommandRefusals.current?.notReached(target.title)
        return
      }
      announceError(
        "\(target.title) isn't live right now — message staged to its memory; "
          + "it will read it when it next wakes")
      return
    }
    await typeAfterAcknowledging(message, to: target, resolved: false, from: senderID)
  }

  /// A remote project's sessions are invisible to the local `zmx ls`, which answers absent
  /// for every one of them; presence over ssh is what can see them.
  private func hasSessionToTypeInto(_ node: LoopNode) async -> Bool {
    if RemoteProjectLocation.parse(projectPath: effectPath) != nil {
      guard let reading = await presenceReading(of: node) else { return false }
      return reading.presence != .absent
    }
    return await onSessionAlive?(node, effectPath) == true
  }

  /// Types a `node send` message into its target's session after the command that carried
  /// it has been acknowledged.
  ///
  /// Typing used to happen inside the request: the send gate's `zmx ls`, one `zmx send`
  /// per chunk, the submit beat, then Enter. On a CPU-starved machine that took 10–30s
  /// against the CLI's ten-second wait, so a message that landed was reported as exit 75,
  /// "may still have been applied". The acknowledgement now means what a sender can rely
  /// on: the message is on the board and queued for this session, and if it cannot be
  /// typed it is staged to the loop's memory for its next wake.
  ///
  /// A failure found after the acknowledgement is logged and staged, not announced:
  /// `.errorOccurred` reaches every connection, and with the sender gone the first CLI to
  /// be waiting on a verdict of its own would take it for one. Every outcome is logged
  /// against the request that was acknowledged (`send-typed`, `send-staged`).
  ///
  /// Bounded by `deliveryDeadline`, as the follow-up drain is: a typing that hangs would
  /// otherwise hold this target's chain, and every follow-up and wake behind it, forever.
  ///
  /// A composite's child is typed inline instead. Its store is built for one command and
  /// discarded (`runInSubGraph`), so a chain there would be a new chain per send — no
  /// order between them, and nothing the parent could wait on. Its parent does not
  /// acknowledge early either, so inline costs nothing that was ever saved.
  private func typeAfterAcknowledging(
    _ message: String, to target: LoopNode, resolved: Bool, mayWake: Bool = false,
    from senderID: UUID? = nil
  ) async {
    let context = DaemonRequestContext.fields
    let send = SavedMail.Send(message, to: target.id, isBroadcast: resolved && !mayWake)
    guard subGraphDepth == 0 else {
      await typeLogged(
        message, to: target.id, resolved: resolved, mayWake: mayWake, context: context, saved: send)
      return
    }
    guard ending != .isSaved else { return await saveForNextStart([send]) }
    guard !resolved else {
      acceptedForFinished.append(send)
      typeInTurn(target.id) {
        guard $0.ending == nil else { return }
        await $0.typeLogged(
          message, to: target.id, resolved: true, mayWake: mayWake, context: context, saved: send)
        $0.acceptedForFinished.removeAll { $0.id == send.id }
      }
      return
    }
    if hasHeld(target.id), !acceptedSends.contains(where: { $0.send.nodeID == target.id }),
      waitsForSession(target.id)
    {
      await hold(send, from: senderID)
    } else {
      acceptedSends.append((send, senderID))
    }
    typeInTurn(target.id) {
      guard $0.ending == nil else { return }
      guard $0.acceptedSends.contains(where: { $0.send.id == send.id }) else {
        return await $0.typeHeld(target.id, isAsked: true)
      }
      await $0.typeLogged(
        message, to: target.id, resolved: false, mayWake: mayWake, context: context,
        from: senderID, saved: send)
      $0.acceptedSends.removeAll { $0.send.id == send.id }
    }
  }

  private func typeInTurn(
    _ nodeID: UUID, _ body: @escaping @Sendable (isolated GraphStore) async -> Void
  ) {
    let previous = sessionTyping[nodeID]?.task
    let token = UUID()
    let task = Task { [self] in
      await previous?.value
      await body(self)
      if sessionTyping[nodeID]?.token == token {
        sessionTyping.removeValue(forKey: nodeID)
      }
      if pendingFollowUps.contains(where: { $0.nodeID == nodeID }) {
        await drainPendingFollowUps()
      }
    }
    sessionTyping[nodeID] = (token, task)
  }

  private func typeLogged(
    _ message: String, to nodeID: UUID, resolved: Bool, mayWake: Bool = false,
    context: [(String, String)], from senderID: UUID? = nil, saved: SavedMail.Send? = nil
  ) async {
    let started = Date()
    if !resolved, waitsForSession(nodeID), hasHeld(nodeID) {
      DaemonLog.shared.record(
        "send-held", context + [("node", nodeID.uuidString), ("reason", "earlier-one-waits")])
      await hold(saved ?? .init(message, to: nodeID), from: senderID)
      return await typeHeld(nodeID, isAsked: true)
    }
    if mayWake, await wakeClosedSession(nodeID) == .failed {
      if ending != nil, let saved { return await saveForNextStart([saved]) }
      if let target = Self.locate(nodeID, in: graph)?.node { stageUntyped(message, to: target) }
      DaemonLog.shared.record(
        "send-staged",
        context + [("node", nodeID.uuidString), ("reason", "session-not-resumed")])
      return
    }
    let id = work.begin("a message being typed")
    let outcome = await withDeadline(deliveryDeadline) { [work] in
      defer { work.end(id) }
      return await self.typeAdHocMessage(
        message, to: nodeID, id: saved?.id, resolved: resolved)
    }
    let fields =
      context + [
        ("node", nodeID.uuidString),
        ("typed_ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
      ]
    switch outcome {
    case .typed:
      DaemonLog.shared.record("send-typed", fields)
    case .staged(let reason):
      DaemonLog.shared.record("send-staged", fields + [("reason", reason)])
    case .untyped(let reason):
      guard waitsForSession(nodeID) else {
        if let target = Self.locate(nodeID, in: graph)?.node { stageUntyped(message, to: target) }
        DaemonLog.shared.record("send-staged", fields + [("reason", reason)])
        return
      }
      DaemonLog.shared.record("send-held", fields + [("reason", reason)])
      await hold(saved ?? .init(message, to: nodeID), from: senderID)
      await typeHeld(nodeID, isAsked: true)
    case .targetGone:
      DaemonLog.shared.record("send-dropped", fields + [("reason", "target-deleted")])
    case nil:
      // The abandoned typing may still land; a copy in memory is the cheaper mistake
      // than a message neither typed nor kept.
      if let target = Self.locate(nodeID, in: graph)?.node {
        stageMaybeTyped(message, to: target)
      }
      DaemonLog.shared.record("send-staged", fields + [("reason", "deadline")])
    }
  }

  // MARK: - Messages that wait for a session

  /// When a loop with waiting messages is looked at again. It is started at most once per
  /// entry, so one that ends at every start does not spin; after that it is only looked at.
  static let heldRetries: [Duration] = [
    .seconds(5), .seconds(30), .seconds(120), .seconds(600),
  ]
  private var heldRetryDelays = GraphStore.heldRetries

  /// Test seam.
  func setHeldRetries(_ delays: [Duration]) { heldRetryDelays = delays }

  /// Whether a message that found no session waits for one. A stopped or finished loop is not
  /// brought back for it, and a composite's child has a store that lives for one command.
  private func waitsForSession(_ nodeID: UUID) -> Bool {
    guard subGraphDepth == 0, onSessionLiveness != nil, !isRetired,
      let node = graph.nodes[id: nodeID]
    else { return false }
    return !node.isResolved && node.state != .stopped && node.launchFailure == nil
      && node.loopType != .composite && node.backend.capabilities.supportsMidSessionInput
  }

  private func hasHeld(_ nodeID: UUID) -> Bool { firstHeld(nodeID) != nil }

  private func firstHeld(_ nodeID: UUID) -> SavedMail.Send? {
    savedSends.first { $0.nodeID == nodeID && heldSends.contains($0.id) }
  }

  private func hold(_ send: SavedMail.Send, from senderID: UUID? = nil) async {
    var batch = [(send: send, sender: senderID)]
    let isInTurn =
      startedSends.contains(send.id) || acceptedSends.contains { $0.send.id == send.id }
    if isInTurn {
      // Those the last daemon left come first, and what is sent from now on goes behind them.
      heldSends.formUnion(savedSends.filter { $0.nodeID == send.nodeID }.map(\.id))
      let behind = acceptedSends.filter { $0.send.nodeID == send.nodeID && $0.send.id != send.id }
      batch += behind
      acceptedSends.removeAll { $0.send.nodeID == send.nodeID }
    }
    for (send, sender) in batch {
      if !savedSends.contains(where: { $0.id == send.id }) { savedSends.append(send) }
      heldSends.insert(send.id)
      if let sender { heldSenders[send.id] = sender }
    }
    hasHeldMail = true
    await secureQueuedMail()
  }

  private func forgetHeld(_ send: SavedMail.Send) {
    savedSends.removeAll { $0.id == send.id }
    heldSends.remove(send.id)
    heldSenders.removeValue(forKey: send.id)
  }

  /// For hand-offs and notices: typed now, or kept until something else brings the session
  /// back. They start none themselves.
  private func deliverOrHold(_ message: String, to target: LoopNode) async -> DeliveryOutcome? {
    let send = SavedMail.Send(message, to: target.id, isBroadcast: true)
    if hasHeld(target.id), waitsForSession(target.id) {
      await hold(send)
      return nil
    }
    guard waitsForSession(target.id) else {
      return await deliverForGood(target, message, id: send.id)
    }
    let outcome = await deliverToSession(target, message, id: send.id)
    guard outcome == .failed || outcome == .deferredUnknown, waitsForSession(target.id) else {
      return outcome
    }
    await hold(send)
    typeInTurn(target.id) { await $0.typeHeld(target.id) }
    return nil
  }

  /// Types what waits for this loop, in order, once its session takes input. Runs in the
  /// loop's typing turn, so nothing sent later overtakes it.
  private func typeHeld(_ nodeID: UUID, isAsked: Bool = false) async {
    guard hasHeld(nodeID) else { return }
    heldTries[nodeID]?.next?.cancel()
    if isAsked, let tries = heldTries[nodeID]?.count {
      heldTries[nodeID]?.count = min(tries, heldRetryDelays.count - 1)
    }
    if waitsForSession(nodeID), await !bringBack(nodeID), waitsForSession(nodeID) {
      return await typeHeldLater(nodeID)
    }
    while ending == nil, let send = firstHeld(nodeID) {
      guard waitsForSession(nodeID), let node = graph.nodes[id: nodeID] else {
        await handOverHeld(send)
        continue
      }
      let outcome = await withDeadline(deliveryDeadline) {
        await self.deliverToSession(node, send.text, id: send.id)
      }
      switch outcome {
      case .delivered:
        DaemonLog.shared.record(
          "send-typed", [("node", nodeID.uuidString), ("held", send.id.uuidString)])
      case .maybe, nil: stageMaybeTyped(send.text, to: node)
      case .failed, .deferredUnknown: return await typeHeldLater(nodeID)
      }
      forgetHeld(send)
      await secureQueuedMail()
    }
    heldTries.removeValue(forKey: nodeID)
    if endStartTrouble(nodeID) { await broadcast() }
  }

  /// The loop was stopped, finished or deleted while the message waited.
  private func handOverHeld(_ send: SavedMail.Send) async {
    forgetHeld(send)
    guard !isRetired, let node = graph.nodes[id: send.nodeID] else { return }
    if await canReachByWaking(node) {
      await typeLogged(
        send.text, to: node.id, resolved: true, mayWake: true, context: [], saved: send)
    } else {
      stageUntyped(send.text, to: node)
    }
    await secureQueuedMail()
  }

  private func typeHeldLater(_ nodeID: UUID) async {
    guard !isRetired, let last = heldRetryDelays.last else { return }
    let tried = heldTries[nodeID]?.count ?? 0
    let delay = heldRetryDelays.indices.contains(tried) ? heldRetryDelays[tried] : last
    let next = once(after: delay, "a waiting message being tried again") {
      if let location = RemoteProjectLocation.parse(projectPath: $0.graph.project.path),
        location.isCodespace, await !$0.onCodespaceRunning(location.host)
      {
        return await $0.typeHeldLater(nodeID)
      }
      $0.typeInTurn(nodeID) { await $0.typeHeld(nodeID) }
    }
    heldTries[nodeID] = (tried + 1, next)
    if tried + 1 == heldRetryDelays.count, mayStartForHeld(nodeID) {
      await tellOfHeld(nodeID)
    }
  }

  private func mayStartForHeld(_ nodeID: UUID) -> Bool {
    savedSends.contains {
      $0.nodeID == nodeID && heldSends.contains($0.id) && !$0.isBroadcast
    }
  }

  /// The sender was told "accepted", and that is not what happened so far.
  private func tellOfHeld(_ nodeID: UUID) async {
    guard let node = graph.nodes[id: nodeID] else { return }
    let waiting = savedSends.filter { $0.nodeID == nodeID && heldSends.contains($0.id) }
    let text =
      "message to \(node.title) has not arrived: its session does not start or does not take it. "
      + "It is kept and typed as soon as \(node.title) can take it"
    onAnnounceError?(text)
    if node.startTrouble == nil {
      graph.nodes[id: nodeID]?.startTrouble = KeptConversation.failure(of: node, exitCode: nil)
      await broadcast()
    }
    for sender in Set(waiting.compactMap { heldSenders.removeValue(forKey: $0.id) })
    where graph.nodes[id: sender]?.isResolved == false {
      appendPendingFollowUp(
        PendingFollowUp(
          id: UUID(), nodeID: sender, text: "[graphcode] Your \(text).", watchedPostID: nil))
    }
    track("a sender being told") { await self.drainPendingFollowUps() }
  }

  /// Whether this loop's session takes input, after bringing it back if it is gone.
  private func bringBack(_ nodeID: UUID) async -> Bool {
    let clock = ContinuousClock()
    let limit = clock.now + wakeTiming.unknownDeadline
    while let node = graph.nodes[id: nodeID], waitsForSession(nodeID), !work.isClosed {
      switch await closedSessionLiveness(of: node) {
      case .live: return await resumedSessionTakesInput(node)
      case .unknown:
        // zmx says this for a moment about a session that has just crashed.
        guard clock.now < limit else { return false }
        try? await Task.sleep(for: wakeTiming.poll)
      case .absent:
        guard mayStartForHeld(nodeID),
          (heldTries[nodeID]?.count ?? 0) < heldRetryDelays.count, !node.isAwaitingInitialTitle(),
          await startForHeld(node)
        else { return false }
        return await resumedSessionTakesInput(node)
      }
    }
    return false
  }

  private func startForHeld(_ node: LoopNode) async -> Bool {
    let id = work.begin("a session being brought back for a message")
    let started = await withDeadline(wakeTiming.resumeDeadline) { [work] in
      defer { work.end(id) }
      return await self.revive(node)
    }
    return started ?? false
  }

  /// An attended loop's opening prompt waits for a human, so it is never replayed from here.
  private func revive(_ node: LoopNode) async -> Bool {
    let path = graph.project.path
    if !node.runsUnattended {
      switch await onReviveSession?(node, path) ?? .failed {
      case .resumed: return true
      case .failed: return false
      case .nothingToResume:
        guard launchesWhenOpened(node),
          node.sessionPrompt(forProjectPath: path)?.isEmpty != false
        else { return false }
      }
    }
    guard let onResumeSession else { return false }
    _ = await onResumeSession(resolvedForLaunch(node), path)
    return true
  }

  /// Whether a message addressed to this loop alone reaches a session, bringing a closed one
  /// back if need be: a finished loop, never a stopped one. Live counts, because the message
  /// before this one may have resumed the session since the caller looked.
  private func canReachByWaking(_ node: LoopNode) async -> Bool {
    guard isWakeable(node) else { return false }
    return await closedSessionLiveness(of: node) != .unknown
  }

  private func isWakeable(_ node: LoopNode) -> Bool {
    onResumeSession != nil && node.isResolved && node.state != .stopped
      && node.loopType != .composite && node.backend.capabilities.supportsMidSessionInput
      && graph.nodes[id: node.id] != nil
  }

  /// `sessionLiveness` answers absent for every remote session; presence over ssh knows.
  private func closedSessionLiveness(of node: LoopNode) async -> SessionLiveness {
    guard RemoteProjectLocation.parse(projectPath: effectPath) != nil else {
      return await sessionLiveness(of: node)
    }
    guard let reading = await presenceReading(of: node), reading.presence != .unknown else {
      return .unknown
    }
    return reading.presence == .absent || reading.exitCode != nil ? .absent : .live
  }

  private enum WakeOutcome {
    case notNeeded
    case awake
    case failed
  }

  /// Resumes a finished loop's closed session, as opening the loop does, and waits until it
  /// takes input. Runs inside the loop's typing chain, so messages sent meanwhile wait for
  /// this one resume instead of starting their own.
  private func wakeClosedSession(_ nodeID: UUID) async -> WakeOutcome {
    sessionEndCandidates.remove(nodeID)
    let clock = ContinuousClock()
    let endingLimit = clock.now + wakeTiming.resumeDeadline
    while sessionsBeingEnded.contains(nodeID) {
      guard clock.now < endingLimit else { return .failed }
      try? await Task.sleep(for: wakeTiming.poll)
    }
    guard let node = graph.nodes[id: nodeID], isWakeable(node) else { return .notNeeded }
    switch await closedSessionLiveness(of: node) {
    case .live: return .notNeeded
    case .unknown: return .failed
    case .absent: break
    }
    let id = work.begin("a finished session being resumed")
    let resumed = await withDeadline(wakeTiming.resumeDeadline) { [work] in
      defer { work.end(id) }
      await self.resumeResolvedSession(nodeID)
      return true
    }
    guard resumed == true, await resumedSessionTakesInput(node) else { return .failed }
    scheduleSessionEnd(nodeID)
    return .awake
  }

  private func resumedSessionTakesInput(_ node: LoopNode) async -> Bool {
    let clock = ContinuousClock()
    let started = clock.now
    let isRemote = RemoteProjectLocation.parse(projectPath: effectPath) != nil
    // Only a local session can be asked whether it is gone.
    var mayBeGone = !isRemote
    // A local resume comes back only after this wait of its own.
    let settle =
      wakeTiming.settle
      + (isRemote ? .seconds(ZmxSessionLauncher.resumeSettleSeconds) : .zero)
    while clock.now - started < wakeTiming.readyDeadline, !work.isClosed {
      guard let reading = await presenceReading(of: node) else {
        try? await Task.sleep(for: settle)
        return true
      }
      if Self.takesInput(
        reading, backend: node.backend, hasSettled: clock.now - started >= settle),
        await onShowsDialog?(node, graph.project.path) != true
      {
        return true
      }
      // A turn that ended since the resume leaves Copilot at its prompt.
      if node.backend == .copilotCLI, reading.presence == .awaitingInput,
        clock.now - started >= settle,
        await onRestsAtPrompt?(node, graph.project.path) == true
      {
        return true
      }
      if mayBeGone {
        guard await sessionLiveness(of: node) != .absent else { return false }
        mayBeGone = false
      }
      try? await Task.sleep(for: wakeTiming.poll)
    }
    return false
  }

  /// Whether a session that was just resumed can be typed into. Claude Code, pi and OpenCode
  /// say so themselves; until they do, a dialog may be waiting that Enter would answer. The
  /// others say nothing before their first turn, so theirs is a wait for the composer.
  static func takesInput(
    _ reading: PresenceReading, backend: CLISessionBackendKind, hasSettled: Bool
  ) -> Bool {
    guard reading.exitCode == nil, reading.presence == .idle || reading.presence == .busy else {
      return false
    }
    if reading.confidence == .reported { return true }
    switch backend {
    case .claudeCode, .pi, .openCode: return false
    case .codex, .copilotCLI, .antigravity, .nod: return hasSettled
    }
  }

  public struct WakeTiming: Sendable {
    /// Longer than the two minutes a remote resume may take.
    var resumeDeadline: Duration = .seconds(150)
    /// Claude Code was seen to take 40 s to open two long conversations at once.
    var readyDeadline: Duration = .seconds(120)
    var settle: Duration = .seconds(3)
    var unknownDeadline: Duration = .seconds(10)
    var poll: Duration = .milliseconds(500)

    public init() {}
  }

  private enum TypingOutcome: Sendable {
    case typed
    case staged(reason: String)
    /// Not typed and not kept yet.
    case untyped(reason: String)
    case targetGone
  }

  /// Waits until every acknowledged `node send` has been typed or staged.
  public func finishSessionTyping() async {
    while let typing = sessionTyping.values.first {
      await typing.task.value
    }
  }

  private func typeAdHocMessage(
    _ message: String, to nodeID: UUID, id: UUID?, resolved: Bool
  ) async -> TypingOutcome {
    guard let target = Self.locate(nodeID, in: graph)?.node else { return .targetGone }
    // Cancelled means `typeLogged`'s deadline gave up on this typing and staged it: a
    // cancelled send reads as failed, and retrying or staging again from here would
    // respawn the loop and type into it behind the chain's next message.
    if resolved {
      let outcome = await deliverForGood(target, message, id: id)
      if outcome == .delivered { return .typed }
      if Task.isCancelled { return .staged(reason: "deadline") }
      if outcome == .maybe { return stageMaybeTyped(message, to: target) }
      stageUntyped(message, to: target)
      return .staged(reason: outcome == .deferredUnknown ? "session-unknown" : "session-gone")
    }
    let first =
      waitsForSession(nodeID)
      ? await deliverToSession(target, message, id: id)
      : await deliverForGood(target, message, id: id)
    if first == .delivered { return .typed }
    if Task.isCancelled { return .staged(reason: "deadline") }
    if first == .maybe { return stageMaybeTyped(message, to: target) }
    if first == .deferredUnknown {
      // Not relaunched: a second agent beside one that may be running is the harm.
      return .untyped(reason: "session-unknown")
    }
    // The transport can also fail because the session died after the graph last
    // looked — a goal loop whose agent exited on its very first turn had no session
    // left to type into, and (before sessions that answer while dead stopped passing
    // the send gate) even a "delivered" that nobody received (issue #215). An
    // unattended loop is the daemon's to keep alive, so a failed delivery is the
    // moment to do exactly that: the ensure is create-only and husk-aware, so it
    // relaunches precisely the dead case, the settle is the fresh session's boot
    // beat, and the retry lands the message that would otherwise have sat staged
    // until a wake that a dead loop has no way to know about. An attended loop only gets
    // its conversation back, for a message that waits for it (`typeHeld`).
    if target.runsUnattended, !target.isResolved, graph.nodes[id: nodeID] != nil {
      ensureSession(target)
      try? await Task.sleep(for: Self.respawnedSessionSettle)
      if Task.isCancelled { return .staged(reason: "deadline") }
      let second = await deliverToSession(target, message, id: id)
      if second == .delivered { return .typed }
      if Task.isCancelled { return .staged(reason: "deadline") }
      if second == .maybe { return stageMaybeTyped(message, to: target) }
    }
    return .untyped(reason: "delivery-failed")
  }

  private func stageUntyped(_ message: String, to target: LoopNode) {
    recordMemory(target.id, "while you were away: \(message)")
    onAnnounceError?(
      "delivery to \(target.title)'s session failed — message staged to its memory; "
        + "it will read it when it next wakes")
  }

  @discardableResult
  private func stageMaybeTyped(_ message: String, to target: LoopNode) -> TypingOutcome {
    recordMemory(target.id, "\(Self.mayBeThereTwice): \(message)")
    onAnnounceError?(
      "delivery to \(target.title)'s session could not be confirmed — message staged to its "
        + "memory; it may see it twice")
    return .staged(reason: "maybe-typed")
  }

  /// `GraphCommand.broadcastMessage`, as one operation over the whole tree rather than a
  /// recursion through `runInSubGraph`: a child store would write its own letter and raise
  /// its own summary, so a graph with two composites got three letters and a banner per
  /// level. Workers are sent to with this graph's path, the one piloting launched their
  /// sessions with. The sends run concurrently for the reason `restart`'s kills do: each
  /// one is paced in chunks, and a dozen in sequence would hold this actor for as long as
  /// they add up to.
  ///
  /// Every loop is addressed, not only the ones the graph last read as live: a finished
  /// loop whose session is still up was left out without a word while `node send` reached
  /// it. Each target is treated as `deliverAdHocMessage` treats one — a live loop or a
  /// finished one with a session is typed into, a live unattended loop's dead session is
  /// relaunched and retried once, and the rest are staged to memory. Stopped, stalled and
  /// blocked loops are staged rather than typed into: a message in a paused session can
  /// restart the work, and relaunching a blocked one would run it before its upstream.
  /// Finished loops are counted in the summary rather than named, or every broadcast's
  /// banner would list the graph's whole history.
  private func broadcastMessage(_ text: String, from senderID: UUID?) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      announceError("broadcast not sent: empty message")
      return
    }
    let targets = graph.broadcastTargets.filter { $0.id != senderID }
    guard !targets.isEmpty else { return }
    recordMailroomCommunication(
      from: senderID, to: "all", text: trimmed, topic: "direct", wasWritten: true)
    let sender = senderID.flatMap { id in graph.nodesAtAnyDepth.first { $0.id == id }?.title }
    let message = "[graphcode] \(sender.map { "\($0): " } ?? "")\(trimmed)"
    if RelayApplication.current != nil {
      for target in targets {
        queueSend(
          SavedMail.Send(id: UUID(), nodeID: target.id, text: message, isBroadcast: true))
      }
      markRelayed()
      return
    }
    let typeable = targets.filter { target in
      MessageBus.deliverability(to: target) == nil
        || ((target.state == .succeeded || target.state == .failed)
          && target.backend.capabilities.supportsMidSessionInput)
    }
    var delivered = await typeConcurrently(message, into: typeable)
    let revivable = typeable.filter {
      ![.typed, .maybeTyped].contains(delivered[$0.id]) && $0.runsUnattended
        && MessageBus.deliverability(to: $0) == nil
    }
    if !revivable.isEmpty {
      revivable.forEach(ensureSession)
      try? await Task.sleep(for: Self.respawnedSessionSettle)
      delivered.merge(await typeConcurrently(message, into: revivable)) { $1 }
    }
    let missed = targets.filter { delivered[$0.id] != .typed }
    guard !missed.isEmpty else { return }
    for target in missed {
      let away =
        delivered[target.id] == .maybeTyped ? Self.mayBeThereTwice : "while you were away"
      recordMemory(target.id, "\(away): \(message)")
    }
    let finished = missed.filter(\.isResolved).count
    var staged = missed.filter { !$0.isResolved }.map(\.title)
    if finished > 0 {
      staged.append(finished == 1 ? "1 finished loop" : "\(finished) finished loops")
    }
    announceError(
      "broadcast reached \(targets.count - missed.count) of \(targets.count) loops — staged to "
        + "the memory of \(staged.joined(separator: ", ")); they will read it when they next "
        + "wake")
  }

  private func typeConcurrently(_ message: String, into targets: [LoopNode]) async
    -> [UUID: MessageDelivery]
  {
    guard let onDeliverMessage, !targets.isEmpty else { return [:] }
    sessionEndCandidates.subtract(targets.map(\.id))
    for target in targets { await renewChat(target, because: .message) }
    let path = effectPath
    return await withTaskGroup(of: (UUID, MessageDelivery).self) { group in
      for target in targets {
        group.addTask { (target.id, await onDeliverMessage(target, message, path)) }
      }
      var results: [UUID: MessageDelivery] = [:]
      for await (id, landed) in group { results[id] = landed }
      return results
    }
  }

  /// Long enough for a relaunched session to exist and start its agent's boot, short
  /// enough that the send's own chunk beats dominate the retry's latency. The retry is
  /// still best-effort: a session slow to accept input fails it and the message is
  /// staged, exactly as before.
  static let respawnedSessionSettle: Duration = .seconds(3)

  /// Whether a follow-up to this node joins the queue rather than being typed now.
  /// Every live target does; only one the bus cannot reach at all falls through to the
  /// ordinary staged-to-memory path.
  ///
  /// This used to answer from the **cached** `node.presence` the poll last wrote, while
  /// the drain took a live reading of its own — two readings of one question, and a
  /// follow-up staged while they disagreed was typed in ahead of three already queued
  /// (issue #311). Arrival order is the only promise a queue makes, so the drain's
  /// reading is now the single decision point and this one has no presence in it.
  /// Nothing waits longer for it: `handle` ends in a drain, so a follow-up to an idle
  /// target is queued and handed over inside the same call — behind whatever was
  /// already queued for that target, which is the whole difference.
  private func deliversLater(to target: LoopNode) -> Bool {
    switch MessageBus.deliverability(to: target) {
    case .targetBusyWithACheck, nil: return true
    default: return false
    }
  }

  /// Delivers queued follow-ups whose targets have finished their turn. Called wherever
  /// the store settles, and from the presence poll — the reading that says "idle" is
  /// the reading this waits for. A target that resolved or died is simply dropped from
  /// the queue: its memory log has carried the message since it was staged.
  /// The memory record a deferred follow-up leaves, written the first time it is really
  /// put back rather than when it was queued. Every live target's follow-up now joins
  /// the queue and `handle` ends in a drain, so a message to an idle session is queued
  /// and handed over inside the same call: a log line saying it was staged would
  /// describe a wait that never happened, and a watcher's log would gain one per post it
  /// was woken for. Anything that does wait is recorded before the pass that deferred it
  /// ends. The floor under all of it is the board: a peer's message is mirrored onto
  /// the Mailroom when it is sent and a watcher's wake is *about* a post already there,
  /// so the content survives a daemon that dies mid-pass either way — this line is what
  /// puts it in front of the loop's next wake without it having to go looking.
  private func staged(_ pending: PendingFollowUp) -> PendingFollowUp {
    guard !pending.recorded else { return pending }
    recordMemory(pending.nodeID, "follow-up staged: \(pending.text)")
    var recorded = pending
    recorded.recorded = true
    return recorded
  }

  /// Such a follow-up leaves the queue as a typed one does: the queue would type it again.
  private func keepMaybeTyped(_ pending: PendingFollowUp) {
    guard !pending.recorded else { return }
    recordMemory(pending.nodeID, "\(Self.mayBeThereTwice): \(pending.text)")
  }

  private var savesQueuedMail: Bool {
    subGraphDepth == 0 && !isClosed && (RemoteDaemons.isServing || loadedSavedMail || hasHeldMail)
  }

  /// Everything still owed, in order, wherever a drain in progress is holding it.
  private var queuedMail: SavedMail {
    let inFlight = drainInFlight.map { [$0] } ?? []
    return SavedMail(
      followUps: (drainDeferred + inFlight + drainBatch + pendingFollowUps).map(\.saved),
      sends: savedSends, relayed: unrecordedRelayed)
  }

  private func persistGraph() {
    guard !isRetired else { return }
    onGraphChanged?(graphToWrite())
  }

  private func graphToWrite() -> LoopGraph {
    guard savesQueuedMail else { return graph }
    let mail = queuedMail
    writtenMail = mail
    if mail != securedMail { securedMail = nil }
    return graph.carrying(mail)
  }

  /// Waits until every post is in the file. A client takes the first graph it sees after its
  /// post for the answer, whichever command sent it, so none leaves here before that.
  private func savePosts() async -> Bool {
    guard let newest = unsavedPost, let onSave, !isRetired else { return true }
    let attempt = DeliveryAttempt()
    onSave(graphToWrite()) { saved in Task { await attempt.complete(saved) } }
    let saved = await withDeadline(mailSaveDeadline) { await attempt.wait() } ?? false
    if unsavedPost == newest { unsavedPost = nil }
    if !saved {
      DaemonLog.shared.record("post-save-failed", DaemonRequestContext.fields)
    }
    return saved
  }

  /// Puts the queue on the disk if it is not already there, and says whether it is.
  ///
  /// Asked before a follow-up is acknowledged, and again as soon as one has been typed. A
  /// crash in the moment between typing and this save types that one message again: the
  /// other order would lose it.
  @discardableResult
  private func secureQueuedMail() async -> Bool {
    guard savesQueuedMail, let onSaveDurably else { return true }
    let mail = queuedMail
    guard mail != securedMail else { return true }
    writtenMail = mail
    let attempt = DeliveryAttempt()
    onSaveDurably(graph.carrying(mail)) { saved in Task { await attempt.complete(saved) } }
    let saved = await withDeadline(mailSaveDeadline) { await attempt.wait() } ?? false
    if saved {
      if writtenMail == mail { securedMail = mail }
      mailSaveHasFailed = false
    } else if !mailSaveHasFailed {
      mailSaveHasFailed = true
      DaemonLog.shared.record(
        "mail-save-failed",
        DaemonRequestContext.fields + [("queued", String(mail.followUps.count))])
    }
    return saved
  }

  // MARK: - Commands from other machines

  /// Applies a command another machine's daemon sent, and answers `applied` only once its
  /// result and its id are on the disk together. `RelayReceiver` calls this: it is what
  /// keeps one id from being applied twice at the same time.
  func applyRelayed(_ relayed: RelayedCommand) async -> RelayReply {
    guard savesQueuedMail, !isRetired, RemoteDaemons.isServing else {
      return .retryLater("this daemon is not taking commands from other machines")
    }
    if !unrecordedRelays.contains(relayed.id) {
      if relayed.command.maySaveForLater {
        let application = await RelayApplication.applying(relayed.id) {
          _ = await handle(relayed.command, broadcastErrors: false)
        }
        if let refusal = application.refusal { return .refused(refusal) }
      } else {
        // Noted first, because the command saves the graph as it goes. A crash in here can
        // leave the id without its result, never a result that a retry would add again.
        unrecordedRelayed.append(SavedMail.Relayed(id: relayed.id, posts: []))
        let result = await handle(relayed.command, broadcastErrors: false)
        if case .rejected(let message, _) = result {
          forgetRelayed([relayed.id])
          return .refused(message)
        }
      }
    }
    guard await secureQueuedMail() else {
      return .retryLater("the command could not be saved to disk")
    }
    return .applied
  }

  /// Starts typing what `applyRelayed` saved, and shows it to this store's clients.
  func deliverRelayed() {
    track("saved messages being delivered") {
      await self.startSavedSends()
      await self.broadcast()
      await self.drainAndBroadcast(unlessStillAt: self.graph)
    }
  }

  var unrecordedRelays: Set<UUID> { Set(unrecordedRelayed.map(\.id)) }

  /// These are in the ledger, so the graph file need not carry them any longer.
  func forgetRelayed(_ ids: Set<UUID>) {
    unrecordedRelayed.removeAll { ids.contains($0.id) }
  }

  /// Notes the id of the command being applied. Called in the same step that changes the
  /// graph, so that no save can hold one without the other.
  private func markRelayed() {
    guard subGraphDepth == 0, let relay = RelayApplication.current, relay.refusal == nil,
      !unrecordedRelays.contains(relay.id)
    else { return }
    unrecordedRelayed.append(SavedMail.Relayed(id: relay.id, posts: relay.posts))
  }

  private func queueSend(_ send: SavedMail.Send) {
    if let followUps {
      followUps.append(send)
    } else {
      savedSends.append(send)
    }
  }

  /// Types what `typeAfterAcknowledging` types for a local sender, in the same per-session
  /// order, except that each message stays on the disk until it has been typed or staged.
  private func startSavedSends() {
    for send in savedSends
    where !heldSends.contains(send.id) && startedSends.insert(send.id).inserted {
      let previous = sessionTyping[send.nodeID]?.task
      let token = UUID()
      let task = Task { [self] in
        await previous?.value
        guard ending == nil else {
          sessionTyping.removeValue(forKey: send.nodeID)
          return
        }
        if heldSends.contains(send.id) {
          await typeHeld(send.nodeID, isAsked: true)
        } else if savedSends.contains(where: { $0.id == send.id }) {
          await type(send)
        }
        if !heldSends.contains(send.id) { savedSends.removeAll { $0.id == send.id } }
        startedSends.remove(send.id)
        await secureQueuedMail()
        if sessionTyping[send.nodeID]?.token == token {
          sessionTyping.removeValue(forKey: send.nodeID)
        }
        if pendingFollowUps.contains(where: { $0.nodeID == send.nodeID }) {
          await drainPendingFollowUps()
        }
      }
      sessionTyping[send.nodeID] = (token, task)
    }
  }

  private func type(_ send: SavedMail.Send) async {
    guard let target = Self.locate(send.nodeID, in: graph)?.node else { return }
    guard MessageBus.deliverability(to: target) != nil else {
      await typeLogged(
        send.text, to: target.id, resolved: false, context: [("relayed", send.id.uuidString)],
        saved: send)
      return
    }
    // As `broadcastMessage` has it: a paused session is not typed into by a broadcast.
    let mayType =
      target.backend.capabilities.supportsMidSessionInput
      && (!send.isBroadcast || target.state == .succeeded || target.state == .failed)
    var hasSession = false
    if mayType {
      hasSession =
        await withDeadline(livenessDeadline) { await self.hasSessionToTypeInto(target) } ?? false
    }
    let wakes = send.isBroadcast ? false : await canReachByWaking(target)
    if hasSession || wakes {
      await typeLogged(
        send.text, to: target.id, resolved: true, mayWake: !send.isBroadcast,
        context: [("relayed", send.id.uuidString)], saved: send)
    } else {
      recordMemory(target.id, "while you were away: \(send.text)")
    }
  }

  private func appendPendingFollowUp(_ followUp: PendingFollowUp) {
    if let followUps {
      followUps.append(followUp)
      return
    }
    hasHeldMail = true
    pendingFollowUps.append(followUp)
    if followUpBackoffStep > 0 {
      followUpBackoffStep = 0
      followUpPoller?.cancel()
      followUpPoller = nil
    }
  }

  private func nextFollowUpPollDelay() -> Duration {
    Self.followUpPollDelay(
      forProjectPath: graph.project.path,
      backoffStep: followUpBackoffStep,
      baseOverride: followUpPollIntervalOverride,
      maxOverride: followUpPollMaxIntervalOverride)
  }

  private func syncFollowUpPoller() {
    guard subGraphDepth == 0, !isRetired, onReadPresence != nil,
      hasWaitingFollowUps
    else {
      followUpPoller?.cancel()
      followUpPoller = nil
      followUpBackoffStep = 0
      return
    }
    guard followUpPoller == nil else { return }
    followUpPoller = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let delay = await self.nextFollowUpPollDelay()
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        await self.tick("queued messages being delivered") {
          await self.pollPendingFollowUpsTick()
        }
      }
    }
  }

  private func pollPendingFollowUpsTick() async {
    guard hasWaitingFollowUps else {
      syncFollowUpPoller()
      return
    }
    if let location = RemoteProjectLocation.parse(projectPath: graph.project.path),
      location.isCodespace
    {
      let running = await onCodespaceRunning(location.host)
      guard !Task.isCancelled, hasWaitingFollowUps else {
        syncFollowUpPoller()
        return
      }
      guard running else {
        followUpBackoffStep = min(followUpBackoffStep + 1, 16)
        syncFollowUpPoller()
        return
      }
    }
    let stepBefore = followUpBackoffStep
    await drainPendingFollowUps()
    if hasWaitingFollowUps, followUpBackoffStep == stepBefore {
      followUpBackoffStep = min(followUpBackoffStep + 1, 16)
    }
    syncFollowUpPoller()
  }

  private func drainPendingFollowUps() async {
    await typePendingFollowUps()
    await secureQueuedMail()
  }

  private func typePendingFollowUps() async {
    guard !pendingFollowUps.isEmpty else {
      syncFollowUpPoller()
      return
    }
    let taken = Date()
    if let held = drainLease {
      let heldFor = taken.timeIntervalSince(held)
      guard heldFor >= drainLeaseDuration.timeInterval else { return }
      // The line that stops frozen and working looking identical. A drain past its lease
      // has hung somewhere this store could not bound — the delivery chain, most likely
      // — and #289's diagnostics are where that becomes visible instead of being
      // inferred from mail that never came.
      DaemonLog.shared.record(
        "drain-stall",
        DaemonRequestContext.fields + [
          ("held_ms", DaemonLog.milliseconds(heldFor)),
          ("queued", String(pendingFollowUps.count)),
        ])
      pendingFollowUps = drainDeferred + drainBatch + pendingFollowUps
      drainBatch = []
      drainInFlight = nil
      drainDeferred = []
    }
    let owner = UUID()
    drainLease = taken
    drainOwner = owner
    // Released only if it is still ours: a successor that took over after this lease
    // expired must not have its own lease cleared by the drain it replaced finally
    // returning — the mistake `RemoteEnsureGate.end(_:token:)` documents.
    defer {
      if drainOwner == owner {
        drainOwner = nil
        drainLease = nil
        drainBatch = []
        drainInFlight = nil
        drainDeferred = []
      }
      syncFollowUpPoller()
    }
    // Taken and cleared in one actor step, delivered from the local batch. Anything
    // queued while a delivery below is suspended lands in `pendingFollowUps` untouched
    // and is folded back in behind the retries at the end — never overwritten.
    let batch = pendingFollowUps
    pendingFollowUps = []
    drainBatch = batch
    var remaining: [PendingFollowUp] = []
    var index = 0
    // Folded back on the way out of every path, not only the one that runs to the end:
    // the walk holds the whole queue in locals, and the stable-release check's reading
    // of the wedge was that a drain which never returns strands them there. It cannot
    // now — the reading below is bounded — but what the pass did not resolve belongs on
    // the queue rather than in a variable about to go out of scope, whatever the exit.
    defer {
      if drainOwner == owner {
        var retained: [PendingFollowUp] = []
        for pending in remaining + Array(batch[index...]) {
          if let confirmed = completedTimedOutDeliveries.removeValue(forKey: pending.id) {
            if !confirmed { retained.append(staged(pending)) }
          } else {
            retained.append(pending)
          }
        }
        pendingFollowUps = retained + pendingFollowUps
      }
    }
    // One reading per target per pass, taken the first time this pass reaches that
    // target and reused for the rest of its queue. Reading again between items is what
    // let a turn ending *mid-drain* reorder the queue: three messages for one loop went
    // out as [2, 3, 1] because the first was read while the session was still busy and
    // the next two after it went idle. One drain produces that on its own, so #309's
    // non-reentrancy guard cannot see it — and it is the [#357-before-#347] ordering
    // issue #304 was filed for. A reading taken once cannot disagree with itself, so
    // the batch either goes out in order or waits together for the next pass. It also
    // costs one probe per target rather than one per message.
    var readings: [UUID: Presence] = [:]
    var livenessReadings: [UUID: SessionLiveness] = [:]
    var resumedThisPass: Set<UUID> = []
    var resumeFailedThisPass: Set<UUID> = []
    while index < batch.count, !work.isClosed {
      guard drainOwner == owner else { return }
      let pending = batch[index]
      index += 1
      drainBatch = Array(batch[index...])
      drainInFlight = pending
      if pendingDeliveryAttempts.contains(pending.id) {
        drainInFlight = nil
        remaining.append(pending)
        drainDeferred = remaining
        continue
      }
      let target = Self.locate(pending.nodeID, in: graph)
      guard let node = target?.node, !node.isResolved else {
        // Its work is over, but the message must not go with the queue entry: the log is
        // what the loop's next wake reads, and for a resolved loop that is all there is.
        if !pending.recorded, target != nil {
          recordMemory(pending.nodeID, "while you were away: \(pending.text)")
        }
        drainInFlight = nil
        continue
      }
      // A watcher's wake is only owed while the watch that asked for it stands and the
      // post is unread: `mail watch --off` after the wake was staged, an inbox that has
      // since read past the post, or a watch re-scoped to another topic — the wakes the
      // abandoned topic staged are not this watcher's mail any more — all mean the wake
      // has nothing left to say. A post the room has since evicted has nothing to point
      // at either.
      if let postID = pending.watchedPostID {
        guard let watch = node.mailroomWatch, (node.lastMailroomRead ?? 0) < postID,
          let post = (target?.composites.last?.subGraph?.mailroom ?? graph.mailroom)
            .first(where: { $0.id == postID }), watch.matches(post.topic)
        else {
          drainInFlight = nil
          continue
        }
      }
      switch MessageBus.deliverability(to: node) {
      case .targetBusyWithACheck:
        remaining.append(staged(pending))
        drainDeferred = remaining
        drainInFlight = nil
        continue
      case .some:
        if !pending.recorded {
          recordMemory(pending.nodeID, "while you were away: \(pending.text)")
        }
        drainInFlight = nil
        continue
      case nil:
        break
      }
      // A `node send` still being typed into this session was sent first.
      if sessionTyping[pending.nodeID] != nil {
        remaining.append(staged(pending))
        drainDeferred = remaining
        drainInFlight = nil
        continue
      }
      // One bounded liveness answer per target per pass, taken before presence (an absent
      // session reads neither idle nor busy, and must not wait forever behind that) and
      // passed down to the send so it is not asked again. Unknown is held and staged, never
      // typed into however idle a presence reads; a session that is now definitely absent is
      // resumed once for the items that carry that policy, and they are kept for it. Without
      // a liveness hook none of this applies and the drain behaves as it always has.
      var liveness: SessionLiveness?
      if onSessionLiveness != nil {
        if let seen = livenessReadings[pending.nodeID] {
          liveness = seen
        } else {
          let fresh = await sessionLiveness(of: node)
          guard drainOwner == owner else { return }
          livenessReadings[pending.nodeID] = fresh
          liveness = fresh
        }
        if liveness == .unknown {
          noteDeferredOnUnknown(pending.nodeID, "a queued follow-up")
          remaining.append(staged(pending))
          drainDeferred = remaining
          drainInFlight = nil
          continue
        }
        if liveness == .absent, pending.resumesIfAbsent || resumedThisPass.contains(node.id) {
          let cooling = queuedResumeAt[node.id].map { Date().timeIntervalSince($0) < 30 } ?? false
          if !cooling, resumedThisPass.insert(node.id).inserted {
            queuedResumeAt[node.id] = Date()
            let resumed: Bool
            if let onResumeSession {
              resumed = await onResumeSession(node, graph.project.path)
            } else {
              ensureSession(node)
              resumed = true
            }
            guard drainOwner == owner else { return }
            if !resumed { resumeFailedThisPass.insert(node.id) }
          }
          if resumeFailedThisPass.contains(node.id) {
            // Could not be brought back: the message goes to memory for its next wake
            // rather than being retried against a session that will not come.
            if !pending.recorded {
              recordMemory(pending.nodeID, "while you were away: \(pending.text)")
            }
          } else {
            remaining.append(pending)
            drainDeferred = remaining
          }
          drainInFlight = nil
          continue
        }
      }
      if liveness == .absent, pending.isDirect, !isRemoteProject,
        waitsForSession(node.id)
      {
        // Before the save in `hold`, or a crash after it finds the message in both lists.
        drainInFlight = nil
        await hold(
          .init(id: pending.id, nodeID: node.id, text: pending.text, isBroadcast: false))
        typeInTurn(node.id) { await $0.typeHeld(node.id, isAsked: true) }
        guard drainOwner == owner else { return }
        continue
      }
      let presence: Presence
      if let known = readings[pending.nodeID] {
        presence = known
      } else {
        presence =
          await presenceReading(of: node)?.presence ?? node.presence?.presence ?? .unknown
        readings[pending.nodeID] = presence
      }
      // `.idle` and nothing else, which is what makes a timed-out read safe: `.unknown`
      // is not a state, so the message stays queued for a pass that gets an answer.
      guard presence == .idle else {
        remaining.append(staged(pending))
        drainDeferred = remaining
        drainInFlight = nil
        continue
      }
      pendingDeliveryAttempts.insert(pending.id)
      let attempt = DeliveryAttempt()
      let delivered = await withDeadline(deliveryDeadline) {
        let outcome = await self.deliverToSession(
          node, pending.text, id: pending.id, liveness: liveness)
        if outcome == .maybe { await self.keepMaybeTyped(pending) }
        let result = outcome == .delivered || outcome == .maybe
        await attempt.complete(result)
        return result
      }
      guard drainOwner == owner else { return }
      guard let delivered else {
        remaining.append(pending)
        drainDeferred = remaining
        track("a message being typed") {
          let result = await attempt.wait()
          await self.finishTimedOutDelivery(pending.id, confirmed: result)
          // A failure learned this late has no command to ride the drain of; without
          // its own it waits for the next poll to retry, or for good if none comes.
          if result { await self.secureQueuedMail() } else { await self.drainPendingFollowUps() }
        }
        DaemonLog.shared.record(
          "delivery-stall",
          DaemonRequestContext.fields + [
            ("node", node.id.uuidString),
            ("deadline_ms", DaemonLog.milliseconds(deliveryDeadline.timeInterval)),
          ])
        drainInFlight = nil
        continue
      }
      pendingDeliveryAttempts.remove(pending.id)
      if !delivered {
        DaemonLog.shared.record(
          "delivery-stall",
          DaemonRequestContext.fields + [
            ("node", node.id.uuidString),
            ("deadline_ms", DaemonLog.milliseconds(deliveryDeadline.timeInterval)),
          ])
        remaining.append(staged(pending))
        drainDeferred = remaining
        if !pending.recorded {
          announceError(
            "delivery to \(node.title)'s session failed — follow-up retained for retry")
        }
      }
      drainInFlight = nil
      if delivered {
        await secureQueuedMail()
        guard drainOwner == owner else { return }
      }
    }
  }

  /// The abandoned send's verdict, whenever it comes. Confirmed means the session got
  /// the text, late, so the item leaves the queue and is never sent again. Not confirmed
  /// means the transport failed, and the item is what a fast failure is: staged to memory
  /// once and kept on the queue, in its place, for the next pass. `staged(_:)` returns
  /// the recorded copy rather than enqueueing it — dropping that return was how a
  /// timed-out failure silently left the queue while a prompt one stayed.
  private func finishTimedOutDelivery(_ id: UUID, confirmed: Bool) {
    guard pendingDeliveryAttempts.remove(id) != nil else { return }
    if let index = pendingFollowUps.firstIndex(where: { $0.id == id }) {
      if confirmed {
        pendingFollowUps.remove(at: index)
      } else {
        pendingFollowUps[index] = staged(pendingFollowUps[index])
      }
      syncFollowUpPoller()
    } else {
      completedTimedOutDeliveries[id] = confirmed
    }
  }

  private func announceError(_ message: String) {
    if let relay = RelayApplication.current {
      relay.refuse(message)
      return
    }
    CommandRefusals.current?.add(message)
    pendingErrors.append(message)
  }

  /// A refusal that is one client's business: changing nothing, it has no `.graphChanged`
  /// to acknowledge it, so the asker's CLI hears only this — and a bystander parked on
  /// its own verdict would take a broadcast copy for one (`mailroomInbox` does the same).
  /// Without a v1 requester to answer, it falls back to the broadcast.
  private func refuse(_ message: String, to connectionID: UUID?) async {
    guard let connectionID, connections[connectionID] != nil else {
      announceError(message)
      return
    }
    CommandRefusals.current?.add(message)
    _ = await send(.errorOccurred(message), to: connectionID)
    onAnnounceError?(message)
  }

  private func reject(
    _ message: String,
    broadcastErrors: Bool
  ) async -> GraphStoreCommandResult {
    announceError(message)
    await drainAndBroadcast(broadcastErrors: broadcastErrors)
    return .rejected(message: message, graph: graph)
  }

  private func unblockIfStillIdle(_ nodeID: UUID) {
    guard let state = Self.edgeTargetReadiness(nodeID, in: graph) else { return }
    setNodeState(nodeID, state)
  }

  private static func edgeTargetReadiness(_ nodeID: UUID, in graph: LoopGraph) -> LoopState? {
    guard graph.nodes[id: nodeID]?.state == .idle || graph.nodes[id: nodeID]?.state == .blocked
    else { return nil }
    let stillBlocked = graph.edges.contains {
      $0.to == nodeID && $0.kind.blocksTarget && !$0.fired
    }
    return stillBlocked ? .blocked : .idle
  }

  // MARK: - Goal-based stop-condition polling

  /// docs/05-orchestrator.md#responsibilities item 4: evaluate a goal's stop condition
  /// periodically, *without* gating every turn. Only a node with a machine predicate
  /// gets a poller — a goal stated only in prose resolves when its session exits, the
  /// same way every other loop does.
  ///
  /// This is scheduling, which `GraphStore` otherwise avoids, and the distinction is
  /// worth being precise about: the earlier timers this store dropped *drove the work*
  /// headlessly, leaving nothing to attach to. This one only asks an outside question
  /// about work that is running in a perfectly ordinary session the whole time.
  private func armGoalPoller(for node: LoopNode) {
    // A sub-graph store is built per command; a timer armed here dies with it, so the
    // request is handed up to the store that owns recurrence for this loop. The parent
    // applies the pilot gate — an unpiloted composite's loops are templates, and a
    // poller that resolved a template's goal would mark work done that never ran.
    if subGraphDepth > 0 {
      recurrence?.append(.armGoalPoller(node))
      return
    }
    guard let goal = node.goal else { return }
    // Three independent reasons to poll: a predicate to evaluate, a stall bound to
    // enforce, or a token budget to hold the line on. A goal stated only in prose still
    // deserves "this should have finished by now" if its author gave it a bound.
    let hasPredicate =
      goal.effectivePredicate != nil && (onEvaluatePredicate != nil || onCheckPredicate != nil)
    let hasBudget = goal.tokenBudget != nil && onReadUsage != nil
    // Nod's goal is a field rather than a typed directive, but its evaluator records a
    // verdict all the same.
    let hasVerdict =
      goal.effectivePredicate == nil && onReadGoalVerdict != nil
      && (node.backend.capabilities.goalDirective != nil || node.backend == .nod)
    guard hasPredicate || hasVerdict || goal.stallAfterSeconds != nil || hasBudget else { return }
    goalPollers[node.id]?.cancel()
    let nodeID = node.id
    let interval = max(1, goal.pollIntervalSeconds)
    goalPollers[nodeID] = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(interval))
        guard !Task.isCancelled else { return }
        await self?.tickGoal(nodeID)
      }
    }
  }

  private func cancelGoalPoller(_ nodeID: UUID) {
    if subGraphDepth > 0 {
      recurrence?.append(.cancelGoalPoller(nodeID))
      return
    }
    goalPollers.removeValue(forKey: nodeID)?.cancel()
    // The caches ride the poller's lifecycle: a resolved node needs none of them, and
    // an update that changed the predicate must not skip the new command on the old
    // tree's fingerprint, suppress its first failure as "already relayed", or count
    // the old tree's re-awake as spent.
    goalCache.clear(for: nodeID)
  }

  // MARK: - Recurrence for sub-graph loops

  private func tickGoal(_ nodeID: UUID) async {
    await tick("a goal check") { await evaluateGoalDescending(nodeID) }
  }

  private func tickHeartbeat(_ nodeID: UUID) async {
    await tick("a heartbeat") { await deliverHeartbeatDescending(nodeID) }
  }

  /// One poller tick, wherever the loop lives. Pollers are armed here on the project
  /// store — including for loops inside composites, which per-command sub-graph stores
  /// cannot hold — so the tick descends into the owning sub-graph when the id names no
  /// loop of this graph's own.
  private func evaluateGoalDescending(_ nodeID: UUID) async {
    if graph.nodes[id: nodeID] != nil {
      await evaluateGoal(nodeID)
      return
    }
    guard let owner = graph.nodes.first(where: { $0.subGraph?.containsAtAnyDepth(nodeID) == true }),
      let subGraph = owner.subGraph
    else {
      // The loop is gone from the tree; nothing left to tick at.
      cancelGoalPoller(nodeID)
      return
    }
    let effects = SubGraphEffects()
    let child = subGraphStore(for: subGraph, effects: effects)
    await child.evaluateGoalDescending(nodeID)
    await settle(child: child, ownerID: owner.id, effects: effects)
  }

  /// The heartbeat timer's descent — same shape, same reasoning, see
  /// `evaluateGoalDescending`.
  private func deliverHeartbeatDescending(_ nodeID: UUID) async {
    if graph.nodes[id: nodeID] != nil {
      await deliverHeartbeat(nodeID)
      return
    }
    guard let owner = graph.nodes.first(where: { $0.subGraph?.containsAtAnyDepth(nodeID) == true }),
      let subGraph = owner.subGraph
    else {
      cancelHeartbeat(nodeID)
      return
    }
    let effects = SubGraphEffects()
    let child = subGraphStore(for: subGraph, effects: effects)
    await child.deliverHeartbeatDescending(nodeID)
    await settle(child: child, ownerID: owner.id, effects: effects)
  }

  private var remoteProjectPathForSubGraphs: String? {
    RemoteProjectLocation.parse(projectPath: effectPath) == nil ? nil : effectPath
  }

  /// A child store built for one tick of recurrence — the same construction
  /// `runInSubGraph` uses, sharing the goal cache so a one-shot evaluation inherits the
  /// fingerprints and failure tails of every evaluation before it. Without the shared
  /// cache, a failing predicate would be relayed to the session afresh on every poll.
  private func subGraphStore(for subGraph: LoopGraph, effects: SubGraphEffects) -> GraphStore {
    GraphStore(
      graph: subGraph,
      onTerminateSession: onTerminateSession,
      onRestartSession: onRestartSession,
      onEvaluatePredicate: onEvaluatePredicate,
      onCheckPredicate: onCheckPredicate,
      onDeliverMessage: onDeliverMessage,
      onDeliverHeartbeat: onDeliverHeartbeat,
      onAwaitRenameWindow: onAwaitRenameWindow,
      onCaptureScript: onCaptureScript,
      onReadUsage: onReadUsage,
      onReadSessionTitle: onReadSessionTitle,
      onReadCurrentSessionTitle: onReadCurrentSessionTitle,
      onReadPresence: onReadPresence,
      onReadGoalVerdict: onReadGoalVerdict,
      onSessionAlive: onSessionAlive,
      onSessionLiveness: onSessionLiveness,
      onAppendMemory: onAppendMemory,
      onRemoveMemory: onRemoveMemory,
      onSyncSessionTitle: onSyncSessionTitle,
      onReadAppliedSessionTitle: onReadAppliedSessionTitle,
      onRecordAppliedSessionTitle: onRecordAppliedSessionTitle,
      onRemoveSessionTitle: onRemoveSessionTitle,
      onRefinePlaybook: onRefinePlaybook,
      onRollbackPlaybook: onRollbackPlaybook,
      onAnnounceError: effects.errors.append,
      onLoopsCreated: onLoopsCreated,
      onMailroomEnabled: onMailroomEnabled,
      goalCache: goalCache,
      work: work,
      recurrence: effects.recurrence,
      followUps: effects.followUps,
      remoteProjectPath: remoteProjectPathForSubGraphs,
      subGraphDepth: subGraphDepth + 1)
  }

  /// Writes a tick's mutations back into the persisted tree, rolls the composite up,
  /// and settles what the child handed up — errors re-announced, recurrence applied.
  private func settle(child: GraphStore, ownerID: UUID, effects: SubGraphEffects) async {
    for message in effects.errors.drained {
      announceError(message)
    }
    processRecurrence(effects.recurrence)
    let written = await child.graph
    graph.nodes[id: ownerID]?.subGraph = written
    effects.followUps.drained.forEach(appendPendingFollowUp)
    rollUpComposite(ownerID)
    await drainAndBroadcast()
  }

  /// Applies the recurrence requests a child store handed up, in order — an update's
  /// cancel-then-rearm must land as a pair or a `--poll` change kills its own poller.
  /// At depth this store is itself a per-command child, so requests keep travelling up.
  private func processRecurrence(_ sink: RecurrenceSink) {
    for request in sink.drained {
      if subGraphDepth > 0 {
        recurrence?.append(request)
        continue
      }
      switch request {
      case .armGoalPoller(let node):
        guard pilotedCompositeDirectlyContains(node.id) else { continue }
        armGoalPoller(for: node)
      case .armHeartbeat(let node):
        guard pilotedCompositeDirectlyContains(node.id) else { continue }
        armHeartbeat(for: node)
      case .cancelGoalPoller(let nodeID):
        cancelGoalPoller(nodeID)
      case .cancelHeartbeat(let nodeID):
        cancelHeartbeat(nodeID)
      }
    }
  }

  /// Whether the composite whose sub-graph *directly* holds `nodeID` has been piloted
  /// or armed — the gate on recurrence handed up from a child store. A piloted outer
  /// composite does not make an unpiloted inner one live: its loops have no sessions.
  private func pilotedCompositeDirectlyContains(_ nodeID: UUID) -> Bool {
    func search(_ nodes: some Collection<LoopNode>) -> Bool {
      for node in nodes {
        guard let sub = node.subGraph else { continue }
        if sub.nodes.contains(where: { $0.id == nodeID }) {
          return node.pilotState == .piloted || node.pilotState == .armed
        }
        if search(sub.nodes) { return true }
      }
      return false
    }
    return search(graph.nodes)
  }

  /// Arms recurrence for the loops a piloted or armed composite brought live — its
  /// direct children only, since piloting starts sessions one level at a time.
  private func armRecurrence(for children: some Collection<LoopNode>) {
    for child in children where child.runsUnattended && !child.isResolved {
      if child.loopType == .goalBased { armGoalPoller(for: child) }
      if child.loopType == .timeBased { armHeartbeat(for: child) }
    }
  }

  /// One poll. Called on the timer in production and directly from tests, so the
  /// resolution logic can be exercised without anything sleeping.
  ///
  /// Order matters: the stall bound is checked *before* the predicate, so a loop that
  /// has blown its bound is reported as stalled rather than spending another predicate
  /// evaluation on it.
  public func evaluateGoal(_ nodeID: UUID, now: Date = Date(), forcePredicate: Bool = false) async {
    guard let node = graph.nodes[id: nodeID], node.loopType == .goalBased, !node.isResolved,
      let goal = node.goal
    else {
      cancelGoalPoller(nodeID)
      return
    }

    if let stallAfter = goal.stallAfterSeconds,
      now.timeIntervalSince(node.createdAt) >= stallAfter
    {
      markStalled(nodeID)
      await drainAndBroadcast()
      return
    }

    // The budget is checked before the predicate for the same reason the stall bound
    // is: a loop that has blown its bound gets no further evaluations spent on it.
    if await enforceTokenBudget(nodeID, goal: goal) {
      await drainAndBroadcast()
      return
    }

    // No machine predicate: the only thing worth asking is the backend's own verdict on
    // the `/goal` it was launched with. A turn ending is never asked — it is not a verdict.
    guard let predicate = goal.effectivePredicate else {
      guard let onReadGoalVerdict,
        let verdict = await goalVerdict(of: node, onReadGoalVerdict), verdict.met,
        let current = graph.nodes[id: nodeID], !current.isResolved,
        current.goalSetAt == node.goalSetAt, current.goal?.summary == goal.summary,
        Self.verdict(verdict, isCurrentFor: current)
      else { return }
      if holdCompletion(nodeID, LoopResolution(basis: .nativeGoal, detail: verdict.detail)) {
        await drainAndBroadcast()
        return
      }
      resolveNode(
        nodeID, succeeded: true, basis: .nativeGoal,
        reason: "its backend recorded the goal as met", detail: verdict.detail,
        sessionMayStillBeLive: true)
      await drainAndBroadcast()
      return
    }
    let shellPredicate = ShellPredicate(
      command: predicate, workingDirectory: predicateWorkingDirectory(for: node))

    var fingerprint: String?
    if goal.skipsUnchangedWorkspace, !forcePredicate, let onCaptureScript {
      fingerprint = await onCaptureScript(
        ShellPredicate(
          command: Self.workspaceFingerprintCommand,
          workingDirectory: node.worktreeBinding?.worktreePath ?? effectPath))
      // Same tree the predicate already failed against — running it again buys the
      // same answer at full price *while the session is busy*: its next write is what
      // would change the tree, and until it does the answer cannot. A missing
      // fingerprint (not a git repo, capture not wired) falls through to a real run:
      // skipping is the optimisation, never the rule.
      //
      // An idle session flips the case, and there the skip is a deadlock: a goal loop
      // is the only writer of its own tree, and it only writes once woken — so
      // "waiting for the tree to change" waits on the loop that is asleep (issue #217
      // item 13). Idle plus unchanged is therefore wake-worthy, once per frozen tree:
      // the predicate runs again — the only path on which an external watcher's change
      // is ever seen — and the relay below re-delivers the failure even if it reads
      // the same as the last one, because the session that already heard it heard it
      // before its turn left the tree unmoved. After that the skip holds again until
      // the tree moves: re-delivering every poll would be a full agent turn a minute,
      // the unbounded spend the failure-tail dedup exists to prevent.
      if let fingerprint, goalCache.fingerprint(for: nodeID) == fingerprint {
        let presence = await presenceReading(of: node)?.presence ?? node.presence?.presence
        // A nil presence stays skipped: the relay only ever tells a session it can see
        // idle, so falling through would pay the predicate's price for a wake that can
        // never land. Such a loop's exits are its stall bound and its human.
        guard presence == .idle else { return }
        guard goalCache.reawakened(for: nodeID) != fingerprint else { return }
        goalCache.setReawakened(fingerprint, for: nodeID)
        goalCache.clearFeedback(for: nodeID)
      }

    }

    let outcome: PredicateOutcome
    if let onCheckPredicate {
      guard let answer = await work.check({ await onCheckPredicate(shellPredicate) }) else {
        return goalCache.clear(for: nodeID)
      }
      guard let checked = answer else { return }
      outcome = checked
    } else if let onEvaluatePredicate {
      guard let passed = await work.check({ await onEvaluatePredicate(shellPredicate) }) else {
        return goalCache.clear(for: nodeID)
      }
      outcome = PredicateOutcome(passed: passed)
    } else {
      return
    }
    // Re-check: an await means the graph could have moved under us (the node deleted,
    // or its session exited and resolved it) while the predicate was running.
    guard let current = graph.nodes[id: nodeID], !current.isResolved else { return }
    if outcome.passed {
      resolveNode(
        nodeID, succeeded: true, basis: .predicate, reason: "its goal predicate passed",
        sessionMayStillBeLive: true)
      await drainAndBroadcast()
      return
    }
    if let fingerprint { goalCache.setFingerprint(fingerprint, for: nodeID) }
    await relayPredicateFailure(to: current, predicate: predicate, outcome: outcome)
  }

  /// Imported loops deliberately drop machine-specific worktree bindings. Local
  /// predicates still belong to the graph's project, not the daemon's launch folder.
  private func predicateWorkingDirectory(for node: LoopNode) -> String? {
    if let worktreePath = node.worktreeBinding?.worktreePath { return worktreePath }
    guard RemoteProjectLocation.parse(projectPath: effectPath) == nil else { return nil }
    return effectPath
  }

  /// A verdict counts only for the goal it was recorded against. One dated before the goal
  /// was last replaced belongs to the earlier goal; an undated one is trusted only while the
  /// goal has never been replaced.
  static func verdict(_ verdict: GoalVerdict, isCurrentFor node: LoopNode) -> Bool {
    guard let setAt = node.goalSetAt else {
      return verdict.recordedAt.map { $0 >= node.createdAt } ?? true
    }
    return verdict.recordedAt.map { $0 >= setAt } ?? false
  }

  /// `HEAD` plus the dirty file list, hashed — what `GoalSpec.skipsUnchangedWorkspace`
  /// means by "unchanged". Exits non-zero outside a git repository so the capture
  /// returns nil and the skip never applies where "the tree changed" has no meaning.
  static let workspaceFingerprintCommand =
    GitLook.functions + "\n"
    + "git rev-parse --verify HEAD >/dev/null 2>&1 || exit 1; "
    + "files=$(gitlook . status --porcelain 2>/dev/null) || exit 1; "
    + "{ git rev-parse HEAD; printf '%s\\n' \"$files\"; } | cksum"

  /// Ends the loop when its reported usage has crossed its budget; returns whether it
  /// did. Reads usage fresh rather than trusting the last panel-open refresh — the
  /// nodes that pay this subprocess are exactly the ones whose author asked for the
  /// bound. A backend that reports nothing can never exhaust a budget: the sample
  /// stays nil and nil is "not reported", not zero — and not infinity either.
  ///
  /// The why lands on the node (`LoopNode.stallReason`) as well as in memory: `.stalled`
  /// alone left every surface reading the same for a blown budget and a blown deadline.
  private func enforceTokenBudget(_ nodeID: UUID, goal: GoalSpec) async -> Bool {
    guard let budget = goal.tokenBudget, budget > 0 else { return false }
    guard let node = graph.nodes[id: nodeID] else { return false }
    if let onReadUsage, let sample = await onReadUsage(node, effectPath) {
      graph.nodes[id: nodeID]?.usage = sample
    }
    guard let current = graph.nodes[id: nodeID], !current.isResolved,
      let used = current.usage?.totalTokens, used >= budget
    else { return false }

    // The same stop-by-request contract `requestStop` holds: only the loop can cancel
    // the cadence it set up, so it is told to stop — with the arithmetic, so the
    // instruction reads as enforcement rather than a change of heart. No kill fallback
    // here: an unreachable session is spending nothing *right now*, and its next wake
    // reads the exhaustion from memory.
    var asked = false
    if MessageBus.deliverability(to: current) == nil {
      asked =
        await deliverToSession(
          current, MessageBus.budgetExhaustedRequest(used: used, budget: budget)) == .delivered
    }
    graph.nodes[id: nodeID]?.state = .stalled
    graph.nodes[id: nodeID]?.stallReason = "budget exhausted: \(used) of \(budget) tokens spent"
    cancelGoalPoller(nodeID)
    recordMemory(
      nodeID,
      "budget exhausted: \(used) of \(budget) tokens spent"
        + (asked ? " — its session was asked to stop" : ""))
    fireOutgoingEdges(from: nodeID, sourceSucceeded: false)
    return true
  }

  /// Tells a session that believes it is finished why the daemon disagrees — the
  /// half of a machine stop condition that a bare exit status threw away. Deliberately
  /// narrow: only an *idle* session is told (a busy one is still working and will be
  /// judged again next poll), and only when the failure changed since it was last told,
  /// so a predicate failing the same way every minute costs one message, not sixty.
  private func relayPredicateFailure(
    to node: LoopNode, predicate: String, outcome: PredicateOutcome
  ) async {
    let tail = outcome.outputTail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !tail.isEmpty, goalCache.feedback(for: node.id) != tail else { return }
    let presence = await presenceReading(of: node)?.presence ?? node.presence?.presence
    guard presence == .idle, MessageBus.deliverability(to: node) == nil else { return }
    let message =
      "[graphcode] Goal not met yet: `\(predicate)` still exits non-zero. "
      + "Its output ends with: \(tail)"
    let outcome = await deliverToSession(node, message)
    guard outcome == .delivered || outcome == .maybe else { return }
    goalCache.setFeedback(tail, for: node.id)
    recordMemory(node.id, "predicate feedback: \(tail)")
  }

  /// The same settle-then-tell sequence `handle` ends with, for the paths that mutate
  /// outside a command — goal polling resolves nodes and fires edges too, and an edge
  /// fired from a poll must not wait for the next unrelated command to be delivered.
  /// `unlessStillAt` skips the closing broadcast when the graph is exactly the one
  /// already broadcast — a `node send` acknowledged before its drain.
  /// False when errors, also of other commands, took the place of the graph.
  @discardableResult
  private func drainAndBroadcast(
    broadcastErrors: Bool = true, unlessStillAt broadcasted: LoopGraph? = nil
  ) async -> Bool {
    if RelayApplication.current != nil { return true }
    releaseHeldCompletions()
    let hadErrors = await drainPendingErrors(broadcastErrors: broadcastErrors)
    await drainPendingMessages()
    await drainPendingCycleReentries()
    await drainPendingHandoffDeliveries()
    await drainPendingNudges()
    await drainPendingFollowUps()
    guard !hadErrors else { return false }
    if broadcasted == nil || graph != broadcasted { await broadcast() }
    return true
  }

  /// Tells everyone what was refused, also by other commands, and says whether there was
  /// anything.
  private func drainPendingErrors(broadcastErrors: Bool) async -> Bool {
    let hadErrors = await sendPendingErrors(broadcastErrors: broadcastErrors)
    if CommandRefusals.current?.refusal != nil { await CommandRefusals.current?.giveReply() }
    return hadErrors
  }

  private func sendPendingErrors(broadcastErrors: Bool) async -> Bool {
    guard !pendingErrors.isEmpty else { return false }
    let errors = pendingErrors
    pendingErrors.removeAll()
    for message in errors { onAnnounceError?(message) }
    guard broadcastErrors else { return true }
    for message in errors {
      for (connectionID, channel) in connections {
        do {
          try await channel.sendError(message: message)
        } catch {
          evictConnection(connectionID)
        }
      }
    }
    return true
  }

  /// Every state write outside the two stall paths goes through here. `stallReason`
  /// describes the stall that set it — carrying it into a later `.running` or `.idle`
  /// would show a why for a stall the node has left, and a future stall path that
  /// forgets to write a fresh reason would then inherit the old one. Clearing on the
  /// way out makes that impossible: only the stall sites leave a reason behind.
  private func setNodeState(_ nodeID: UUID, _ state: LoopState) {
    graph.nodes[id: nodeID]?.state = state
    if state != .stalled { graph.nodes[id: nodeID]?.stallReason = nil }
    if state != .succeeded && state != .failed { graph.nodes[id: nodeID]?.resolution = nil }
    if graph.nodes[id: nodeID]?.isResolved == true { endStartTrouble(nodeID) }
    if graph.nodes[id: nodeID]?.isResolved == false {
      resolvedSessionEnders.removeValue(forKey: nodeID)?.cancel()
      sessionEndCandidates.remove(nodeID)
      resolvedSessionsOpened.removeValue(forKey: nodeID)
    }
  }

  /// A stalled loop is terminal, and its downstream edges fire as if it failed. Leaving
  /// them unfired would be tidier in theory but deadlocks the rest of the graph in
  /// practice — every node waiting on a stalled one would sit blocked forever with no
  /// way to proceed, which is worse than telling them the upstream didn't work out.
  private func markStalled(_ nodeID: UUID) {
    graph.nodes[id: nodeID]?.state = .stalled
    graph.nodes[id: nodeID]?.stallReason = "stall bound exceeded without resolving"
    cancelGoalPoller(nodeID)
    recordMemory(nodeID, "stalled: exceeded its stall bound without resolving")
    fireOutgoingEdges(from: nodeID, sourceSucceeded: false)
  }

  // MARK: - Daemon heartbeat (experimental)

  /// Arms the experiment's timer for a heartbeat-driven time loop. The counterpart of
  /// `armGoalPoller` in shape and in restraint: the timer only ever *asks* whether a
  /// tick should fire — `deliverHeartbeat` re-checks the Settings toggle, the node, and
  /// the session on every beat, so the timer itself holds no authority anything else
  /// would need revoking.
  private func armHeartbeat(for node: LoopNode) {
    // Forwarded up for the same reason the goal poller is: a per-command store cannot
    // own a timer. The parent applies the same pilot gate on receipt.
    if subGraphDepth > 0 {
      recurrence?.append(.armHeartbeat(node))
      return
    }
    guard node.loopType == .timeBased, let interval = node.effectiveHeartbeatInterval,
      interval > 0, onDeliverMessage != nil
    else { return }
    heartbeatTimers[node.id]?.cancel()
    let nodeID = node.id
    let beat = max(10, interval)
    heartbeatTimers[nodeID] = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(beat))
        guard !Task.isCancelled else { return }
        await self?.tickHeartbeat(nodeID)
      }
    }
  }

  private func cancelHeartbeat(_ nodeID: UUID) {
    if subGraphDepth > 0 {
      recurrence?.append(.cancelHeartbeat(nodeID))
      return
    }
    heartbeatTimers.removeValue(forKey: nodeID)?.cancel()
  }

  /// One tick. Called on the timer in production and directly from tests, the
  /// `evaluateGoal` pattern.
  ///
  /// Missed ticks coalesce by construction: a busy session is *skipped*, never queued —
  /// the next beat arrives on schedule, and an agent mid-pass hearing "start a pass"
  /// was the double-driving this experiment must not reintroduce. Skips are silent; a
  /// heartbeat that logged every beat would turn the memory log into a metronome.
  public func deliverHeartbeat(_ nodeID: UUID) async {
    guard let node = graph.nodes[id: nodeID], node.loopType == .timeBased, !node.isResolved,
      let interval = node.effectiveHeartbeatInterval, interval > 0
    else {
      cancelHeartbeat(nodeID)
      return
    }
    guard node.backend.capabilities.supportsDaemonRecurrence || onHeartbeatEnabled?() == true
    else { return }
    guard MessageBus.deliverability(to: node) == nil else { return }
    let presence = await presenceReading(of: node)?.presence ?? node.presence?.presence
    guard presence != .busy else { return }
    let task = node.heartbeatTask ?? ""
    let text = "[graphcode] Heartbeat — run one pass of your task now: \(task)"
    await renewChat(node, because: .message)
    if let onDeliverHeartbeat, await onDeliverHeartbeat(node, text, effectPath) != nil {
      sessionEndCandidates.remove(node.id)
      return
    }
    _ = await deliverToSession(node, text)
  }

  // MARK: - Time-based session liveness

  /// Makes sure every unattended node in this graph — time-based and goal-based — has
  /// its session running, and re-arms goal polling. Called when a persisted graph is
  /// first loaded (`ProjectRegistry.store(forProjectPath:)`), which is what gets loops
  /// going again after a reboot or a daemon restart: the session itself is long-lived,
  /// but nothing outside it would otherwise recreate it once it's gone.
  ///
  /// Turn-based nodes are deliberately excluded — a human opening one is what starts it.
  /// So is a goal that has already resolved: re-pursuing a met goal would restart work
  /// the graph has already recorded as finished. (A time-based node gets no such
  /// exclusion, matching the behaviour it had before goals existed — its whole premise
  /// is that it keeps running.)
  ///
  /// Safe to call repeatedly, but only because `ZmxSessionLauncher` checks for an
  /// existing session first — `zmx run` itself is *not* idempotent, and re-running it
  /// against a live session types the prompt in a second time.
  public func ensureUnattendedSessions() async {
    await tick("sessions being started") { await ensureUnattendedNodes() }
  }

  private func ensureUnattendedNodes() async {
    // Reconcile any pre-upgrade in-session `/rename` before resuming unattended Claude
    // sessions with `--name`, so boot resume never overwrites an unnoticed `/rename`.
    let reconciledTitles = await refreshSessionTitles()
    // A loop stopped for a missing CLI waits for the human's restart: relaunching it at
    // boot would only reach the same missing CLI and raise the same dialog.
    var clearedExpiredHold = false
    for node in graph.nodes where node.runsUnattended && node.launchFailure == nil {
      if let until = node.awaitingTitleUntil {
        let remaining = until.timeIntervalSinceNow
        if remaining > 0 && SessionNaming.isRampedOn && !node.isResolved {
          armTitleLaunchHold(
            for: node.id, duration: .seconds(min(remaining, titleLaunchHoldSeconds)))
          continue
        }
        graph.nodes[id: node.id]?.awaitingTitleUntil = nil
        clearedExpiredHold = true
      }
      guard !node.isResolved else { continue }
      if node.loopType == .goalBased {
        armGoalPoller(for: node)
      }
      armHeartbeat(for: node)
      ensureSessionInTurn(node)
    }
    // A session end armed before the restart lived in memory: arm it again for every
    // finished or stopped loop, attended or unattended.
    for node in graph.nodes where node.isResolved && node.loopType != .composite {
      scheduleSessionEnd(node.id)
    }
    if reconciledTitles || clearedExpiredHold { await broadcast() }
    await broadcastIfTemplatesRefreshed()
    armPilotedSubGraphRecurrence(graph.nodes)
  }

  /// The boot-time half of the pilot's arming. Pollers and heartbeats are in-memory,
  /// so a daemon restart drops every piloted composite's recurrence along with the
  /// top-level loops'; this re-arms it for the loops whose composite is still piloted
  /// or armed. Sessions are not re-ensued here beyond what the loop above already did
  /// — child sessions reattach to their `zmx` names, and the liveness sweep is the
  /// place that restarts the ones it cannot reach.
  private func armPilotedSubGraphRecurrence(_ nodes: some Collection<LoopNode>) {
    for node in nodes {
      guard let sub = node.subGraph else { continue }
      if node.pilotState == .piloted || node.pilotState == .armed {
        armRecurrence(for: sub.nodes)
      }
      armPilotedSubGraphRecurrence(sub.nodes)
    }
  }

  /// The session half of `ensureUnattendedSessions`, for the repeating remote liveness
  /// sweep (`ProjectRegistry.startRemoteLivenessSweep`). A remote host can reboot while
  /// this daemon keeps running, and nothing else notices: the store was loaded long ago,
  /// so the one call site that restarts loops after a reboot is the *local* machine's.
  ///
  /// Two deliberate differences from the load-time version, both because this runs on a
  /// timer rather than once:
  ///
  /// - **No goal pollers.** `armGoalPoller` replaces the existing one, so re-arming every
  ///   sweep would restart each poller's interval and a goal polled less often than the
  ///   sweep would never fire at all. The pollers are already running; they are in-memory
  ///   and a remote reboot doesn't touch them.
  /// - **Resolved nodes are never ensured, whatever their loop type.** Neither this sweep
  ///   nor the load-time pass restarts a finished or `.stopped` loop; the load-time pass
  ///   re-arms session end for them instead.
  ///
  /// A resolved node's session is still brought back when the host's reboot killed it
  /// (`onRestoreRebootedSessions`): a pane leaves every unattended loop to this daemon,
  /// so a finished loop's open pane otherwise dialed "waiting for graphcoded" forever. The
  /// restore is the conversation only (`rebootRestoreCopy`): no task, no poller or
  /// heartbeat, no state change. Attended loops — Main, turn-based — are brought back the
  /// same way with no pane open, resumed or not at all; an open pane restores its own.
  public func ensureUnattendedSessionsAlive() async {
    await tick("sessions being started") { await ensureUnattendedNodesAlive() }
  }

  private func ensureUnattendedNodesAlive() async {
    for node in graph.nodes
    where node.runsUnattended && !node.isResolved && !node.isAwaitingInitialTitle() {
      ensureSessionInTurn(node)
    }
    // The children `pilotComposite` started live on the composite's sub-graph, not in
    // `graph.nodes`, and a reboot kills their sessions just the same.
    for child in Self.childrenOfRunningComposites(in: graph.nodes)
    where child.runsUnattended && !child.isResolved {
      ensureSessionInTurn(child)
    }
    let interrupted = graph.nodesAtAnyDepth.compactMap(Self.rebootRestore)
    if let onRestoreRebootedSessions, !interrupted.isEmpty {
      let path = graph.project.path
      let id = work.begin("sessions being brought back")
      Task.detached { [work] in
        await onRestoreRebootedSessions(interrupted, path)
        work.end(id)
      }
    }
    await broadcastIfTemplatesRefreshed()
  }

  private static func childrenOfRunningComposites(
    in nodes: some Collection<LoopNode>
  ) -> [LoopNode] {
    nodes.flatMap { composite -> [LoopNode] in
      guard let inner = composite.subGraph, !composite.isResolved,
        composite.pilotState == .piloted || composite.pilotState == .armed
      else { return [] }
      return Array(inner.nodes) + childrenOfRunningComposites(in: inner.nodes)
    }
  }

  /// What the sweep asks the host to bring back if its reboot ended it: a finished
  /// unattended loop as its quiet copy, an attended one as itself. `nil` for the loops the
  /// sweep launches outright, and for an attended one that is over.
  private static func rebootRestore(of node: LoopNode) -> LoopNode? {
    guard node.loopType != .composite, node.launchFailure == nil else { return nil }
    if node.runsUnattended { return node.isResolved ? rebootRestoreCopy(of: node) : nil }
    return node.isResolved || node.isAwaitingInitialTitle() ? nil : node
  }

  enum RebootRecovery: Equatable {
    /// The daemon owns this loop's launch, prompt included.
    case relaunch(LoopNode)
    /// Its conversation comes back or nothing does: a loop a human attends, or a finished
    /// one whose session the Settings keep.
    case resume(LoopNode)
    case later
    case never
  }

  /// What bringing `nodeID`'s session back after a reboot means now — asked just before
  /// each launch, because a human may have stopped or deleted the loop since the machine
  /// came up.
  func rebootRecovery(for nodeID: UUID) -> RebootRecovery {
    guard let (node, composites) = Self.locate(nodeID, in: graph),
      node.loopType != .composite, node.launchFailure == nil, node.state != .stopped,
      !composites.contains(where: { $0.state == .stopped })
    else { return .never }
    if node.isAwaitingInitialTitle() { return .later }
    if node.isResolved {
      return onResolvedSessionGrace?() == nil ? .resume(node) : .never
    }
    // A composite that is not piloted is not running its loops: one that was open keeps
    // its conversation, but is not handed its task again.
    let isRun = composites.allSatisfy(Self.runsItsLoops)
    return node.runsUnattended && isRun ? .relaunch(resolvedForLaunch(node)) : .resume(node)
  }

  func isStoppedOrGone(_ nodeID: UUID) -> Bool {
    guard let (node, composites) = Self.locate(nodeID, in: graph) else { return true }
    return node.state == .stopped || composites.contains { $0.state == .stopped }
  }

  private static func runsItsLoops(_ composite: LoopNode) -> Bool {
    !composite.isResolved
      && (composite.pilotState == .piloted || composite.pilotState == .armed)
  }

  private func senderTitle(_ id: UUID) -> String? {
    Self.locate(id, in: surroundings ?? graph)?.node.title
  }

  /// A loop at any depth, with the composites around it.
  private static func locate(
    _ nodeID: UUID, in graph: LoopGraph
  ) -> (node: LoopNode, composites: [LoopNode])? {
    if let node = graph.nodes[id: nodeID] { return (node, []) }
    for composite in graph.nodes {
      guard let inner = composite.subGraph, let found = locate(nodeID, in: inner) else { continue }
      return (found.node, [composite] + found.composites)
    }
    return nil
  }

  /// The loops that must be running whoever is watching: the ones
  /// `ensureUnattendedSessions` launched, and those a running composite owns.
  var unattendedLoopIDs: [UUID] {
    func ids(in graph: LoopGraph) -> [UUID] {
      graph.nodes.flatMap { node -> [UUID] in
        if let inner = node.subGraph { return Self.runsItsLoops(node) ? ids(in: inner) : [] }
        return node.runsUnattended && !node.isResolved && node.launchFailure == nil
          ? [node.id] : []
      }
    }
    return ids(in: graph)
  }

  /// A finished loop as its reboot restore launches it: the banked conversation resumed,
  /// or, with nothing banked, a session opening on this note instead of the loop's task —
  /// the same shape `resumeResolvedSession` gives a finished loop a human opens.
  static func rebootRestoreCopy(of node: LoopNode) -> LoopNode {
    var quiet = node
    quiet.loopType = .sketch
    quiet.attachments = []
    quiet.firstInstruction =
      "[graphcode] The machine this loop runs on restarted, and its earlier conversation "
      + "could not be resumed. This loop has finished; wait for the human's question."
    return quiet
  }

  // MARK: - Broadcast

  private func broadcast() async {
    _ = await savePosts()
    let started = Date()
    persistGraph()
    DaemonLog.shared.record(
      "persist",
      DaemonRequestContext.fields + [
        ("nodes", String(graph.nodes.count)),
        ("ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
      ])
    revision += 1
    let event = DaemonEvent.graphChanged(snapshotToSend())
    let v1Data = try? JSONEncoder().encode(event)
    let envelopes = onGraphEvent?(event) ?? [:]
    let encoded = Date()
    let intended = connections.count
    let accepted = await notifyClients(event, envelopes: envelopes, encodedV1: v1Data)
    DaemonLog.shared.record(
      "broadcast",
      DaemonRequestContext.fields + [
        ("kind", "graphChanged"), ("revision", String(revision)),
        ("bytes", String(v1Data?.count ?? 0)),
        ("encode_ms", DaemonLog.milliseconds(encoded.timeIntervalSince(started))),
        ("recipients", String(intended)), ("accepted", String(accepted)),
        ("ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
      ])
  }

  /// The half of `broadcast` that tells clients, without the half that writes to disk.
  ///
  /// Split out for the presence poll, which changes a field that is never restored from
  /// disk: persisting it would be a write every tick for bytes nothing reads back. Every
  /// other caller wants `broadcast` — a graph change that isn't saved is a graph change
  /// lost at the next daemon restart.
  private func notifyClients(
    _ event: DaemonEvent,
    envelopes: [UUID: DaemonWireEnvelope],
    encodedV1: Data? = nil
  ) async -> Int {
    var fallbackEnvelopes: [UUID: DaemonWireEnvelope] = [:]
    for channel in connections.values where envelopes[channel.clientID] == nil {
      guard fallbackEnvelopes[channel.clientID] == nil else { continue }
      if let envelope = await channel.envelopeForEvent(event) {
        fallbackEnvelopes[channel.clientID] = envelope
      }
    }
    var accepted = 0
    for (id, channel) in connections {
      if await send(
        event,
        to: id,
        envelope: envelopes[channel.clientID] ?? fallbackEnvelopes[channel.clientID],
        encodedV1: encodedV1)
      {
        accepted += 1
      }
    }
    return accepted
  }

  /// Sends a presence delta to clients that understand it and a same-revision snapshot
  /// to legacy v1 clients. V2 clients use the replay envelope for the delta.
  private func notifyClients(nodesChanged nodes: [LoopNode]) async {
    _ = await savePosts()
    revision += 1
    let started = Date()
    let delta = DaemonEvent.nodesChanged(
      projectPath: graph.project.path, revision: revision, nodes: nodes)
    let snapshot = DaemonEvent.graphChanged(snapshotToSend())
    let deltaData = try? JSONEncoder().encode(delta)
    let snapshotData = try? JSONEncoder().encode(snapshot)
    let envelopes = onGraphEvent?(delta) ?? [:]
    var fallbackEnvelopes: [UUID: DaemonWireEnvelope] = [:]
    var accepted = 0
    var snapshots = 0
    for (id, channel) in connections {
      if case .v1 = channel.mode,
        connectionCapabilities[id]?.contains(ClientCapability.nodesChanged.rawValue) != true
      {
        if await send(snapshot, to: id, encodedV1: snapshotData) { accepted += 1 }
        snapshots += 1
        continue
      }
      var envelope = envelopes[channel.clientID]
      if envelope == nil {
        if fallbackEnvelopes[channel.clientID] == nil {
          fallbackEnvelopes[channel.clientID] = await channel.envelopeForEvent(delta)
        }
        envelope = fallbackEnvelopes[channel.clientID]
      }
      if await send(delta, to: id, envelope: envelope, encodedV1: deltaData) {
        accepted += 1
      }
    }
    DaemonLog.shared.record(
      "broadcast",
      [
        ("kind", "nodesChanged"), ("revision", String(revision)),
        ("nodes", String(nodes.count)), ("bytes", String(deltaData?.count ?? 0)),
        ("snapshot_bytes", String(snapshotData?.count ?? 0)),
        ("recipients", String(connections.count)), ("accepted", String(accepted)),
        ("as_snapshot", String(snapshots)),
        ("ms", DaemonLog.milliseconds(Date().timeIntervalSince(started))),
      ])
  }

  private func send(
    _ event: DaemonEvent,
    to connectionID: UUID,
    envelope: DaemonWireEnvelope? = nil,
    encodedV1: Data? = nil
  ) async -> Bool {
    guard let channel = connections[connectionID] else { return false }
    do {
      if case .v1 = channel.mode, let encodedV1 {
        try await channel.sendEncodedV1Event(encodedV1, supersedingKey: supersedingKey(of: event))
      } else if let envelope {
        try await channel.sendEvent(envelope: envelope)
      } else {
        try await channel.sendEvent(event)
      }
      return true
    } catch {
      evictConnection(connectionID)
      return false
    }
  }

  /// A snapshot holds the whole graph, so one that still waits has nothing left to say once a
  /// newer one follows. Per graph, as one connection can have several projects open. Clients
  /// with numbered events get all of them, or their numbers would have gaps.
  private func supersedingKey(of event: DaemonEvent) -> String? {
    guard case .graphChanged(let graph) = event else { return nil }
    return "graphChanged:\(graph.id)"
  }

  public final class GoalEvaluationCache: @unchecked Sendable {
    private let lock = NSLock()
    private var fingerprints: [UUID: String] = [:]
    private var feedback: [UUID: String] = [:]
    private var reawakened: [UUID: String] = [:]

    func fingerprint(for nodeID: UUID) -> String? {
      lock.lock()
      defer { lock.unlock() }
      return fingerprints[nodeID]
    }

    func setFingerprint(_ value: String, for nodeID: UUID) {
      lock.lock()
      defer { lock.unlock() }
      fingerprints[nodeID] = value
    }

    func feedback(for nodeID: UUID) -> String? {
      lock.lock()
      defer { lock.unlock() }
      return feedback[nodeID]
    }

    func setFeedback(_ value: String, for nodeID: UUID) {
      lock.lock()
      defer { lock.unlock() }
      feedback[nodeID] = value
    }

    func reawakened(for nodeID: UUID) -> String? {
      lock.lock()
      defer { lock.unlock() }
      return reawakened[nodeID]
    }

    func setReawakened(_ value: String, for nodeID: UUID) {
      lock.lock()
      defer { lock.unlock() }
      reawakened[nodeID] = value
    }

    /// Forgets only the last-relayed tail — the idle re-awake uses it to let a
    /// failure that reads the same be told once more. The fingerprint and the
    /// re-awake marker stay: the skip must keep holding around this one delivery.
    func clearFeedback(for nodeID: UUID) {
      lock.lock()
      defer { lock.unlock() }
      feedback[nodeID] = nil
    }

    /// A node's poller ended — resolved, updated, stopped, or deleted. Its next
    /// predicate run starts the caches fresh, and its next wake may hear the failure
    /// again even if it was told before.
    func clear(for nodeID: UUID) {
      lock.lock()
      defer { lock.unlock() }
      fingerprints[nodeID] = nil
      feedback[nodeID] = nil
      reawakened[nodeID] = nil
    }
  }

  /// What one pass through a sub-graph store hands back to the store that ran it.
  /// Both channels are buffered rather than forwarded inline: the child writes from its
  /// own isolation, and the parent settles both — errors first, then recurrence —
  /// before its `graphChanged` broadcast, which is the order a one-shot CLI client
  /// (waiting for whichever event arrives first) needs to see.
  private final class SubGraphEffects: @unchecked Sendable {
    let errors = SubGraphErrorSink()
    let recurrence = RecurrenceSink()
    let followUps = FollowUpSink()
  }

  /// Errors a sub-graph store raises while handling one command, held until the parent
  /// can re-announce them on its own connections. Written from the child's isolation,
  /// read from the parent's — hence the lock. A child owns no connections of its own,
  /// so without this hop its refusals were said to nobody.
  private final class SubGraphErrorSink: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
      lock.lock()
      defer { lock.unlock() }
      messages.append(message)
    }

    var drained: [String] {
      lock.lock()
      defer { lock.unlock() }
      let taken = messages
      messages = []
      return taken
    }
  }

  /// A poller or heartbeat a sub-graph store was asked to arm or cancel. Sub-graph
  /// stores are built per command and hold no timers — a timer armed there would die
  /// with the store, leaving a `--poll` change or a new goal loop silently inert — so
  /// the request travels up to the project store, which owns recurrence for the whole
  /// tree and ticks into sub-graphs by descent. Public only because `GraphStore.init`
  /// takes the sink.
  public enum RecurrenceRequest: Sendable {
    case armGoalPoller(LoopNode)
    case armHeartbeat(LoopNode)
    case cancelGoalPoller(UUID)
    case cancelHeartbeat(UUID)
  }

  /// Where those requests queue while the child handles its command. Written from the
  /// child's isolation, drained in order by the parent — the order matters, because an
  /// update re-arms by cancelling and then arming. Public only because
  /// `GraphStore.init` takes it; there is nothing to call from outside.
  public final class RecurrenceSink: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [RecurrenceRequest] = []

    func append(_ request: RecurrenceRequest) {
      lock.lock()
      defer { lock.unlock() }
      requests.append(request)
    }

    var drained: [RecurrenceRequest] {
      lock.lock()
      defer { lock.unlock() }
      let taken = requests
      requests = []
      return taken
    }
  }

  /// Follow-ups queued while a child store handled its command, in the order they were
  /// queued. Public only because `GraphStore.init` takes it.
  public final class FollowUpSink: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [PendingFollowUp] = []
    private var sends: [SavedMail.Send] = []

    func append(_ send: SavedMail.Send) {
      lock.lock()
      defer { lock.unlock() }
      sends.append(send)
    }

    var drainedSends: [SavedMail.Send] {
      lock.lock()
      defer { lock.unlock() }
      let taken = sends
      sends = []
      return taken
    }

    func append(_ followUp: PendingFollowUp) {
      lock.lock()
      defer { lock.unlock() }
      queued.append(followUp)
    }

    var drained: [PendingFollowUp] {
      lock.lock()
      defer { lock.unlock() }
      let taken = queued
      queued = []
      return taken
    }
  }

  private func evictConnection(_ connectionID: UUID) {
    transferAuthorizations.removeValue(forKey: connectionID)
    guard connections.removeValue(forKey: connectionID) != nil else { return }
    connectionCapabilities.removeValue(forKey: connectionID)
    onConnectionFailure?(connectionID)
  }
}

/// What the command that the current task carries out was refused for. Others run beside it,
/// and `pendingErrors` holds the refusals of all of them.
private final class CommandRefusals: @unchecked Sendable {
  @TaskLocal static var current: CommandRefusals?

  private let reply: ReplySlip?
  private let lock = NSLock()
  private var first: String?
  private var watchers: [String] = []
  private var isClosed = false

  init(reply: ReplySlip?) { self.reply = reply }

  var refusal: String? { lock.withLock { first } }
  /// Who watches the Mailroom and was not reached by the post that this command made.
  var note: String? {
    let titles = lock.withLock { watchers }
    guard let one = titles.first else { return nil }
    return titles.count == 1
      ? "\(one) isn't live right now — message staged to its memory; it will read it when it next "
        + "wakes"
      : "\(titles.joined(separator: ", ")) aren't live right now — message staged to their "
        + "memories; they will read it when they next wake"
  }
  /// Its client prints from the graph, and nobody else needs it.
  var awaitsItsGraph: Bool { reply != nil && refusal == nil }

  func giveReply() async {
    await reply?.give(refusal.map { .refused($0) } ?? .accepted(waitsForHost: nil))
  }

  /// A task started along the way, a poller above all, inherits the binding and outlives it.
  func add(_ message: String) {
    lock.withLock {
      guard !isClosed else { return }
      first = first ?? message
    }
  }

  func notReached(_ watcher: String) {
    lock.withLock { if !isClosed { watchers.append(watcher) } }
  }

  func close() -> String? {
    lock.withLock {
      isClosed = true
      return first
    }
  }
}

/// The relayed command the current task is applying. It follows the command into a
/// composite's own store, and keeps its refusal apart from other commands' errors.
private final class RelayApplication: @unchecked Sendable {
  @TaskLocal private static var bound: RelayApplication?

  /// Nil once the command has been applied: a task started along the way, the follow-up
  /// poller above all, inherits the binding and outlives it.
  static var current: RelayApplication? { bound.flatMap { $0.isFinished ? nil : $0 } }

  static func applying(_ id: UUID, _ body: () async -> Void) async -> RelayApplication {
    let application = RelayApplication(id: id)
    await $bound.withValue(application) { await body() }
    application.finish()
    return application
  }

  let id: UUID
  private let lock = NSLock()
  private var firstRefusal: String?
  private var finished = false
  private var writtenPosts: [MailroomPost] = []

  private init(id: UUID) { self.id = id }

  var isFinished: Bool { lock.withLock { finished } }
  var refusal: String? { lock.withLock { firstRefusal } }
  var posts: [MailroomPost] { lock.withLock { writtenPosts } }

  private func finish() { lock.withLock { finished = true } }

  func refuse(_ message: String) {
    lock.withLock { firstRefusal = firstRefusal ?? message }
  }

  func posted(_ post: MailroomPost) {
    lock.withLock { writtenPosts.append(post) }
  }
}

private actor DeliveryAttempt {
  private var result: Bool?
  private var waiter: CheckedContinuation<Bool, Never>?

  func complete(_ result: Bool) {
    guard self.result == nil else { return }
    self.result = result
    guard let waiter else { return }
    self.waiter = nil
    waiter.resume(returning: result)
  }

  func wait() async -> Bool {
    if let result { return result }
    return await withCheckedContinuation { waiter = $0 }
  }
}

extension GraphStore.PendingFollowUp {
  init(saved: SavedMail.FollowUp) {
    self.init(
      id: saved.id, nodeID: saved.nodeID, text: saved.textToType(),
      watchedPostID: saved.watchedPostID, recorded: saved.recorded,
      resumesIfAbsent: saved.resumesIfAbsent, sentAt: saved.sentAt, savedText: saved.text)
  }

  var saved: SavedMail.FollowUp {
    SavedMail.FollowUp(
      id: id, nodeID: nodeID, text: savedText ?? text, watchedPostID: watchedPostID,
      recorded: recorded, resumesIfAbsent: resumesIfAbsent, sentAt: sentAt)
  }
}

extension GraphCommand {
  fileprivate var isFollowUpMessage: Bool {
    switch self {
    case .messageNode(_, _, _, let followUp): return followUp == true
    case .subGraphCommand(_, let command): return command.isFollowUpMessage
    default: return false
    }
  }
}

extension LoopGraph {
  fileprivate func carrying(_ mail: SavedMail) -> LoopGraph {
    var copy = self
    copy.savedMail = mail.isEmpty ? nil : mail
    return copy
  }
}

extension SavedMail.Send {
  fileprivate init(_ text: String, to nodeID: UUID, isBroadcast: Bool = false) {
    self.init(id: UUID(), nodeID: nodeID, text: text, isBroadcast: isBroadcast)
  }
}
