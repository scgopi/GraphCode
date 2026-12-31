import Foundation
import MailroomKit

/// Argument parsing and output formatting for the `graphcode` CLI
/// (docs/03-architecture.md#cli-graphcode).
///
/// Lives in `GraphcodeKit` rather than in the CLI target's own sources so it's testable
/// from `graphcodeTests` without spawning the binary — the same reasoning that put
/// `GraphStore` here instead of inside `graphcoded`.
///
/// No third-party argument parser: the surface is a handful of verbs, and adding a
/// dependency to the one target that has to stay a plain command-line tool isn't worth
/// it for that.
public enum GraphcodeCommand: Equatable, Sendable {
  case help
  /// `json` prints a JSON array for tools that enumerate projects and workspaces.
  case listProjects(json: Bool)
  /// The support directories `GRAPHCODE_SUPPORT_DIR` can point every other verb at, read
  /// from disk by `Workspace.all()` — no daemon, since each workspace has its own.
  case listWorkspaces(json: Bool)
  case status(projectPath: String)
  /// `into` is the composite whose sub-graph the loop belongs in, when one was named —
  /// the command is the same, addressed at a nested graph instead of this one.
  /// `wish` is what a Nod loop should run on, which the daemon turns into `draft.nodPick`.
  case createNode(projectPath: String, draft: NodeDraft, into: UUID? = nil, wish: NodWish? = nil)
  case listModels(projectPath: String?, json: Bool)
  case createEdge(projectPath: String, from: UUID, to: UUID, spec: EdgeSpec)
  case stopNode(projectPath: String, nodeID: UUID)
  /// Kill the loop's session and resume it on the same transcript — the verb for a
  /// replaced `zmx` or backend CLI. `restartSessions` does it for every live loop.
  case restartNode(projectPath: String, nodeID: UUID)
  case openNode(projectPath: String, nodeID: UUID, how: OpenRequest = .open)
  case restartSessions(projectPath: String)
  case deleteNode(projectPath: String, nodeID: UUID)
  case sendMessage(projectPath: String, nodeID: UUID, text: String, followUp: Bool = false)
  case updateNode(projectPath: String, nodeID: UUID, update: NodeUpdate)
  /// Give a sketch a shape — the CLI half of the canvas's "Promote to…" menu. The
  /// promoter's identity is attributed at execution (`ZMX_SESSION`), not parsed here,
  /// matching how `updateNode` fills `updatedBy`.
  case promoteNode(projectPath: String, nodeID: UUID, promotion: SketchPromotion)
  case memoNode(projectPath: String, nodeID: UUID, text: String)
  /// Report a goal loop's goal as met; the trailing words are the result, optional.
  case completeNode(projectPath: String, nodeID: UUID, result: String?)
  /// Replace the loop's playbook (`NodeMemory.refinePlaybook`) — trailing words, or a
  /// whole file via `--file` since a playbook is a multi-line document and argv words
  /// arrive flattened. `--rollback` restores the previous version instead.
  case refineNode(projectPath: String, nodeID: UUID, text: String)
  case rollbackRefinement(projectPath: String, nodeID: UUID)
  case pilotComposite(projectPath: String, nodeID: UUID)
  case armComposite(projectPath: String, nodeID: UUID)
  case usage(projectPath: String)
  /// Kill `zmx` sessions no graph node in any workspace owns anymore — the on-demand
  /// recovery for PTY exhaustion (#197). No project path: orphanhood is a machine-wide
  /// question, and scoping it to one project is exactly the mistake that kills live
  /// sessions.
  case reap(dryRun: Bool)
  case exportNode(projectPath: String, nodeID: UUID, output: String, includeChildren: Bool = false)
  case exportGraph(projectPath: String, output: String)
  case importNodes(projectPath: String, fromZip: String, asChildOf: UUID? = nil)
  /// The Mailroom verbs (docs/03-architecture.md#cli-graphcode): the shared,
  /// unaddressed board any loop can write to and read. Attribution is not parsed —
  /// like `sendMessage`, the sender comes from `ZMX_SESSION` at execution.
  case mailroomPost(projectPath: String, topic: String?, text: String)
  /// Read unread, then mark the board read — the cursor belongs to the calling loop,
  /// so this verb only means anything run from inside a session. `--headlines` prints
  /// one triage line per unread post instead of full bodies (pair it with `read`);
  /// `--mark` advances the cursor without printing the backlog ("start me from now");
  /// `--json` emits the unread posts machine-readably; `--full` insists on every body
  /// where the verb would otherwise triage a large backlog down to headlines itself.
  case mailroomInbox(
    projectPath: String, headlines: Bool, mark: Bool, json: Bool, full: Bool)
  /// One post in full, by id — the deep-read half of `sync --headlines` triage.
  /// Read-only: the post is in the snapshot, no command reaches the daemon.
  case mailroomRead(projectPath: String, postID: Int)
  /// The whole board, read-only: no command reaches the daemon, no cursor moves.
  /// `--search` filters by substring across author/topic/body; `--json` emits the
  /// board machine-readably.
  case mailroomList(projectPath: String, search: String?, json: Bool)
  /// Subscribe (`on: true`, `--topic` filters) or unsubscribe (`--off`) the calling
  /// loop; like `sync`, the subscription belongs to a loop, not a shell.
  case mailroomWatch(projectPath: String, on: Bool, topic: String?)

  public enum ParseError: Error, Equatable {
    case unknownCommand(String)
    case unknownOption(String)
    case missingArgument(String)
    case invalidValue(argument: String, value: String)
    case invalidDraft
    case nodUnavailable(NodAvailability.Refusal)
    /// `--provider` and `--level` mean nothing to the other backends.
    case onlyForNod(String)
    case exactModelOnUpdate(String)
  }

  public static let helpText = """
    graphcode — drive a graph of loops from the shell.

    USAGE
      graphcode projects [--json]
      graphcode workspaces [--json]  every workspace on this machine, * marking the
                           current one; point GRAPHCODE_SUPPORT_DIR at a path to use it.
                           --json prints either list as a JSON array
      graphcode status <project-path>
      graphcode models [<project-path>] [--json]   providers and model ids a Nod loop can
                           run on, here or on the machine that runs the project
      graphcode node create <project-path> --title <t> --type <main|turn|goal|time|composite> [options]
      graphcode node stop <project-path> <node-id>
      graphcode node restart <project-path> <node-id>  kill its session and resume it on
                           the same transcript — for a replaced zmx or backend CLI
      graphcode node open <project-path> <node-id> [--unless-finished | --check]
                           start its session if it has none, as opening its terminal
                           does; exit 3 when it cannot be opened. --unless-finished also
                           refuses a finished loop, and --check only says so
      graphcode sessions restart <project-path>        the same, for every live loop
      graphcode node delete <project-path> <node-id>   removes it, its edges, session
                           and memory — irreversible; stop is the reversible verb
      graphcode node send <project-path> <node-id> [--follow-up] <message…>
      graphcode node update <project-path> <node-id> [options]
      graphcode node promote <project-path> <node-id> --type <goal|turn|time> [options]
                           give a main loop a shape, or turn a goal loop time-based
                           and back, keeping its session, edges and memory
      graphcode node memo <project-path> <node-id> <note…>
      graphcode node done <project-path> <node-id> [result…]
      graphcode node refine <project-path> <node-id> <playbook…|--file f|--rollback>
      graphcode node pilot <project-path> <node-id>     dry-run a composite
      graphcode node arm <project-path> <node-id>       arm it (needs a pilot first)
      graphcode edge create <project-path> <from-id> <to-id> [--kind <k>] [--condition <c>]
      graphcode mail post <project-path> [--topic <t>] <notice…>
                           post a notice to the whole graph, for whoever comes next
      graphcode mail inbox <project-path> [--headlines] [--full] [--mark] [--json]
                           read your unread mail; what prints is what is marked read.
                           A large backlog prints as headlines on its own and says
                           so — --full insists on every body, --headlines insists on
                           triage lines (deep-read either with `read`) — and comes a
                           page at a time: run it again for the next page. --mark
                           marks everything read without printing it, --json is the
                           machine-readable shape. Combined, the output wins in the
                           order --json > --mark > --headlines > --full
      graphcode mail read <project-path> <post-id>
                           one post in full — the deep-read half of --headlines
      graphcode mail list <project-path> [--search <text>] [--json]
                           the whole room, read-only — no cursor moves; --search
                           filters by substring across author, topic and body
      graphcode mail watch <project-path> [--topic <t>] [--off]
                           have matching posts typed into this loop's session as they
                           land; --off stops watching
      graphcode usage <project-path>
      graphcode reap [--dry-run]   recover suspected orphaned zmx sessions when PTYs
                           cannot be allocated or deleted loops leave sessions behind
      graphcode node export <project-path> <node-id> [--output file.zip] [--no-children]
                           packages the loop and everything descended from it — child
                           loops, sub-loops, session memory — into a shareable zip
      graphcode graph export <project-path> [--output file.zip]
      graphcode node import <project-path> <file.zip> [--as-child-of <parent-id>]
                           splices a bundle's loops in with fresh identities; name a
                           parent to hang them under an existing loop

    The reserved path graphcode://global addresses the always-resident global graph —
    the app's pinned "Graph" row — which every other verb accepts wherever
    <project-path> appears.

    A loop created with --into lives inside its composite's sub-graph, but its id is
    still unique across the whole tree: node stop/delete/send/update/memo/refine and
    edge create accept it as-is, paired with the project path of the graph the
    composite belongs to.

    RECOVERY AND SAFETY
      Use `graphcode projects` to discover project paths and `status` to inspect state
      before retrying a command. `GRAPHCODE_SUPPORT_DIR` selects the workspace for
      ordinary commands (`graphcode workspaces` lists them); `reap` is the exception:
      it reads every discovered workspace on this machine and queries zmx directly, so
      it also works when graphcoded is down.
      `graphcode reap --dry-run` is read-only and must be run first. Plain `reap` kills
      sessions that have no owner in any persisted graph, quick-chat store, or terminal
      layout; attached sessions are protected. Do not use reap for ordinary cleanup.
      `node stop` is reversible; `node delete` removes the node, edges, memory, and
      session irreversibly. `--help` and `-h` only print this help and never execute a
      command. Unknown options are errors; do not guess flag spellings.

    NODE OPTIONS
      --into <composite-id>  create this loop *inside* that composite's sub-graph rather
                           than beside it — the CLI half of "add loops inside".
                           (`edge create` has its own --into; that one takes a project
                           path and only means anything on a --kind spawn.)
      --check <text>       what a human verifies each turn; optional
      --goal <text>        required for --type goal
      --predicate <cmd>    optional stop condition for --type goal (exit 0 = met)
      --prompt <text>      required for --type time; put the cadence in it (/loop 1h …).
                           For --type main it is the optional starting note, and the
                           loop starts on it at once; without one it waits to be opened
      --heartbeat <secs>   for --type time, experimental: the daemon delivers the prompt
                           every interval instead of the prompt carrying /loop. Needs
                           "Daemon heartbeat" enabled in the app's Settings; the prompt
                           is then the bare task, no cadence in it
      --backend <name>     claudeCode | copilotCLI | codex | openCode | pi | antigravity | nod
                           — default: run from inside a loop, the creating loop's
                           backend; otherwise the default in Settings -> Sessions
      --model <tier>       fast | standard | capable           (default: by loop type).
                           With --backend nod also an exact id from `graphcode models`
      --provider <name>    with --backend nod: claude | copilot | codex | antigravity
      --level <level>      with --backend nod: low | medium | high | xhigh | max, if the
                           model has it
      --metric <cmd>       how the loop's performance is measured — fed into its prompt
                           so it can score itself as it works, and sampled by graphcoded
                           once per cycle pass (last stdout line must be a number)
      --direction <d>      minimize | maximize                 (default: maximize)
      --budget <tokens>    for --type goal: end the loop once its backend reports this
                           many tokens spent — input + output + every cache-read and
                           cache-creation token the API metered. On Claude Code each
                           turn re-meters the whole context as cache reads, so a
                           budget burns per turn, not per hour. Reported, never
                           estimated — a loop whose backend reports nothing is never
                           stopped by a budget
      --skip-unchanged     for --type goal: while the session is busy, don't re-run
                           the predicate while HEAD and the dirty file list are
                           unchanged since its last failure. An idle session gets
                           one more predicate run and failure notice per unchanged
                           tree, then polls stay quiet until the tree changes —
                           the loop is the only writer of its own tree, so waiting
                           on a change would wait on the loop itself

    UPDATE OPTIONS (node update; pass only what changes)
      --goal, --predicate, --prompt, --check, --metric, --direction as above
      --model <tier>       fast | standard | capable, from the next launch. The exact model
                           of a Nod chat is changed in the chat's own model menu
      --poll <seconds>     how often the predicate is polled
      --stall <seconds>    stall bound; 0 clears it
      --budget <tokens>    token budget, counted as at creation; 0 clears it
      --heartbeat <secs>   daemon heartbeat interval; 0 returns cadence to the prompt
      --skip-unchanged <true|false>
      A loop may not change its own --predicate or --budget: the verifier stays outside
      the verified. Session-facing changes reach a live session as a [graphcode] notice.

    SEND OPTIONS (node send)
      --follow-up          first word after the id: don't interrupt — the message is
                           staged to the loop's memory and typed into its session when
                           it next goes idle, instead of mid-turn

    PROMOTE OPTIONS (node promote; each target asks for its one decision)
      --type goal          with --goal <text> (required); --predicate, --metric,
                           --direction as above. A loop may not set its own
                           --predicate through promotion, the same rule update holds.
      --type turn          with --pause <every-turn|before-writes>  (default: every-turn)
      --type time          with --prompt <text> (required); put the cadence in it
      A main loop can take any shape and never goes back to main. A goal loop can
      become time-based (--type time) and a time-based loop a goal loop (--type goal);
      turn and composite loops keep theirs. A loop may not drop its own goal.

    node memo appends a note to the loop's own memory log — what the next pass reads
    before starting. Record dead ends and decisions, not a transcript.

    node done reports a goal loop's goal as met, with an optional result. Run it only
    once the goal holds — never while waiting on mail, CI, or loops it created. A
    predicate still decides, and a leader resolves once the loops it created have.

    node refine replaces the loop's playbook — its own distilled method, carried into
    every wake ahead of the history. Whole document each time (--file for multi-line);
    the old version is snapshotted, --rollback restores it. A loop may refine itself;
    it still may not touch its goal, predicate, or budget.

    EDGE OPTIONS
      --kind <k>           handoff | message | spawn           (default: handoff)
      --condition <c>      always | onSuccess | onFailure      (default: always)
      --into <path>        spawn into a different project (--kind spawn only); this is
                           how the global graph dispatches work into a project

    MAILROOM
      The shared, unaddressed board: `node send` reaches one peer you already know;
      a notice is addressed to nobody, left for whoever comes next and found by loops
      that did not exist when it was written. Run from inside a loop, posts are
      attributed to that loop (`ZMX_SESSION`, the same mechanism as `node send`); from
      a human's shell they read as from "a human". `inbox` and `watch` need that loop
      identity — the read cursor and the subscription belong to a loop — so a human
      reads the room with `list`. A notice is a note to a peer, not a transcript: 1 KB
      bound, and `--topic <t>` groups a thread (a watcher of a topic only hears
      matching posts; watched posts are delivered like a --follow-up message). The
      letters copied from `direct` and `handoff` traffic never ring watchers — they
      are the room's copy of something that already had its own delivery, so a watch
      on those topics alone stays silent.
    EXIT CODES
      0   done
      1   bad usage, or graphcoded refused the command
      69  graphcoded unreachable — nothing was sent, so retrying is safe
      75  sent but never acknowledged — it may have been applied. Check `graphcode
          status` rather than re-running: create, send and memo are not idempotent.

    Everything talks to graphcoded, not to the app, so these work whether or not a
    window is open.

    COMMON WORKFLOWS
      graphcode projects
      graphcode status <project-path>
      graphcode node send <project-path> <node-id> --follow-up <message…>
                           stage work without interrupting an active turn
      graphcode mail inbox <project-path>
                           check what other loops left for you before starting a pass
      graphcode mail post <project-path> --topic claims issue #12 is mine
                           stake a claim where every loop will find it, addressed to no one
      graphcode node pilot <project-path> <composite-id>
      graphcode node arm <project-path> <composite-id>
                           pilot before arming a proactive routine
      graphcode reap --dry-run
                           inspect suspected PTY orphans before any kill
    """

  public static func parse(_ arguments: [String]) throws -> GraphcodeCommand {
    do {
      return try parseVerb(arguments)
    } catch is HelpRequested {
      return .help
    }
  }

  /// Thrown from wherever `--help` turns up in place of the argument that was expected.
  /// `graphcode node create --help` used to fail with "missing project-path", because the
  /// only help check was on the first argument and everything after a verb was read
  /// positionally — so the one moment a caller admits they don't know the arguments was
  /// the one moment they were required to supply them.
  private struct HelpRequested: Error {}

  private static func isHelpFlag(_ argument: String) -> Bool {
    argument == "--help" || argument == "-h"
  }

  // swiftlint:disable:next cyclomatic_complexity
  private static func parseVerb(_ arguments: [String]) throws -> GraphcodeCommand {
    var arguments = arguments
    guard !arguments.isEmpty else { return .help }

    switch arguments.removeFirst() {
    case "help", "-h", "--help":
      return .help

    case "projects":
      if arguments.contains(where: isHelpFlag) { throw HelpRequested() }
      try validateFlags(arguments, allowed: ["json"])
      return .listProjects(json: arguments.contains("--json"))

    case "workspaces":
      if arguments.contains(where: isHelpFlag) { throw HelpRequested() }
      try validateFlags(arguments, allowed: ["json"])
      return .listWorkspaces(json: arguments.contains("--json"))

    case "models":
      if arguments.contains(where: isHelpFlag) { throw HelpRequested() }
      let path = arguments.first?.hasPrefix("--") == false ? arguments.removeFirst() : nil
      try validateFlags(arguments, allowed: ["json"])
      return .listModels(projectPath: path, json: arguments.contains("--json"))

    case "status":
      let path = try take(&arguments, name: "project-path")
      try validateFlags(arguments, allowed: [])
      return .status(projectPath: path)

    case "usage":
      let path = try take(&arguments, name: "project-path")
      try validateFlags(arguments, allowed: [])
      return .usage(projectPath: path)

    case "sessions":
      let verb = try take(&arguments, name: "sessions subcommand")
      guard verb == "restart" else { throw ParseError.unknownCommand("sessions \(verb)") }
      let path = try take(&arguments, name: "project-path")
      try validateFlags(arguments, allowed: [])
      return .restartSessions(projectPath: path)

    case "reap":
      if arguments.contains(where: isHelpFlag) { throw HelpRequested() }
      let flags = try parseReapFlags(arguments)
      return .reap(dryRun: flags["dry-run"] != nil)

    case "graph":
      let verb = try take(&arguments, name: "graph subcommand")
      guard verb == "export" else { throw ParseError.unknownCommand("graph \(verb)") }
      let path = try take(&arguments, name: "project-path")
      try validateFlags(arguments, allowed: ["help", "output"])
      let flags = parseFlags(arguments)
      if flags["help"] != nil { throw HelpRequested() }
      let output = flags["output"] ?? "\(path.split(separator: "/").last ?? "graph").zip"
      return .exportGraph(projectPath: path, output: output)

    case "node":
      let verb = try take(&arguments, name: "node subcommand")
      let path = try take(&arguments, name: "project-path")
      switch verb {
      case "export":
        return try parseNodeExport(&arguments, projectPath: path)

      case "import":
        return try parseNodeImport(&arguments, projectPath: path)

      case "create":
        var into: UUID?
        if let raw = parseFlags(arguments)["into"] {
          guard let id = UUID(uuidString: raw) else {
            throw ParseError.invalidValue(argument: "--into", value: raw)
          }
          into = id
        }
        let draft = try parseDraft(arguments, projectPath: path)
        return .createNode(
          projectPath: path, draft: draft, into: into, wish: nodWish(arguments, for: draft))
      case "stop", "restart", "open", "delete", "pilot", "arm", "send", "update", "memo", "promote",
        "refine", "done":
        let raw = try take(&arguments, name: "node-id")
        guard let nodeID = UUID(uuidString: raw) else {
          throw ParseError.invalidValue(argument: "node-id", value: raw)
        }
        switch verb {
        case "pilot":
          try validateFlags(arguments, allowed: [])
          return .pilotComposite(projectPath: path, nodeID: nodeID)
        case "arm":
          try validateFlags(arguments, allowed: [])
          return .armComposite(projectPath: path, nodeID: nodeID)
        case "delete":
          try validateFlags(arguments, allowed: [])
          return .deleteNode(projectPath: path, nodeID: nodeID)
        case "restart":
          try validateFlags(arguments, allowed: [])
          return .restartNode(projectPath: path, nodeID: nodeID)
        case "open":
          try validateFlags(arguments, allowed: ["unless-finished", "check"])
          let how: OpenRequest =
            arguments.contains("--check")
            ? .check : arguments.contains("--unless-finished") ? .unlessFinished : .open
          return .openNode(projectPath: path, nodeID: nodeID, how: how)
        case "promote":
          return .promoteNode(
            projectPath: path, nodeID: nodeID, promotion: try parsePromotion(arguments))
        case "send":
          // `--follow-up` is recognised only as the first word after the id, so it can
          // still be *sent* by putting it anywhere later in the message.
          var followUp = false
          if arguments.first == "--follow-up" {
            followUp = true
            arguments.removeFirst()
          }
          // Everything after the id is the message — joined rather than flagged, so
          // `graphcode node send <path> <id> tests are green, ship it` needs no quoting
          // gymnastics from the agent typing it.
          let text = arguments.joined(separator: " ").trimmingCharacters(in: .whitespaces)
          guard !text.isEmpty else { throw ParseError.missingArgument("message") }
          return .sendMessage(projectPath: path, nodeID: nodeID, text: text, followUp: followUp)
        case "update":
          return .updateNode(projectPath: path, nodeID: nodeID, update: try parseUpdate(arguments))
        case "memo":
          // Joined like `send`, and for the same reason: a note should cost no quoting.
          let text = arguments.joined(separator: " ").trimmingCharacters(in: .whitespaces)
          guard !text.isEmpty else { throw ParseError.missingArgument("note") }
          return .memoNode(projectPath: path, nodeID: nodeID, text: text)
        case "done":
          let result = arguments.joined(separator: " ").trimmingCharacters(in: .whitespaces)
          return .completeNode(
            projectPath: path, nodeID: nodeID, result: result.isEmpty ? nil : result)
        case "refine":
          return try parseRefine(arguments, projectPath: path, nodeID: nodeID)
        default:
          try validateFlags(arguments, allowed: [])
          return .stopNode(projectPath: path, nodeID: nodeID)
        }
      default:
        throw ParseError.unknownCommand("node \(verb)")
      }

    // `artifactory` is what this shipped as, and live loops carry the old verb in
    // briefings and memory logs written before the rename. Accepted, undocumented.
    case "mail", "mailroom", "artifactory":
      return try parseMailroom(&arguments)

    case "edge":
      let verb = try take(&arguments, name: "edge subcommand")
      guard verb == "create" else { throw ParseError.unknownCommand("edge \(verb)") }
      let path = try take(&arguments, name: "project-path")
      let from = try takeUUID(&arguments, name: "from-id")
      let to = try takeUUID(&arguments, name: "to-id")
      try validateFlags(arguments, allowed: ["help", "kind", "condition", "into"])
      let flags = parseFlags(arguments)
      if flags["help"] != nil { throw HelpRequested() }
      var spec = EdgeSpec()
      if let raw = flags["kind"] {
        guard let kind = EdgeKind(rawValue: raw) else {
          throw ParseError.invalidValue(argument: "--kind", value: raw)
        }
        spec.kind = kind
      }
      if let raw = flags["condition"] {
        guard let condition = EdgeCondition(rawValue: raw) else {
          throw ParseError.invalidValue(argument: "--condition", value: raw)
        }
        spec.condition = condition
      }
      // Only meaningful on a `.spawn` — the one edge kind allowed to cross graphs.
      // Accepted regardless of kind and simply ignored elsewhere would be worse than
      // refusing: a human who typed it meant something by it.
      if let target = flags["into"] {
        guard spec.kind == .spawn else {
          throw ParseError.invalidValue(argument: "--into", value: target)
        }
        spec.spawnTargetProjectPath = target
      }
      return .createEdge(projectPath: path, from: from, to: to, spec: spec)

    case let other:
      throw ParseError.unknownCommand(other)
    }
  }

  private static func parseDraft(_ arguments: [String], projectPath: String) throws
    -> NodeDraft
  {
    try validateFlags(
      arguments,
      allowed: [
        "help", "title", "type", "into", "check", "goal", "predicate", "prompt",
        "heartbeat", "backend", "model", "provider", "level", "metric", "direction", "budget",
        "skip-unchanged",
      ])
    let flags = parseFlags(arguments)
    if flags["help"] != nil { throw HelpRequested() }
    guard let rawTitle = flags["title"] else { throw ParseError.missingArgument("--title") }
    // A loop fanning work out types the name it would say out loud — "Board Visibility" —
    // and the instruction to write it as one word is only ever an instruction. Folded
    // here, at the boundary, so a CLI-created loop is named the way every other one is
    // (see `LoopName`).
    let title = LoopName.folded(rawTitle) ?? rawTitle
    guard let rawType = flags["type"] else { throw ParseError.missingArgument("--type") }

    let loopType: LoopType
    switch rawType {
    // `sketch` too, because that is the word every graph on disk still serialises and
    // what any script written before the rename still passes.
    case "main", "sketch": loopType = .sketch
    case "turn", "turnBased": loopType = .turnBased
    case "goal", "goalBased": loopType = .goalBased
    case "time", "timeBased": loopType = .timeBased
    // `proactive` too, because that is what a composite still serialises as and what a
    // human reading an existing graph off disk will have in front of them.
    case "composite", "proactive": loopType = .composite
    default: throw ParseError.invalidValue(argument: "--type", value: rawType)
    }

    // No flag means no choice — the draft travels with `backend: nil` and the daemon
    // resolves it: the creating loop's own backend when this command came from inside a
    // session, Claude Code otherwise. Hardcoding the default here was how a Copilot
    // loop's children came out as Claude Code loops.
    var backend: CLISessionBackendKind?
    if let raw = flags["backend"] {
      guard let parsed = CLISessionBackendKind(rawValue: raw) else {
        throw ParseError.invalidValue(argument: "--backend", value: raw)
      }
      backend = parsed
    }

    for flag in ["provider", "level"] {
      guard let raw = flags[flag] else { continue }
      guard backend == .nod else { throw ParseError.onlyForNod("--\(flag)") }
      if raw.isEmpty { throw ParseError.missingArgument("a value for --\(flag)") }
    }
    var modelTier: ModelTier?
    if let raw = flags["model"] {
      modelTier = ModelTier(rawValue: raw)
      guard modelTier != nil || (backend == .nod && !raw.isEmpty) else {
        throw ParseError.invalidValue(argument: "--model", value: raw)
      }
    }

    var metricDirection = MetricDirection.maximize
    if let raw = flags["direction"] {
      guard let parsed = MetricDirection(rawValue: raw) else {
        throw ParseError.invalidValue(argument: "--direction", value: raw)
      }
      metricDirection = parsed
    }

    var tokenBudget: Int?
    if let raw = flags["budget"] {
      guard let value = Int(raw), value > 0 else {
        throw ParseError.invalidValue(argument: "--budget", value: raw)
      }
      tokenBudget = value
    }
    let skipsUnchanged = try parseSkipUnchanged(flags) ?? false

    var heartbeat: Double?
    if let raw = flags["heartbeat"] {
      guard let value = Double(raw), value.isFinite, value > 0 else {
        throw ParseError.invalidValue(argument: "--heartbeat", value: raw)
      }
      heartbeat = value
    }

    let draft = NodeDraft(
      title: title,
      loopType: loopType,
      checkDescription: flags["check"],
      triggerPrompt: flags["prompt"],
      heartbeatIntervalSeconds: loopType == .timeBased ? heartbeat : nil,
      // A turn-based loop needs something to do. `--prompt` is what a caller already
      // types for a timed loop's opening instruction, so it means the same thing here
      // rather than making them learn a second flag for the same idea.
      // A sketch's `--prompt` is its optional starting note, the same reuse.
      firstInstruction: loopType == .turnBased || loopType == .sketch ? flags["prompt"] : nil,
      goal: flags["goal"].map {
        GoalSpec(
          summary: $0, predicate: flags["predicate"],
          metricCommand: flags["metric"], metricDirection: metricDirection,
          tokenBudget: tokenBudget, skipsUnchangedWorkspace: skipsUnchanged)
      },
      backend: backend,
      modelTier: modelTier,
      startsAtOnce: loopType == .sketch && flags["prompt"] != nil ? true : nil)

    // The same validation the daemon applies, run early so the CLI can say what's
    // missing instead of exiting 0 on a command that quietly did nothing.
    if let refusal = NodAvailability.refusal(of: draft, forProjectAt: projectPath) {
      throw ParseError.nodUnavailable(refusal)
    }
    guard draft.isValid else { throw ParseError.invalidDraft }
    return draft
  }

  /// `nil` when a tier or nothing was asked for, which every daemon understands.
  private static func nodWish(_ arguments: [String], for draft: NodeDraft) -> NodWish? {
    let flags = parseFlags(arguments)
    guard draft.backend == .nod,
      flags["provider"] != nil || flags["level"] != nil
        || (flags["model"] != nil && draft.modelTier == nil)
    else { return nil }
    return NodWish(
      provider: flags["provider"], model: flags["model"], level: flags["level"],
      loopType: draft.loopType)
  }

  /// The partial edit `node update` sends — only the flags present travel, so the
  /// daemon can tell "leave alone" (absent) from "clear" (empty string / 0).
  private static func parseUpdate(_ arguments: [String]) throws -> NodeUpdate {
    try validateFlags(
      arguments,
      allowed: [
        "help", "goal", "predicate", "poll", "stall", "metric", "direction", "budget",
        "heartbeat", "check", "model", "skip-unchanged", "prompt",
      ])
    let flags = parseFlags(arguments)
    if flags["help"] != nil { throw HelpRequested() }

    var pollIntervalSeconds: Double?
    if let raw = flags["poll"] {
      guard let value = Double(raw) else {
        throw ParseError.invalidValue(argument: "--poll", value: raw)
      }
      pollIntervalSeconds = value
    }
    var stallAfterSeconds: Double?
    if let raw = flags["stall"] {
      guard let value = Double(raw) else {
        throw ParseError.invalidValue(argument: "--stall", value: raw)
      }
      stallAfterSeconds = value
    }
    var metricDirection: MetricDirection?
    if let raw = flags["direction"] {
      guard let parsed = MetricDirection(rawValue: raw) else {
        throw ParseError.invalidValue(argument: "--direction", value: raw)
      }
      metricDirection = parsed
    }
    var modelTier: ModelTier?
    if let raw = flags["model"] {
      guard let parsed = ModelTier(rawValue: raw) else {
        throw ParseError.exactModelOnUpdate(raw)
      }
      modelTier = parsed
    }

    var tokenBudget: Int?
    if let raw = flags["budget"] {
      guard let value = Int(raw) else {
        throw ParseError.invalidValue(argument: "--budget", value: raw)
      }
      tokenBudget = value
    }
    var heartbeat: Double?
    if let raw = flags["heartbeat"] {
      guard let value = Double(raw), value.isFinite else {
        throw ParseError.invalidValue(argument: "--heartbeat", value: raw)
      }
      heartbeat = value
    }

    let update = NodeUpdate(
      goalSummary: flags["goal"],
      goalPredicate: flags["predicate"],
      pollIntervalSeconds: pollIntervalSeconds,
      stallAfterSeconds: stallAfterSeconds,
      metricCommand: flags["metric"],
      metricDirection: metricDirection,
      tokenBudget: tokenBudget,
      skipsUnchangedWorkspace: try parseSkipUnchanged(flags),
      triggerPrompt: flags["prompt"],
      heartbeatIntervalSeconds: heartbeat,
      checkDescription: flags["check"],
      modelTier: modelTier)
    guard !update.isEmpty else { throw ParseError.missingArgument("an option to change") }
    return update
  }

  /// `node refine`'s three spellings: `--rollback` restores the previous playbook,
  /// `--file <path>` sends a file's contents (a playbook is a multi-line document, and
  /// joined argv words arrive as one line), and trailing words send exactly what was
  /// typed. The file is read *here*, on the caller's machine, because the daemon may be
  /// serving a remote project whose filesystem has no such path.
  private static func parseRefine(
    _ arguments: [String], projectPath: String, nodeID: UUID
  ) throws -> GraphcodeCommand {
    if arguments.first == "--rollback" {
      return .rollbackRefinement(projectPath: projectPath, nodeID: nodeID)
    }
    if arguments.first == "--file" {
      guard arguments.count >= 2 else { throw ParseError.missingArgument("file path") }
      guard let text = try? String(contentsOfFile: arguments[1], encoding: .utf8),
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        throw ParseError.invalidValue(argument: "--file", value: arguments[1])
      }
      return .refineNode(projectPath: projectPath, nodeID: nodeID, text: text)
    }
    let text = arguments.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { throw ParseError.missingArgument("playbook text") }
    return .refineNode(projectPath: projectPath, nodeID: nodeID, text: text)
  }

  /// `--skip-unchanged` — bare or `true` opts in, `false` opts back out, absent means
  /// "leave it alone" (create's caller defaults that to off).
  private static func parseSkipUnchanged(_ flags: [String: String]) throws -> Bool? {
    guard let raw = flags["skip-unchanged"] else { return nil }
    switch raw {
    case "", "true": return true
    case "false": return false
    default: throw ParseError.invalidValue(argument: "--skip-unchanged", value: raw)
    }
  }

  /// The one decision each target type needs — the same vocabulary `node create`
  /// already taught: `--goal`/`--predicate`/`--metric`/`--direction` for goal,
  /// `--prompt` for time. Turn's decision is where to pause, which create never asks
  /// (`--pause every-turn|before-writes`), defaulting to every turn like the app's form.
  private static func parsePromotion(_ arguments: [String]) throws -> SketchPromotion {
    try validateFlags(
      arguments,
      allowed: [
        "help", "type", "goal", "predicate", "metric", "direction", "pause", "prompt",
      ])
    let flags = parseFlags(arguments)
    if flags["help"] != nil { throw HelpRequested() }
    guard let rawType = flags["type"] else { throw ParseError.missingArgument("--type") }

    switch rawType {
    case "goal", "goalBased":
      guard let summary = flags["goal"] else { throw ParseError.missingArgument("--goal") }
      var metricDirection = MetricDirection.maximize
      if let raw = flags["direction"] {
        guard let parsed = MetricDirection(rawValue: raw) else {
          throw ParseError.invalidValue(argument: "--direction", value: raw)
        }
        metricDirection = parsed
      }
      return .goal(
        GoalSpec(
          summary: summary, predicate: flags["predicate"],
          metricCommand: flags["metric"], metricDirection: metricDirection))

    case "turn", "turnBased":
      switch flags["pause"] {
      case nil, "every-turn":
        return .turn(pausesBeforeWritesOnly: false)
      case "before-writes":
        return .turn(pausesBeforeWritesOnly: true)
      case .some(let raw):
        throw ParseError.invalidValue(argument: "--pause", value: raw)
      }

    case "time", "timeBased":
      guard let prompt = flags["prompt"] else { throw ParseError.missingArgument("--prompt") }
      return .timed(triggerPrompt: prompt)

    // `main` and `composite` are refused by shape, not by the daemon: demotion is
    // unrepresentable and a composite is not one decision (see `SketchPromotion`).
    default:
      throw ParseError.invalidValue(argument: "--type", value: rawType)
    }
  }

  /// `--name value` pairs. Bare positional arguments are ignored here; every caller has
  /// already consumed the positional ones it needs.
  private static func parseFlags(_ arguments: [String]) -> [String: String] {
    var flags: [String: String] = [:]
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      guard argument.hasPrefix("--") else {
        index += 1
        continue
      }
      let name = String(argument.dropFirst(2))
      if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
        flags[name] = arguments[index + 1]
        index += 2
      } else {
        flags[name] = ""
        index += 1
      }
    }
    return flags
  }

  private static func parseReapFlags(_ arguments: [String]) throws -> [String: String] {
    for argument in arguments where argument.hasPrefix("--") {
      guard argument == "--dry-run" else { throw ParseError.unknownOption(argument) }
    }
    return parseFlags(arguments)
  }

  private static func validateFlags(_ arguments: [String], allowed: Set<String>) throws {
    for argument in arguments where argument.hasPrefix("--") {
      let name = String(argument.dropFirst(2))
      guard allowed.contains(name) else { throw ParseError.unknownOption(argument) }
    }
  }

  /// Positional arguments only — never the trailing words of `node send`/`node memo`,
  /// which are joined rather than taken. That is what keeps `--help` meaning help here
  /// while staying literal text in a message somebody wants to transmit.
  private static func take(_ arguments: inout [String], name: String) throws -> String {
    if let first = arguments.first, isHelpFlag(first) { throw HelpRequested() }
    guard !arguments.isEmpty, !arguments[0].hasPrefix("--") else {
      throw ParseError.missingArgument(name)
    }
    return arguments.removeFirst()
  }

  private static func takeUUID(_ arguments: inout [String], name: String) throws -> UUID {
    let raw = try take(&arguments, name: name)
    guard let value = UUID(uuidString: raw) else {
      throw ParseError.invalidValue(argument: name, value: raw)
    }
    return value
  }
}

// MARK: - Output

extension GraphcodeCommand {
  /// A graph rendered for a terminal. Node ids are shown in full because they're what
  /// every other subcommand takes as input — a truncated id would look tidier and be
  /// useless.
  public static func render(
    _ graph: LoopGraph, mailroomReader readerID: UUID? = nil
  ) -> String {
    var lines = ["\(graph.project.name)  (\(graph.aggregateState))"]
    if graph.nodes.isEmpty {
      lines.append("  no loops yet")
      // The board can outlive every loop on it — human posts carry no authorID, so
      // "last loop deleted" does not mean "board empty". The line belongs on this
      // path too, not only on the rendered-below one.
      if let boardLine = renderMailroomStatusLine(graph, readerID: readerID) {
        lines.append("  \(boardLine)")
      }
      return lines.joined(separator: "\n")
    }
    for node in graph.nodes {
      // A finished loop's session can still sit at its prompt; the presence it reports
      // must not hide the ending, or the loop reads as one that can still be restarted.
      let state = node.isResolved ? node.state : node.displayState
      var line = "  \(node.id)  \(state)  \(node.loopType)  \(node.title)"
      if let exitCode = node.presence?.exitCode {
        line += "  ← session exited (\(exitCode))"
      } else if let reason = AttentionRollup.reason(for: node) {
        // Stalled is two different endings — a blown budget and a blown deadline — and
        // only memory told them apart. The graph records which one it was; print it.
        if let why = node.stallReason, !why.isEmpty {
          line += "  ← \(reason.displayName): \(why)"
        } else if reason == .awaitingInput, node.backend != .nod, let why = node.activity {
          line += "  ← \(reason.displayName): \(why)"
        } else {
          line += "  ← \(reason.displayName)"
        }
      }
      lines.append(line)
    }
    if !graph.edges.isEmpty {
      lines.append("  edges:")
      for edge in graph.edges {
        let arrow = edge.fired ? "──▶" : "╌╌▶"
        let fromTitle = graph.nodes[id: edge.from]?.title ?? "?"
        let toTitle = graph.nodes[id: edge.to]?.title ?? "?"
        lines.append(
          "    \(fromTitle) \(arrow) \(toTitle)  [\(edge.kind.rawValue)/\(edge.condition.rawValue)]"
            + (edge.spawnRefusal.map { "  not started: \($0)" } ?? "")
        )
      }
    }
    // The board rides last: one line, only when there is anything on it, so a
    // project that never touched the Mailroom renders as it always did.
    if let boardLine = renderMailroomStatusLine(graph, readerID: readerID) {
      lines.append("  \(boardLine)")
    }
    return lines.joined(separator: "\n")
  }

  /// The usage rollup, always stating its coverage. A bare total would read as the whole
  /// bill when it may be a fraction of one — graphcode only knows what a backend's hooks
  /// report, and a cost figure someone might act on has to say what it left out.
  public static func renderUsage(_ graph: LoopGraph) -> String {
    let coverage = graph.usageCoverage
    guard let usage = graph.usage else {
      return """
        \(graph.project.name): no usage reported (0/\(coverage.total) loops)
          Usage is reported by the backend, never estimated. Claude Code loops report it
          automatically at each turn end (graphcode's own Stop hook); a loop that has
          not finished a turn since that hook was installed has nothing to report yet.
          Other backends need a hook running
          `zmx set "$ZMX_SESSION" usage=input.<tokens>_output.<tokens>`
        """
    }
    var lines = ["\(graph.project.name): \(coverage.reporting)/\(coverage.total) loops reporting"]
    if let cost = usage.costUSD { lines.append(String(format: "  cost   $%.4f", cost)) }
    if let input = usage.inputTokens { lines.append("  input  \(input) tokens") }
    if let output = usage.outputTokens { lines.append("  output \(output) tokens") }
    for node in graph.nodes {
      guard let nodeUsage = node.usage else { continue }
      let cost = nodeUsage.costUSD.map { String(format: " $%.4f", $0) } ?? ""
      lines.append("    \(node.title)  \(nodeUsage.totalTokens ?? 0) tokens\(cost)")
    }
    return lines.joined(separator: "\n")
  }

  public static func render(_ projects: [ProjectRef]) -> String {
    guard !projects.isEmpty else { return "no projects yet" }
    return projects.map { "\($0.name)  \($0.path)" }.joined(separator: "\n")
  }

  public static func render(_ workspaces: [Workspace], current: Workspace) -> String {
    workspaces.map { "\($0.id == current.id ? "*" : " ") \($0.name)  \($0.url.path)" }
      .joined(separator: "\n")
  }

  public static func renderJSON(_ projects: [ProjectRef]) -> String {
    encodeListJSON(projects)
  }

  public static func renderJSON(_ workspaces: [Workspace], current: Workspace) -> String {
    struct Row: Encodable {
      var name: String
      var path: String
      var current: Bool
    }
    return encodeListJSON(
      workspaces.map { Row(name: $0.name, path: $0.url.path, current: $0.id == current.id) })
  }

  public static func renderJSON(_ models: NodModelAnswer) -> String {
    encodeListJSON(models.providers)
  }

  public static func render(_ models: NodModelAnswer) -> String {
    models.providers.map { provider in
      let notes = [
        provider.isDefault ? "default" : nil,
        provider.problem
          ?? provider.isSignedIn.map { $0 ? "signed in" : "not signed in" } ?? "sign-in unknown",
      ].compactMap { $0 }
      let models = provider.models.map { model in
        let levels = model.levels.map { $0.isEmpty ? "" : "  [\($0.joined(separator: " "))]" }
        return "  \(model.id)\(levels ?? "")"
      }
      let switchedOff = (provider.switchedOff ?? []).map {
        "  \($0.id)  (switched off for your account)"
      }
      return
        (["\(provider.id)  \(provider.name) (\(notes.joined(separator: ", ")))"]
        + [provider.note.map { "  \($0)" }].compactMap { $0 } + models + switchedOff).joined(
          separator: "\n")
    }.joined(separator: "\n")
  }

  /// `reason` as the daemon refused `DaemonCommand.nodModels` with.
  public static func describeModelRefusal(_ reason: String) -> String {
    reason == DaemonWireProtocol.unrecognizedCommandMessage
      ? "this graphcoded is too old to choose a provider, an exact model or a level. Update "
        + "GraphCode. Nothing was created" : reason
  }

  private static func encodeListJSON(_ rows: some Encodable) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(rows) else { return "[]" }
    return String(decoding: data, as: UTF8.self)
  }

  /// The room for a terminal, from the mailbox the daemon answered
  /// (`DaemonCommand.mailbox`). `mail list` asks for the whole room (`unread` false);
  /// `mail inbox` asks for what the reading loop's cursor has not covered. The
  /// subtraction, the search and the triage all happened in the daemon, so what
  /// arrives is exactly what prints — this only decides the words around it. A
  /// mailbox whose bodies the room cut says so (`bodiesTrimmed`), and unless the
  /// caller asked for headlines itself, the header tells the reader it is reading a
  /// triaged room and where the full text is.
  public static func renderMailroom(
    _ mailbox: Mailbox, project: ProjectRef, unread: Bool, headlines: Bool = false,
    search: String? = nil
  ) -> String {
    let posts = mailbox.posts
    guard !posts.isEmpty else {
      if let search, !search.isEmpty {
        return unread ? "no unread posts match '\(search)'" : "no posts match '\(search)'"
      }
      guard unread else {
        return "the room is empty — post one: graphcode mail post <project-path> <notice…>"
      }
      return mailbox.prunedUnread > 0
        ? "no unread posts — but \(mailbox.prunedUnread) landed since your last inbox and "
          + "were pruned before you read them; the room keeps \(Mailroom.maxNotices) notices "
          + "and \(Mailroom.maxLetters) letters, read it more often"
        : "no unread posts"
    }
    let triaged = mailbox.bodiesTrimmed && !headlines
    let label = unread ? "mailroom, unread" : "mailroom"
    var header = "\(project.name) \(label): \(posts.count) post\(posts.count == 1 ? "" : "s")"
    if triaged {
      header +=
        " — headlines only, that is a lot to read at once. "
        + "Full text: graphcode mail read \(project.path) <post-id>"
    }
    var lines = [header]
    for post in posts {
      lines.append(
        headlines || mailbox.bodiesTrimmed ? "  \(renderHeadline(post))" : "  \(render(post))")
    }
    if unread, mailbox.prunedUnread > 0 {
      // Said before the posts, in words, or the loop believes it is caught up: mail
      // that landed after its cursor and was pruned before it asked is gone for good.
      lines.append(
        "  \(mailbox.prunedUnread) post\(mailbox.prunedUnread == 1 ? "" : "s") landed since your "
          + "last inbox and \(mailbox.prunedUnread == 1 ? "was" : "were") pruned before you read "
          + "\(mailbox.prunedUnread == 1 ? "it" : "them") — the room keeps "
          + "\(Mailroom.maxNotices) notices and \(Mailroom.maxLetters) letters; read it more often")
    }
    if mailbox.remaining > 0 {
      // A page, not the whole backlog: the cursor stopped at the last post above, so
      // the same command again is the next page — said in words, or a loop would
      // take one page for the lot.
      lines.append(
        "  \(mailbox.remaining) more unread past #\(mailbox.highestDeliveredID ?? 0) — "
          + "run the same command again for the next page")
    }
    return lines.joined(separator: "\n")
  }

  /// The mailbox as one machine-readable object — the same posts `renderMailroom`
  /// would print, plus the reader's cursor so a client can compute unread itself.
  /// Dates are ISO-8601, pinned by test — the encoder's default (seconds since 2001)
  /// is a wire format only this process should ever have to know about.
  public static func renderMailroomJSON(_ mailbox: Mailbox) -> String {
    struct Board: Encodable {
      var posts: [MailroomPost]
      var lastRead: Int?
      /// Present only when the answer is a page, so the shape scripts already parse
      /// is untouched until there is something to say.
      var remaining: Int?
      var prunedUnread: Int?
    }
    let board = Board(
      posts: mailbox.posts, lastRead: mailbox.lastRead,
      remaining: mailbox.remaining > 0 ? mailbox.remaining : nil,
      prunedUnread: mailbox.prunedUnread > 0 ? mailbox.prunedUnread : nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(board) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  /// `status`'s one-line window onto the room: how many posts exist and — when the
  /// caller is a loop with a cursor here — whether any are unread for it. `nil` when
  /// the room is empty, so a project that never touched the Mailroom renders exactly
  /// as it did before this line existed. The point is cost: the briefing already sends
  /// loops to `status` before claiming or creating work, and this makes the "is there
  /// mail I should know about" check ride along for free — off the snapshot's digest,
  /// without the posts themselves ever crossing the socket.
  public static func renderMailroomStatusLine(
    _ graph: LoopGraph, readerID: UUID? = nil
  ) -> String? {
    let digest = graph.boardDigest
    guard !digest.isEmpty else { return nil }
    let plural = digest.count == 1 ? "" : "s"
    // "For you" needs a *you* this room knows: the daemon refuses the cursor advance
    // for a reader absent from the graph, so the status line claims nothing for one
    // either — a foreign or stale id gets the plain count, same as a human.
    guard let readerID, let reader = graph.nodes[id: readerID] else {
      return "mailroom: \(digest.count) post\(plural)"
    }
    let unread = digest.latestID > (reader.lastMailroomRead ?? 0)
    return "mailroom: \(digest.count) post\(plural), "
      + (unread ? "unread mail for you" : "nothing unread for you")
  }

  /// One post, one line — the same identification the daemon's wake nudge quotes, so
  /// a loop reads a note the same way everywhere it meets one.
  public static func render(_ post: MailroomPost) -> String {
    let topic = post.topic.map { " (\($0))" } ?? ""
    // `Date.formatted` has no precedent in GraphcodeKit and corelibs-foundation's
    // FormatStyle support has been uneven across the toolchains the Linux CI runs;
    // a fixed DateFormatter is the boring, portable answer.
    let stamp = MailroomPost.stampFormat.string(from: post.at)
    return "#\(post.id)\(topic) from \(post.author) at \(stamp) — \(post.body)"
  }

  /// The triage line — everything `render` says about a post's identity, with the
  /// body cut to a glance. The pair (`sync --headlines`, `mail read <id>`) is
  /// how a loop joining after forty messages spends forty lines instead of forty
  /// kilobytes, and deep-reads only the posts that turned out to matter.
  public static func renderHeadline(_ post: MailroomPost) -> String {
    // Bodies are single-line at the daemon (memos flatten), but this renders a
    // *rendered line*, and the one-triage-line promise survives anything.
    let full = render(post).replacingOccurrences(of: "\n", with: " ")
    let budget = 80
    guard full.count > budget else { return full }
    return String(full.prefix(budget)) + "…"
  }

  /// What to print in place of the usual line when a message or post waits for a machine
  /// that cannot be reached, or `nil` when it does not wait.
  public static func renderWaiting(_ graph: LoopGraph) -> String? {
    graph.waitsForHost.map {
      "saved — waiting for \($0), it goes out when that machine can be reached"
    }
  }

  /// `mail post`'s answer — the sequence number is what the author's own log and
  /// any replier's `node send` can refer to the note by. Read off the digest of the
  /// graph the post came back on; `topic` is the one the caller typed, spelled the way
  /// the daemon keeps it (trimmed, lower-cased, absent when blank).
  public static func renderPosted(_ graph: LoopGraph, topic: String? = nil) -> String {
    let latest = graph.boardDigest.latestID
    guard latest > 0 else { return "posted" }
    let spelled = topic?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let suffix = spelled.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
    return "posted #\(latest)\(suffix)"
  }

  /// The timeout the CLI prints: which phase it was in, for how long, and the two
  /// numbers that find this run in `graphcoded.log` — its pid (the daemon logs each
  /// connection's `peer=`) and how many frames it had sent (the daemon's `seq=`).
  public static func renderTimeout(
    phase: String, elapsed: TimeInterval, pid: Int32, framesSent: Int
  ) -> String {
    let seconds = String(format: "%.1f", elapsed)
    return """
      timed out after \(seconds)s \(phase) (pid \(pid), \(framesSent) frame\(framesSent == 1 ? "" : "s") \
      sent). The command may still have been applied — check with `graphcode status`. \
      graphcoded.log lines with peer=\(pid) are this run's; seq=\(framesSent) is the frame it \
      was waiting on.
      """
  }

  public static func describe(_ error: ParseError) -> String {
    switch error {
    case .unknownCommand(let name): return "unknown command: \(name)"
    case .unknownOption(let name): return "unknown option: \(name)"
    case .missingArgument(let name): return "missing \(name)"
    case .invalidValue(let argument, let value): return "invalid value for \(argument): \(value)"
    case .invalidDraft:
      return "incomplete loop: a turn-based node needs --check, a goal-based one --goal, "
        + "a time-based one --prompt, and the backend must be able to host that type"
    case .nodUnavailable(let refusal):
      return "refused: \(refusal.sentence)"
    case .onlyForNod(let option):
      return "\(option) is only for loops with GraphCode Nod: add --backend nod"
    case .exactModelOnUpdate(let value):
      return "invalid value for --model: \(value). An update takes fast, standard or capable; "
        + "the exact model of a Nod chat is changed in the chat's own model menu"
    }
  }

  /// The one sentence both create and update print: what the flag actually skips, and
  /// the one-notice-per-frozen-tree bound that keeps an idle loop from being stranded
  /// or woken into an agent turn every poll.
  static let skipUnchangedAdvice =
    "warning: --skip-unchanged spares the predicate only while the session is busy; "
    + "an idle session on an unchanged tree gets one more predicate run and one more "
    + "failure notice, then polls stay quiet until the tree changes — the loop is the "
    + "only writer of its own tree"

  /// Advice printed at `node create` time for the flag combination a first-time user
  /// reached for and got stranded by (issue #217 item 13): `--skip-unchanged` on a goal
  /// loop with a predicate. The flag's name invites reading it as "the daemon handles
  /// idle polls", when what it does is skip re-runs while the session is busy — the
  /// loop itself is the only writer of the tree the skip was watching. The poller now
  /// wakes an idle loop on an unchanged tree, so this is advisory rather than a
  /// refusal, but the contract is worth saying out loud where the flag is typed.
  public static func createWarnings(for draft: NodeDraft) -> [String] {
    guard draft.loopType == .goalBased, let goal = draft.goal,
      goal.skipsUnchangedWorkspace, goal.effectivePredicate != nil
    else { return [] }
    return [skipUnchangedAdvice]
  }

  /// The same advice for `node update --skip-unchanged true`, judged against the node
  /// as the update will leave it — the flag only matters on a goal loop whose predicate
  /// survives the update. Best-effort by design: a node the client cannot see at the
  /// top level (a sub-graph child — issue #217 item 15) warns nobody rather than
  /// warning wrongly.
  public static func updateWarnings(
    for update: NodeUpdate, currentNode: LoopNode?
  ) -> [String] {
    guard update.skipsUnchangedWorkspace == true, let node = currentNode,
      node.loopType == .goalBased
    else { return [] }
    let predicateAfter: String?
    if let raw = update.goalPredicate {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      predicateAfter = trimmed.isEmpty ? nil : trimmed
    } else {
      predicateAfter = node.goal?.effectivePredicate
    }
    guard predicateAfter != nil else { return [] }
    return [skipUnchangedAdvice]
  }
}

/// The export/import verbs' parsing, split from the enum body the way `render` would
/// be next: `parseVerb` was over its length budget and the type over its own the day
/// these verbs landed, and each new verb after this should follow suit rather than
/// growing either.
extension GraphcodeCommand {
  fileprivate static func parseNodeExport(
    _ arguments: inout [String], projectPath: String
  ) throws -> GraphcodeCommand {
    let raw = try take(&arguments, name: "node-id")
    guard let nodeID = UUID(uuidString: raw) else {
      throw ParseError.invalidValue(argument: "node-id", value: raw)
    }
    try validateFlags(arguments, allowed: ["help", "output", "no-children", "children"])
    let flags = parseFlags(arguments)
    if flags["help"] != nil { throw HelpRequested() }
    let output = flags["output"] ?? "\(nodeID.uuidString).zip"
    // Children ride along by default — an exported coordinator without the loops it
    // fanned out isn't the workflow the human meant to share. `--children` is still
    // accepted as a no-op from when it was opt-in.
    let includeChildren = flags["no-children"] == nil
    return .exportNode(
      projectPath: projectPath, nodeID: nodeID, output: output, includeChildren: includeChildren)
  }

  fileprivate static func parseNodeImport(
    _ arguments: inout [String], projectPath: String
  ) throws -> GraphcodeCommand {
    let zipPath = try take(&arguments, name: "zip-file")
    try validateFlags(arguments, allowed: ["help", "as-child-of"])
    let flags = parseFlags(arguments)
    if flags["help"] != nil { throw HelpRequested() }
    var asChildOf: UUID?
    if let raw = flags["as-child-of"] {
      guard let id = UUID(uuidString: raw) else {
        throw ParseError.invalidValue(argument: "--as-child-of", value: raw)
      }
      asChildOf = id
    }
    return .importNodes(projectPath: projectPath, fromZip: zipPath, asChildOf: asChildOf)
  }

  /// The `mailroom` verbs' parsing, split from `parseVerb` the way export/import
  /// were. The note is joined argv words — the `node send`/`node memo` bargain, so
  /// `graphcode mail post <path> --topic claims issue #12 is mine` needs no
  /// quoting gymnastics — with `--topic <t>` riding along in either position.
  fileprivate static func parseMailroom(
    _ arguments: inout [String]
  ) throws -> GraphcodeCommand {
    let verb = try take(&arguments, name: "mailroom subcommand")
    let path = try take(&arguments, name: "project-path")
    if arguments.contains(where: isHelpFlag) { throw HelpRequested() }
    switch verb {
    case "post":
      try validateFlags(arguments, allowed: ["topic"])
      let flags = parseFlags(arguments)
      // Strip the flag pair; a trailing `--topic` with no value goes too — it was
      // meant as the flag, never as the note's text, and dropping it lets the empty
      // note error say the real thing instead of echoing the flag back.
      var words = arguments
      if let index = words.firstIndex(of: "--topic") {
        words.removeSubrange(index...min(index + 1, words.count - 1))
      }
      let text = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
      guard !text.isEmpty else { throw ParseError.missingArgument("note") }
      return .mailroomPost(projectPath: path, topic: flags["topic"], text: text)

    // `sync` is the pre-rename spelling, kept for the same reason the verb itself is.
    case "inbox", "sync":
      try validateFlags(arguments, allowed: ["headlines", "mark", "json", "full"])
      let flags = parseFlags(arguments)
      return .mailroomInbox(
        projectPath: path, headlines: flags["headlines"] != nil, mark: flags["mark"] != nil,
        json: flags["json"] != nil, full: flags["full"] != nil)

    case "read":
      try validateFlags(arguments, allowed: [])
      let raw = try take(&arguments, name: "post-id")
      // One-based by construction — the daemon's ids start at 1 — so "-7" is a typo,
      // never a post, and says so here rather than at the runtime lookup.
      guard let postID = Int(raw), postID >= 1 else {
        throw ParseError.invalidValue(argument: "post-id", value: raw)
      }
      return .mailroomRead(projectPath: path, postID: postID)

    case "list":
      try validateFlags(arguments, allowed: ["search", "json"])
      let flags = parseFlags(arguments)
      return .mailroomList(
        projectPath: path, search: flags["search"], json: flags["json"] != nil)

    case "watch":
      try validateFlags(arguments, allowed: ["topic", "off"])
      let flags = parseFlags(arguments)
      return .mailroomWatch(projectPath: path, on: flags["off"] == nil, topic: flags["topic"])

    default:
      throw ParseError.unknownCommand("mailroom \(verb)")
    }
  }
}
