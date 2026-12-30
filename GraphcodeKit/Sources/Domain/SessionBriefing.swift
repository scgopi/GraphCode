import Foundation

/// What a session is told about the graph it's running inside.
///
/// Until this existed, a loop's session was an ordinary agent in a folder with no idea it
/// was a node in anything — so "fan this out into one loop per issue" was impossible to
/// ask for, however the prompt was worded. The `graphcode` CLI could always create nodes;
/// nothing ever told the agent that.
///
/// **The briefing goes in a file, and only its path is passed on the command line.** The
/// first cut passed the prose itself as an argument, and it did not survive contact with
/// a terminal: `zmx` starts a session by *typing* the launch command into a shell, and a
/// tty in canonical mode drops everything past `MAX_CANON` — 1024 bytes on macOS
/// (`sys/syslimits.h`). A briefing of a thousand-odd characters pushed the line past that
/// limit, the tail was silently discarded mid-quote, and the shell sat forever at a `>`
/// continuation prompt waiting for a closing `'` that had been eaten. A path is ~60 bytes
/// and cannot do that.
///
/// It also means the text is free to be as long and as readable as it needs to be: a file
/// has no line-length limit and no quoting hazard.
public enum SessionBriefing {
  /// Where a drag-to-Applications install puts the CLI. Named explicitly because the
  /// daemon's launchd `PATH` is not a human's: a session that inherits it may not find
  /// `graphcode` by name, and "command not found" would read to the agent as "this
  /// machine has no graphcode" rather than "try the absolute path".
  public static let installedCLIPath = "~/.graphcode/bin/graphcode"

  /// Written briefings live here, one directory per project.
  public static var directory: URL {
    SupportDirectory.url.appendingPathComponent("briefings", isDirectory: true)
  }

  /// A project's own briefing directory. A directory rather than a bare file because
  /// Copilot discovers instructions by *searching a directory*, so the briefing has to sit
  /// inside one that contains nothing else.
  public static func directory(forProjectPath projectPath: String) -> URL {
    directory.appendingPathComponent(slug(for: projectPath), isDirectory: true)
  }

  /// The file Claude Code is handed by path and the other backends are pointed at.
  public static let fileName = "AGENTS.md"

  /// The variable Copilot CLI reads for extra instruction directories, and the copy of the
  /// briefing it finds there.
  ///
  /// **Copilot searches those directories for `*.instructions.md` files, not `AGENTS.md`.**
  /// The first cut pointed the variable at a directory holding only `AGENTS.md`, nothing
  /// loaded, and Copilot loops silently never fanned out (issue #2). The measurement that
  /// followed was real — Copilot's own session logs from 2026-07-28 show CLI 1.0.75 and a
  /// working-directory control that fired — but it tried only `AGENTS.md` and
  /// `.github/copilot-instructions.md`, the two names Copilot looks for in a *repository*,
  /// and concluded the variable was ignored. `copilot help environment` says only "custom
  /// instructions files", which is how both readings survived. Re-measured on 2026-09-15
  /// against 1.0.75, 1.0.82, 1.0.83 and 1.0.84-1/-3/-5/-8: an `*.instructions.md` anywhere
  /// under a listed directory lands in the system message on every one of them, with or
  /// without `applyTo` front matter, while those two names never load from there.
  ///
  /// Resuming rebuilds the system message from the resuming process's environment, so a
  /// resumed Copilot session needs the variable as much as a fresh one does.
  public static let copilotInstructionsDirectoryVariable = "COPILOT_CUSTOM_INSTRUCTIONS_DIRS"
  public static let copilotInstructionsFile = "instructions/graphcode.instructions.md"

  /// Points Copilot at the directory holding `briefingPath`, *after* any directories the
  /// user's own shell already listed — the variable is comma-separated and theirs first.
  /// Expanded by the session's login shell, the only place that knows the user's value
  /// and, for a remote `~/` path, the host's home directory.
  public static func copilotInstructionsEnvironment(briefingPath: String) -> [String: String] {
    let variable = copilotInstructionsDirectoryVariable
    var directory = (briefingPath as NSString).deletingLastPathComponent
    if directory.hasPrefix("~/") { directory = "$HOME/" + directory.dropFirst(2) }
    return [variable: "${\(variable):+$\(variable),}\(directory)"]
  }

  /// The briefing for a node in `projectPath`'s graph, or `nil` when there's no path to
  /// tell it about — every command the briefing describes takes one, so a briefing
  /// without it would describe commands the session can't run.
  public static func text(
    projectPath: String?, settings: GraphcodeSettings = GraphcodeSettingsStore.load()
  ) -> String? {
    guard let projectPath, !projectPath.isEmpty else { return nil }
    // The daemon-heartbeat experiment flips the *default* for time-based loops, and
    // the briefing has to teach whichever model is current — an agent following
    // yesterday's cadence-in-prompt guidance under today's default would make loops
    // the human just said they no longer want by default.
    let timeBullet =
      settings.daemonHeartbeatEnabled
      ? """
      - `--type time --heartbeat <seconds> --prompt <the bare task>` — for work that never
        finishes because it repeats: watching, polling, monitoring, anything phrased as
        "every hour", "keep checking", "each morning". Also starts immediately.
        **The daemon drives it**: a heartbeat is typed into the session each interval, and
        the prompt is the bare task — no `/loop`, no cron, no self-scheduling. Only when
        the loop must own its own cadence (self-pacing, a complex schedule), use a backend
        with in-session recurrence and omit `--heartbeat`.
        Do not reach for this for one-off work: "check the build" is a goal, "check the
        build every hour" is time-based.
      """
      : """
      - `--type time --prompt <prompt carrying its own cadence>` — for work that never
        finishes because it repeats: watching, polling, monitoring, anything phrased as
        "every hour", "keep checking", "each morning". Also starts immediately.
        **The cadence goes inside the prompt**, as a directive the session runs on itself
        (`/loop 1h Check for new reports`, `/schedule …`). Codex, OpenCode, pi and
        Antigravity cannot own that schedule: for them, use `--heartbeat <seconds>` with a
        bare task, or a leading `/loop` or `/every` with a simple `s`, `m`, `h`, or `d`
        interval that graphcode can convert into daemon recurrence.
        Do not reach for this for one-off work: "check the build" is a goal, "check the
        build every hour" is time-based.
      """
    // The Mailroom's section exists only while the beta ramp has the feature on: a
    // briefing that taught verbs the daemon would refuse would send every loop
    // through a refusal once per idea. It interpolates inline after the "one-off."
    // sentence (the value leading with blank lines) so that off — an empty value —
    // leaves the briefing byte-for-byte what it was before this section existed.
    let mailroomSection =
      settings.mailroomEnabled
      ? """


      ## The Mailroom — the graph's mail, and notices for whoever comes next

      `node send` reaches one peer you already know. The Mailroom is the shared
      counterpart: an unaddressed board any loop can post to and any loop can read,
      with no wiring and no ids — post for *whoever comes next*, including loops that
      do not exist yet. Check it at the start of a pass; post the moment you learn
      something a peer or successor should not have to rediscover:

      ```sh
      graphcode mail inbox \(projectPath)     # read what you have not seen, mark it read
      graphcode mail read \(projectPath) <post-id>     # one post in full
      graphcode mail post \(projectPath) [--topic <t>] <notice…>   # leave something behind
      graphcode mail list \(projectPath)     # read-only peek, cursor untouched
      graphcode mail watch \(projectPath) [--topic <t>]   # ring me when new mail lands
      ```

      Post decisions made, dead ends hit, claims staked ("I'm taking issue #12") —
      a notice for a peer, not a transcript.
      Keep Mailroom posts within 1,024 UTF-8 bytes; summarize longer text and link to details.
      Check your inbox before you rely on
      nobody having got there first, and watch a topic when you want the room to
      come to you. A big backlog prints as one line per post and says so;
      `read <post-id>` then spends context only on the ones that turned out to matter.

      The room also keeps the letters: every direct message, message-edge delivery,
      and handoff (topics `direct` and `handoff`) is copied here automatically, so a
      loop that joins mid-flight can read what was already said. A letter is the
      room's copy, not the delivery — it never rings a watcher, so watching only
      those topics stays silent, and letters prune on their own budget so graph
      chatter can never crowd out a notice. Your posts outlive you: they stay after
      you resolve, and after your loop is deleted — only the byline goes.
      """
      : ""
    return """
      # You are a loop in a graphcode graph

      This session is one node in a graph of agentic coding sessions for the project at
      \(projectPath). A human can open, steer, and stop you from graphcode's sidebar.

      ## Fanning work out into more loops

      If the work you have been given genuinely splits into independent pieces that should
      each run as their own session — one per GitHub issue, one per failing test, one per
      package to migrate — create a loop for each instead of working through them yourself
      in sequence:

      ```sh
      graphcode node create \(projectPath) --title <OneWordName> --type goal --goal <what done looks like>
      ```

      A **node is a loop** — the cards on graphcode's canvas are loops, and the CLI calls
      them nodes. A request to create a "child node", "child loop", "sub-loop", "subagent
      loop", or a "node" of any kind is a request for this command, whatever the word.
      Run from inside your session, the CLI already attributes the new loop to you as its
      creator, so making a child needs nothing beyond the create itself.

      A child runs on the same coding agent you do. To put one on a different agent, add
      `--backend claudeCode | copilotCLI | codex | openCode | pi | antigravity | nod`. With `nod`
      you can add `--provider` and an exact `--model` from `graphcode models`.

      ## Choosing the loop type

      Choose by **what decides the loop is finished**. This matters more than it looks:
      two of the three types start running the moment you create them, and one does not.

      - `--type goal --goal <what done looks like>` — **the default, and what you almost
        always want.** The loop starts immediately and resolves when its goal is met. Add
        `--predicate <shell command>` only when a command can actually decide it (exit 0
        means met, e.g. a test run); without one, it resolves when its backend records the
        goal as met or when it runs `graphcode node done`. **If you are a goal loop, run
        `graphcode node done <project-path> <your-node-id> <result>` once your goal is met**
        — never while you are still waiting on mail, CI, or loops you created.
      \(timeBullet.trimmingCharacters(in: .whitespacesAndNewlines))
      - `--type turn --check <what a human verifies>` — for work a **human** must review
        each turn before it continues. **A turn-based loop does not start on its own**:
        nothing runs until a person opens its terminal. Create one only when a human really
        is the thing standing between turns; otherwise you will have made a loop that sits
        in the sidebar doing nothing.
      - `--type main --prompt <first task>` — a chat that starts on its task at once and stays
        open for the person. Without `--prompt` it waits until somebody opens it.

      Worked examples, since the wording of the request is the whole signal:

      | What you were asked | Type | Why |
      |---|---|---|
      | "spin up five loops and have each say hello" | `goal` ×5 | Nobody needs to approve a greeting, and it ends when it has been said. Turn-based ones would never even run. |
      | "fix each of these five issues" | `goal` ×5, `--predicate` if a test proves it | The work decides when it is done. |
      | "fix these five, I want to review each fix" | `turn` ×5 | You have been told a human stands between turns. |
      | "watch for new issues every hour and triage them" | `time` ×1 | It recurs. One watcher that fans out beats five identical watchers. |

      `graphcode status \(projectPath)` lists the loops that already exist. Check it before
      creating any, so you extend the graph rather than duplicating it.

      ## Talking to another loop

      ```sh
      graphcode node send \(projectPath) <node-id> <message…>
      ```

      Types your message directly into that loop's live session, attributed to you —
      use it when a peer should know something *now*, mid-run: "the API changed under
      you", "stop, I already fixed that file". `graphcode status \(projectPath)` shows
      every loop's id. A finished loop whose session was closed is woken to hear it; any
      other target that isn't live gets the message staged into its memory instead — it
      reads it at its next wake, and the command tells you which happened. Add `--follow-up` (first word after the id) when the message can wait:
      the target is not interrupted mid-turn — it hears it when it next goes idle,
      from its memory otherwise. If you were created by another loop, your memory log's first entry is
      the exact command for reporting results back to it. For recurring communication,
      an edge is still the right tool: a `message` edge fires automatically when you
      finish, a `handoff` sequences the other loop after you. This command is the
      one-off.\(mailroomSection)

      ## Remembering across passes

      Loops that run in cycles get relaunched, and a relaunched session starts fresh.
      Each loop has a memory log for exactly this; when yours has one, your opening
      prompt points at it — read it before working. Record anything a future pass must
      know the moment you learn it:

      ```sh
      graphcode node memo \(projectPath) <your-node-id> <note>
      ```

      Record decisions, dead ends, and constraints ("approach X fails because Y") — not
      a transcript, and nothing the code or git history already says. Your node id is
      the suffix of `$ZMX_SESSION` after `graphcode-`.

      Memos record what happened; your **playbook** records how to do this job. It rides
      into every wake ahead of the history, so when a pass teaches you a better method —
      an order of operations, a check worth running first, a tool that works here —
      rewrite it (whole document, small evidence-backed changes):

      ```sh
      graphcode node refine \(projectPath) <your-node-id> <playbook text>
      ```

      `--file <path>` sends a multi-line document; `--rollback` restores the previous
      version (the old one is always snapshotted). Refine your method freely — your
      goal, predicate, and budget stay out of reach regardless.

      ## Project skills

      Your playbook is yours; a **skill** is for every loop in this project. Check the
      project's skill library before working something out from scratch (Claude Code
      loads `.claude/skills/` automatically). When your work produces a method another
      loop could reuse — a build recipe, a verification sequence, a workaround with a
      why — distill it into a skill in your backend's native format: for Claude Code,
      `.claude/skills/<name>/SKILL.md`, a short markdown recipe with a one-line
      description. When a goal loop resolves with its session still live, graphcode
      asks it this once; one-off work should not become a skill.

      ## The rest of the CLI

      Rarer verbs, one line each — like everything above, they take the project path:

      - `graphcode node stop \(projectPath) <node-id>` pauses a loop reversibly.
        `node delete` also erases its edges, session, and memory — irreversible, so
        reach for stop unless deletion is exactly what was asked for.
      - `graphcode node update \(projectPath) <node-id> --goal|--prompt|--check|--model …`
        edits a loop in place; a loop may not change its own `--predicate` or
        `--budget`. For a composite loop, `node pilot` dry-runs it and `node arm` arms
        it afterwards.
      - `graphcode edge create \(projectPath) <from-id> <to-id> --kind handoff|message|spawn`
        wires loops: `handoff` sequences the target after you finish, `message` sends it
        your result, `spawn` has your finish create it.
      - `graphcode node export \(projectPath) <node-id> --output <file.zip>` packages a
        loop and its descendants for sharing, and `graphcode node import \(projectPath)
        <file.zip> [--as-child-of <node-id>]` splices a bundle in with fresh identities.
      - `graphcode projects` lists every project, `graphcode usage \(projectPath)` totals
        a graph's token spend, and the reserved path `graphcode://global` addresses the
        app-wide global graph wherever a project path is accepted.

      If `graphcode` is not on your `PATH`, it is at `\(installedCLIPath)`.

      Give each loop a title that says what it is for and a goal that says what done looks
      like — they are what a human sees in the sidebar. A title is one word: two concepts
      join in CamelCase, `--title BoardVisibility`, never `--title "Board Visibility"`.

      ## When not to

      Do not create loops for ordinary subtasks you can simply carry out, for steps that
      must happen in order, or to parallelise something small. A graph full of loops nobody
      asked for is worse than one loop that did the work.

      Never create a loop whose job is to create more loops.
      """
  }

  /// How a backend with no system-prompt channel is told about the briefing — Codex,
  /// OpenCode, pi and Antigravity: a one-line preamble on the prompt. Copilot has a channel
  /// (`copilotInstructionsDirectoryVariable`) and no longer takes one.
  ///
  /// Deliberately ASCII-only, with plain words on both sides of the path. This string
  /// travels through more layers than any other prose graphcode emits — argv, zmx's
  /// typed command line, a canonical-mode tty, sometimes ssh — and an em dash sitting
  /// right after the path came out the far end as `AGENTS. it explains`, the `.md`
  /// eaten with the dash, on a machine where every ASCII character survived. The agent
  /// then tried to read a file that doesn't exist.
  public static func pointer(toBriefingAt path: String) -> String {
    "Before anything else, read the briefing file at \(path) and follow it. It explains "
      + "the graph you are running inside and how to create additional loops when the "
      + "work calls for it."
  }

  /// Writes the briefing for `projectPath` and returns where it landed, or `nil` if there
  /// is nothing to write or writing failed.
  ///
  /// Rewritten on every launch rather than cached: it costs one small write per session
  /// start, and it means a briefing never goes stale against a graphcode that has been
  /// upgraded underneath it.
  public static func write(projectPath: String?) -> URL? {
    guard let projectPath, let text = text(projectPath: projectPath) else { return nil }
    let directory = directory(forProjectPath: projectPath)
    let url = directory.appendingPathComponent(fileName)
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true)
      try text.write(to: url, atomically: true, encoding: .utf8)
      let instructions = directory.appendingPathComponent(copilotInstructionsFile)
      try FileManager.default.createDirectory(
        at: instructions.deletingLastPathComponent(), withIntermediateDirectories: true)
      try text.write(to: instructions, atomically: true, encoding: .utf8)
      return url
    } catch {
      // A session with no briefing is the pre-briefing behaviour, which works. Failing the
      // launch over this would trade a missing capability for a missing loop.
      return nil
    }
  }

  /// A project path flattened into one filename-safe component. Not a hash: the point of
  /// keeping it readable is that someone looking in `~/.graphcode/briefings` can tell
  /// which project a file belongs to.
  static func slug(for projectPath: String) -> String {
    let flattened = projectPath.map { character -> Character in
      character.isLetter || character.isNumber || character == "-" ? character : "-"
    }
    return String(flattened).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
  }

  /// Whether a string is safe to pass through `zmx`'s type-it-into-a-shell launch — see
  /// this type's doc comment for both hazards.
  public static func isSafeToType(_ text: String) -> Bool {
    !text.contains("\n") && !text.contains("\r") && text.utf8.count <= safeArgumentBudget
  }

  /// How much of `MAX_CANON`'s 1024 bytes any one argument may claim. The rest is for the
  /// shell wrapper, the session name, the model flag, and the human's own prompt.
  public static let safeArgumentBudget = 256
}
