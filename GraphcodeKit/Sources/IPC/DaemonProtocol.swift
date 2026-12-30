import Foundation
import MailroomKit

/// What the app (or, eventually, the `graphcode` CLI) can ask `graphcoded` to do. See
/// docs/03-architecture.md#background-daemons and
/// docs/07-roadmap.md#phase-4--projects.
///
/// From Phase 4 on `graphcoded` hosts more than one `LoopGraph` — one per opened
/// project — so every graph-mutating command is routed by `projectPath`. This is a
/// thin wrapper around `GraphCommand`, not a rewrite of it: `GraphStore` itself (which
/// owns exactly one graph) still only ever sees a bare `GraphCommand`, completely
/// unaware that multi-project routing exists one level up in `ProjectRegistry`.
public enum DaemonCommand: Codable, Sendable, Equatable {
  case listRecentProjects
  case openProject(path: String)
  /// Read and authorize a joined local root on this v2 connection without opening it.
  case projectSnapshot(path: String, token: UUID)
  /// Read the current graph of a project this v2 connection has already joined, answered
  /// with exactly one correlated `.graphChanged` response and nothing else. Unlike
  /// `.openProject` it never opens, joins, persists or broadcasts anything: a project the
  /// connection has not joined (or that is closing) is refused with an error, so a client
  /// can use it as an independent look at the daemon's graph without side effects. A
  /// daemon that predates it answers with a `malformedEnvelope` error for the request;
  /// a v1 connection cannot correlate it and is refused.
  case readProjectGraph(path: String)
  /// Validation leaves the snapshot authorization available for one checked import.
  case validateProjectTransfer(path: String, expectedGraphID: UUID, snapshotToken: UUID)
  /// Distinct from legacy import so older daemons cannot silently import unchecked.
  case importProjectChecked(
    path: String, expectedGraphID: UUID, snapshotToken: UUID, request: GraphImportRequest)
  /// Reopen whichever projects were showing in the sidebar when the app last quit. Sent
  /// at launch and again on every reconnect — joining is per-connection, so a client that
  /// dialled again is joined to nothing until it asks a second time. The daemon replies
  /// with one `.graphChanged` per project, which is exactly what `.openProject` produces,
  /// so the app needs no separate restore path.
  ///
  /// Asking for the whole set is also what identifies a client as a *sidebar*: from then
  /// on the daemon joins it to any project another client opens, so a folder added by the
  /// CLI (`graphcode status <folder>`, what an editor plugin drives) shows up in a running
  /// app rather than only at its next launch. A one-shot CLI connection, which asks for
  /// one named project and reads until that project's snapshot, is deliberately not one.
  case restoreOpenProjects
  /// Join the one always-resident global Orchestrator Graph. It arrives as an ordinary
  /// `.graphChanged` like any project's, distinguishable by its reserved
  /// `graphcode://global` path.
  case openGlobalGraph
  /// Drop a project from the sidebar, keeping it in recents so Add Folder can bring it
  /// straight back.
  case closeProject(path: String)
  /// Close it *and* forget it from recents. The saved graph survives — re-opening the
  /// same folder restores its loops.
  case forgetProject(path: String)
  /// Discard a project's saved loops entirely. Irreversible, and separate from
  /// `forgetProject` precisely because it is.
  case deleteProjectGraph(path: String)
  case listQuickChats
  case createQuickChat(title: String, backend: CLISessionBackendKind)
  case openQuickChat(id: UUID)
  case renameQuickChat(id: UUID, title: String)
  case deleteQuickChat(id: UUID)
  case graphCommand(projectPath: String, command: GraphCommand)
  /// Read the project's Mailroom — the whole room, one loop's unread slice of it, or
  /// one post — answered on this connection alone with a `.mailbox`. This is the read
  /// path the room has instead of riding every `.graphChanged`: a snapshot carries only
  /// `LoopGraph.mailroomDigest`, and whoever wants posts asks for exactly the posts it
  /// wants (issue #288). Requires the project to be resident in the daemon — opened by
  /// some connection — the same rule as `.graphCommand`.
  case mailbox(projectPath: String, query: MailboxQuery)
  /// What this client can read beyond the events every client has always been sent —
  /// the first frame the app puts on every socket, dial and redial alike. A daemon
  /// sends a client only what it announced (`ClientCapability`): a client that never
  /// announces — an older app — keeps getting the whole snapshot on every presence
  /// tick, exactly as before, rather than a frame it cannot decode. Which matters
  /// because the app's reader used to take an undecodable frame for a dead socket and
  /// redial, every fifteen seconds, for ever. Unknown names are ignored, so a newer
  /// client against this daemon is simply treated as what it is: a client of the
  /// capabilities this daemon knows. Never answered.
  case announce(capabilities: [String])
  /// A command carried from another machine's daemon (`RelayedCommand`). Sent only to a
  /// daemon known to understand `ClientCapability.relayV1`.
  case relayedCommand(RelayedCommand)
  /// What the Mac calls the projects this daemon owns, all of them each time. Sent by the
  /// Mac to a host that listed `ClientCapability.relayV1`: loops that were running before
  /// the handover know their project by the Mac's name alone.
  case nameProjects([ProjectNamePair])
  /// Sent on a host only, over protocol v2 and by GraphCode's own process there.
  case hostHandover(HostHandoverCommand)
  /// From an app that announced `ClientCapability.handoverV1`, answered with
  /// `DaemonEvent.handover`.
  case handover(HandoverRequest)
  /// The settings of the Mac that this daemon's launches go by. Sent by the Mac to a host
  /// that listed `ClientCapability.settingsV1`.
  case hostSettings(HostSettings)
  /// The Mac's own templates that loops of one project follow, all of them each time. Sent by
  /// the Mac to a host that listed `ClientCapability.templatesV1`.
  case followedTemplates(FollowedTemplates)
  /// About one Nod loop of a project another machine owns: from the app to the Mac's daemon,
  /// and from there to a host that listed `ClientCapability.nodChatV1`. Protocol v2 only.
  case nod(projectPath: String, nodeID: UUID, request: NodHostRequest)
  /// What a Nod loop can run on, on the machine that runs the project's loops, or on this one
  /// without a project. Sent on only to a host that listed `ClientCapability.nodModelsV1`.
  case nodModels(projectPath: String?, wish: NodWish?)
}

/// The names a client announces (`DaemonCommand.announce`) — strings on the wire so a
/// name this build does not know decodes rather than fails.
public enum ClientCapability: String, Sendable {
  /// Reads `DaemonEvent.nodesChanged` and folds it into the snapshot it holds.
  case nodesChanged
  /// Speaks `DaemonCommand.relayedCommand`.
  case relayV1 = "relay.v1"
  /// Reads `DaemonEvent.handover` and may send `DaemonCommand.handover` once it had one.
  case handoverV1 = "handover.v1"
  /// Reads `DaemonEvent.hostsChanged`.
  case hostsV1 = "hosts.v1"
  /// Takes `DaemonCommand.hostSettings`.
  case settingsV1 = "settings.v1"
  /// Takes `DaemonCommand.followedTemplates`.
  case templatesV1 = "templates.v1"
  /// Takes `HostSettings.nod`, and can run GraphCode Nod. Listed by a host's daemon only.
  case nodV1 = "nod.v1"
  /// Takes `DaemonCommand.nod`. Listed by a host's daemon only.
  case nodChatV1 = "nodChat.v1"
  /// Takes `DaemonCommand.nodModels`. Listed by a host's daemon only.
  case nodModelsV1 = "nodModels.v1"
  /// Never announced: `DaemonEvent.reply` goes to whoever sent a `replyID`, frame by frame.
  case replyV1 = "reply.v1"
}

extension DaemonEvent {
  /// What a connection must have announced to be sent this event, or `nil` for the
  /// events every client has always been sent. **Exhaustive on purpose**: adding a
  /// case to `DaemonEvent` does not compile until its author has decided here whether
  /// a client that predates it may receive it — and the one delivery path
  /// (`GraphStore.deliver`) enforces the answer, so the daemon's default is that a
  /// connection which never announced anything gets no new event type. That default is
  /// the safety mechanism for clients already in the field, which are exactly the ones
  /// that never announce; the handshake is how a newer client opts in.
  public var requiredCapability: ClientCapability? {
    switch self {
    case .recentProjectsListed, .graphChanged, .errorOccurred, .mailbox, .nodModels,
      .quickChatsListed, .quickChatChanged, .quickChatDeleted, .quickChatActivity:
      return nil
    case .nodesChanged: return .nodesChanged
    case .handover: return .handoverV1
    case .hostsChanged: return .hostsV1
    case .reply: return .replyV1
    case .nod: return .nodChatV1
    }
  }
}

/// Mutations against exactly one project's graph — this is what `GraphStore.handle`
/// takes, and (before Phase 4) was itself called `DaemonCommand`. Deliberately thin:
/// each case is a mutation something in the app actually reaches for. There's still no
/// general `updateGraph` — not because it's hard, but because nothing needs it yet, and
/// a wire protocol is easier to extend than to narrow. `renameNode` is the shape a
/// further per-field edit should follow rather than the first argument for a
/// catch-all: one named command says what changed, so the daemon can decide what a
/// change of *that* field means.
/// `indirect` because `.subGraphCommand` nests a `GraphCommand` inside itself — a
/// composite node's sub-graph takes exactly the same commands its parent graph does,
/// which is the point: there's no second execution engine, just the orchestrator running
/// a graph inside a graph (docs/05-orchestrator.md#responsibilities item 6).
public indirect enum GraphCommand: Codable, Sendable, Equatable {
  /// One command for every loop type — see `NodeDraft` for why the three type-specific
  /// create commands collapsed into this. An invalid draft is rejected by the daemon,
  /// not silently turned into a half-configured node.
  ///
  /// Note what a time-based draft does *not* carry: an interval. That cadence lives
  /// inside the node's own session, written into its prompt as a `/loop`/`/schedule`
  /// directive (see `LoopNode.triggerPrompt`).
  case createNode(NodeDraft)
  /// `spec` carries what the canvas's edge drop editor collected — kind, condition,
  /// payload transform (docs/06-ux-terminals.md#creating-edges). `EdgeSpec()`'s
  /// defaults reproduce the plain always-firing `.handoff` every edge was before the
  /// editor existed.
  case createEdge(from: UUID, to: UUID, spec: EdgeSpec)
  /// Compare configuration before editing the same edge in place. Runtime fireCount
  /// is deliberately not a precondition or a client-writable field. Endpoints stay
  /// fixed. Supports the root or one explicit direct composite, not deeper wrappers.
  case updateEdge(id: UUID, from: UUID, to: UUID, expectedSpec: EdgeSpec, spec: EdgeSpec)
  /// Move an edge's source to `newFrom`, keeping its id, spec, target and fire count —
  /// how the canvas moves a loop (and its subtree) under a different parent. One
  /// command rather than delete + create so nothing in between can fire, unblock or
  /// lose the edge, and the target's running session is never touched. Refused when the
  /// edge no longer starts at `expectedFrom`, for self-parenting, and for an unguarded
  /// edge whose new source sits in its target's own subtree (`EdgeRewireRefusal`). A
  /// daemon that predates it answers "unrecognized command" instead of applying it.
  case retargetEdge(id: UUID, expectedFrom: UUID, newFrom: UUID)
  case nodeCheckApproved(UUID)
  case nodeCheckRejected(UUID)
  /// Give a loop a new title. Only the title — a loop's identity is its `id` (which is
  /// also its `zmx` session name, see `SurfaceRef`), so renaming touches nothing the
  /// session, its edges, or its persistence are keyed on. A running loop keeps running
  /// under the new name.
  ///
  /// An empty or whitespace-only title is refused rather than applied: the graph, the
  /// sidebar, and the canvas would all render a nameless card, and there is no undo.
  case renameNode(UUID, title: String)
  /// Releases a blank-titled Claude launch hold immediately when title suggestion finishes
  /// without a name (failure, missing CLI, or collision).
  case releaseTitleLaunchHold(UUID)
  /// Edit a live loop's configuration — the partial-edit counterpart to `renameNode`,
  /// carrying only the fields being changed (`NodeUpdate`). Observer-side fields
  /// (predicate, intervals, metric) apply immediately; session-facing ones (goal
  /// summary, prompt, check) are nudged into a live session and recorded in the node's
  /// memory for its next wake. A loop may not change its *own* stop condition.
  case updateNode(UUID, update: NodeUpdate)
  /// Give a sketch a shape — goal, turn or timed — keeping everything else it is:
  /// same id, same session, same edges, same memory. A mutation on the existing node,
  /// never a create + delete, so anything keyed on the node's id survives untouched.
  /// Refused for any node that isn't a sketch; demotion has no wire shape at all
  /// (`SketchPromotion` carries no `.sketch` case).
  ///
  /// `promotedBy` is attributed the way `updateNode`'s `updatedBy` is (`ZMX_SESSION`,
  /// honest-by-default) — and enforces the same rule with teeth: a goal promotion that
  /// carries a predicate is refused when the promoter is the promoted, because a
  /// promotion is the one other doorway through which a loop could hand itself its own
  /// stop condition. Optional so frames from clients that predate the field decode as
  /// an unattributed promotion rather than failing.
  case promoteNode(UUID, promotion: SketchPromotion, promotedBy: UUID?)
  /// Stop a following loop from reading its template — see
  /// `LoopNode.templateFollow`. Detaching converts it to a snapshot *in place*: the
  /// brief the node already carries keeps running exactly as it is, and the next
  /// edit to the template's file no longer reaches it. One local tweak should never
  /// force a fork of the shared file, which is what editing a followed template
  /// otherwise asks for.
  case detachTemplate(UUID)
  /// Append a learned note to a node's memory log (`NodeMemory`) — what `graphcode
  /// node memo` rides on. `from` is attributed the same way `messageNode`'s is.
  case memoNode(UUID, text: String, from: UUID?)
  /// Report a goal loop's goal as met — what `graphcode node done` rides on, and the one
  /// completion signal every backend can send (#346). `from` is attributed the same way
  /// `memoNode`'s is; `nil` is a human at the Mac's own shell.
  case completeNode(UUID, result: String?, from: UUID?)
  /// Replace a node's playbook — its refinable supplemental prompt
  /// (`NodeMemory.refinePlaybook`), what `graphcode node refine` rides on. The
  /// continual-harness counterpart to `memoNode`: a memo appends one fact to the log,
  /// a refinement rewrites the *method* the next wake reads. A loop may refine itself
  /// — that is the point — because the things refinement must never touch (the goal,
  /// the predicate, the budget, the briefing) live elsewhere and keep their own
  /// guards. `from` is attributed the same way `memoNode`'s is.
  case refineNode(UUID, text: String, from: UUID?)
  /// Restore the playbook's previous version, consuming one snapshot — the undo that
  /// makes whole-document refinement safe.
  case rollbackRefinement(UUID, from: UUID?)
  /// Type a message into a node's live session, right now — the ad-hoc counterpart to
  /// a `.message` edge, sharing its transport and its deliverability rules
  /// (`MessageBus`). This is what `graphcode node send` rides on, and its reason to
  /// exist is loops talking to *each other*: an edge is a standing relationship a human
  /// drew in advance, where this is one loop deciding mid-run that a peer should know
  /// something. `from` is the sending loop when the CLI could attribute it
  /// (`ZMX_SESSION`, the same mechanism as `NodeDraft.createdBy`), so the target sees
  /// who's talking; nil from a human's shell.
  ///
  /// `followUp` is `node send --follow-up`: don't interrupt — stage the message to the
  /// target's memory and type it in when the target next goes idle, rather than
  /// mid-turn. Optional so frames from clients that predate the flag decode as the
  /// immediate send they always were.
  case messageNode(UUID, text: String, from: UUID?, followUp: Bool?)
  /// `messageNode` for every loop at once, composites' workers included — the Loop menu's
  /// Send Message to All Loops…. Each loop is typed into when its session takes input and
  /// staged to its memory when it cannot, so none is left out. A sending loop is not told
  /// its own message.
  case broadcastMessage(text: String, from: UUID?)
  /// Drop a note onto the project's Mailroom — the shared, unaddressed board (`graphcode
  /// mail post`) any loop can write to for *whoever comes next*, without naming a
  /// recipient or drawing an edge first. `topic` groups threads for watchers; `from` is
  /// attributed exactly as `messageNode`'s is (`ZMX_SESSION`), or `nil` from a human's
  /// shell. Refused outright while the beta ramp has the Mailroom off
  /// (`mailroomEnabled` in `~/.graphcode/settings.json`) — a silent no-op would read,
  /// to the loop that sent it, as a post nobody answered.
  case mailroomPost(text: String, topic: String?, from: UUID?)
  /// **Refused by a daemon from this version on.** This was the acknowledgement half of
  /// `mail inbox` — "advance my cursor to the newest post" — sent after a CLI had read
  /// the posts off its snapshot. Snapshots carry no posts now, and the cursor moves only
  /// through mail actually handed over (`MailboxQuery.advanceCursor`); a client still
  /// sending this is older than the daemon and would otherwise have its cursor moved
  /// past mail it never saw. Kept on the wire so that client gets an answer that says
  /// so instead of a hang-up.
  case mailroomInbox(from: UUID?)
  /// Subscribe (`on: true`) or unsubscribe (`on: false`) the calling loop to Mailroom
  /// posts — `graphcode mail watch`. A watched post is delivered the way a
  /// `--follow-up` message is: typed into a live idle session, staged to a busy one's
  /// memory, and for a loop that is gone, nowhere — the post itself is the durable
  /// half, waiting at the next wake. `topic` filters; `nil` hears everything.
  case mailroomWatch(on: Bool, topic: String?, from: UUID?)
  /// Removes the node, every edge touching it, and its detached session. Irreversible
  /// — the app confirms before sending this.
  case deleteNode(UUID)
  case deleteEdge(UUID)
  /// Stop a running loop from the monitor: it resolves to `.stopped` and its session is
  /// asked to stop looping (`MessageBus.stopRequest`), keeping the transcript and the
  /// agent alive. The session is only killed when it can't be reached to be asked. The
  /// node itself stays in the graph — stopping is not deleting.
  case stopNode(UUID)
  /// Kill a loop's session and bring it straight back on the same transcript — the verb
  /// for "`zmx` or the backend CLI was replaced under every running loop". Unlike the
  /// kill `stopNode` falls back to, the banked session id survives, so the relaunch is a
  /// resume rather than a fresh pass. An unattended loop is relaunched by the daemon; an
  /// attended one comes back when a human next opens it, exactly as after a reboot. A
  /// composite restarts its workers.
  case restartNode(UUID)
  /// Bring a resolved loop's ended session back on its transcript — sent when a human
  /// opens the loop. Never re-issues the met goal. For a chat-surface (Nod) loop that is
  /// not resolved, starts its session if none is running: no terminal pane does that.
  case resumeSession(UUID)
  /// `restartNode` for every unresolved loop in the graph, workers included.
  case restartSessions
  /// Route a command into a composite node's sub-graph. Editing a composite's insides is
  /// the same set of operations as editing any graph, so it reuses them wholesale rather
  /// than growing a parallel vocabulary.
  case subGraphCommand(nodeID: UUID, command: GraphCommand)
  /// Dry-run a composite node's sub-graph once, before its real trigger is armed
  /// (docs/08-quality-and-token-budgets.md#managing-token-usage).
  case pilotComposite(UUID)
  /// Arm a piloted composite node against its live trigger. Refused unless it has
  /// actually been piloted — that refusal is the whole safety mechanism.
  case armComposite(UUID)
  /// Pull fresh usage readings for every node from their backends. Explicit rather than
  /// polled: it costs a subprocess per session, and nobody needs it except while the
  /// usage panel is open.
  case refreshUsage
  /// Splice loops read out of an export bundle into this graph — see
  /// `GraphImportRequest` for why the daemon, not the client, performs the merge.
  case importNodes(GraphImportRequest)
}

/// What `graphcoded` pushes back — to the client that sent a command and to every
/// other connected client subscribed to the same project, so two open windows never
/// disagree about that project's graph state. `graphChanged` always carries the *full*
/// graph rather than a diff: simplest possible thing that keeps every client in sync,
/// and small enough at this scale that a diff protocol isn't worth the complexity yet —
/// with one exception. The Mailroom's posts are left out (`LoopGraph.wireSnapshot()`)
/// and their digest sent instead: they were three quarters of every frame on a busy
/// graph, re-sent to every client on every change, and a client reads them through
/// `DaemonCommand.mailbox` when it actually wants them.
/// The graph's own `project` field is what tells a client which project a
/// `graphChanged` event belongs to — there's no separate "project opened" event,
/// because joining a project already gets one of these as an immediate snapshot (see
/// `GraphStore.addConnection`).
public enum DaemonEvent: Codable, Sendable, Equatable {
  case recentProjectsListed([ProjectRef])
  case graphChanged(LoopGraph)
  case quickChatsListed([QuickChat])
  case quickChatChanged(QuickChat)
  case quickChatDeleted(UUID)
  case quickChatActivity(id: UUID, activity: QuickChatActivity)
  case errorOccurred(String)
  /// The answer to a `DaemonCommand.mailbox`, sent only to the connection that asked.
  /// `projectPath` is the canonical spelling the daemon routed the query to, which is
  /// the id an app keys its projects by.
  case mailbox(projectPath: String, mailbox: Mailbox)
  /// The presence poll's broadcast: only the loops whose reading, activity, summary or
  /// board changed on this tick, as whole `LoopNode` values, instead of the whole graph
  /// every fifteen seconds (issue #288's background load — on a busy graph something
  /// changes almost every tick, and the tick shipped 50 KB to say which pill moved).
  /// A client merges them into the snapshot it holds by id. Sent only to a connection
  /// that announced `ClientCapability.nodesChanged`; every other connection gets the
  /// whole snapshot for the same tick, as it always did.
  ///
  /// `revision` orders it against snapshots: the daemon stamps every frame for a graph
  /// from one counter (`LoopGraph.revision`), and a client applies a delta only when it
  /// is newer than the graph it holds. That is what makes it safe for an undelivered
  /// snapshot to be superseded by a later one while a delta queued behind it still
  /// arrives — the delta is older than what the client has, and is dropped.
  case nodesChanged(projectPath: String, revision: Int, nodes: [LoopNode])
  /// How handing a project to its host goes. Sent only to a connection that announced
  /// `ClientCapability.handoverV1`.
  case handover(HandoverEvent)
  /// Every host that owns projects, whenever one of them changes. Sent only to a connection
  /// that announced `ClientCapability.hostsV1`, and first as the answer to that.
  case hostsChanged([HostStatus])
  /// To the one connection that sent a frame with this `replyID` (`CommandFrame`).
  case reply(id: UUID, OwnReply)
  /// The answer to `DaemonCommand.nod`, and never sent by itself.
  case nod(NodHostAnswer)
  /// The answer to `DaemonCommand.nodModels`, and never sent by itself.
  case nodModels(NodModelAnswer)
}
