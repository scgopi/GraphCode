/// How to actually invoke a backend's CLI — the argv graphcode builds for a node's
/// session, in the one place both callers can reach.
///
/// There are exactly two: `ZmxSessionLauncher`, which starts a detached session from the
/// daemon, and `GhosttyTerminalView`, which attaches the app's terminal to one. Before
/// this they each hardcoded `claude`, which meant a node whose backend said Copilot
/// opened a Claude Code session — the picker and the process disagreeing, silently. A
/// single source of truth is the fix.
import Foundation

extension CLISessionBackendKind {
  /// The binary a human would type. `nil` for a backend graphcode can't launch, which is
  /// also why `canHost` refuses everything for it.
  public var executableName: String? {
    switch self {
    case .claudeCode: return "claude"
    case .copilotCLI: return "copilot"
    case .codex: return "codex"
    case .openCode: return "opencode"
    case .pi: return "pi"
    case .antigravity: return "agy"
    // Never looked up on PATH: the launchers resolve it from the app bundle
    // (`NodRuntimeLocator`), and `isSpiked` keeps loop types off it until it is there.
    case .nod: return "graphcode-nod"
    }
  }

  public var supportsVersionPreference: Bool { self == .copilotCLI }

  public func versionArguments(_ settings: GraphcodeSettings) -> [String] {
    guard supportsVersionPreference, let version = settings.normalizedCopilotPreferredVersion else {
      return []
    }
    return ["--prefer-version", version]
  }

  /// Codex's "Update available" menu opens before the conversation loads, so an unattended
  /// loop waits at it for good, and Enter there runs the upgrade.
  public var startupArguments: [String] {
    self == .codex ? ["-c", "check_for_update_on_startup=false"] : []
  }

  /// The model each tier maps to for this backend.
  ///
  /// Deliberately per-backend rather than one shared alias list: Claude Code takes short
  /// aliases that keep resolving to the current model in a class, whereas Copilot's
  /// `--model` takes explicit versioned ids from a fixed set (read off `copilot help
  /// config` at 1.0.84). Pointing the same string at both would silently fail on one of
  /// them.
  ///
  /// `.standard` returns nil everywhere — passing no flag lets the backend's own default
  /// apply, which is different from asserting what we think it is. Copilot's `.capable`
  /// is nil too: its list turns over fast enough that the pinned id (`claude-opus-4.6`)
  /// had already gone by 1.0.84, and a capable loop that fails to launch is worse than
  /// one on Copilot's own default.
  public func modelArguments(for tier: ModelTier) -> [String] {
    switch self {
    case .claudeCode:
      return tier.modelAlias.map { ["--model", $0] } ?? []
    case .copilotCLI:
      switch tier {
      case .fast: return ["--model", "gpt-5.6-luna"]
      case .standard, .capable: return []
      }
    case .codex:
      // `-m` is real, but the valid model ids are not visible from `codex --help` and a
      // wrong one fails at launch. Passing nothing lets Codex's own default apply, which
      // is honest, where a guessed id would be a confident break.
      return []
    case .openCode:
      // `-m` takes `provider/model`, and which providers a user has connected is theirs
      // to know (`opencode auth list`), not something a tier can name. Passing nothing
      // lets whatever `opencode` is configured to use apply.
      return []
    case .pi:
      // `--model` takes `provider/id`, and which providers are logged in is the user's
      // (`pi --list-models`), so nothing is passed and pi's own default applies.
      return []
    case .antigravity:
      // `--model` takes a display name from `agy models`, which depends on the account's
      // plan, so nothing is passed and the account's own default applies.
      return []
    case .nod:
      // Nod picks a model per loop type from its own settings, not from a tier.
      return []
    }
  }

  /// Everything after the executable, for a session that should open running `prompt`
  /// (or bare, when there isn't one), optionally carrying a `briefing` about the graph it
  /// belongs to (`SessionBriefing`).
  ///
  /// The shapes genuinely differ: `claude` takes its opening prompt as a positional
  /// argument, while `copilot` takes it as the value of `--interactive`. Note this is
  /// `--interactive`, not `-p/--prompt` — the latter exits when the work finishes, and a
  /// loop nobody can attach to and steer is the model graphcode deliberately moved away
  /// from.
  ///
  /// The briefing is delivered differently for the same reason, and the difference is not
  /// cosmetic. `claude` takes `--append-system-prompt-file <path>`, which adds the file's
  /// contents to its system prompt and leaves the human's prompt as the only thing in the
  /// conversation. `copilot` has no equivalent — its custom instructions come from
  /// instruction files it discovers on disk, which graphcode has no business writing into
  /// someone's repository — so it is pointed at a copy in graphcode's own directory through
  /// its environment instead (`briefingEnvironment`), which lands in its system prompt
  /// just as Claude's flag does.
  ///
  /// Neither carries the prose on the command line. See `SessionBriefing` for why that is
  /// load-bearing rather than tidy: the launch command is typed into a terminal, and a
  /// briefing-sized argument overruns the tty's canonical input buffer.
  /// `briefingPath` is a path *string*, not a URL, because it may name a file on a
  /// different machine: a remote session's briefing lands at a `~/`-relative path the
  /// remote shell expands, which no local `URL` can represent honestly.
  public func launchArguments(
    prompt: String?, tier: ModelTier, briefingPath: String? = nil,
    settings: GraphcodeSettings = GraphcodeSettings(), workspacePaths: [String] = [],
    hooksFile: URL? = nil, sessionName: String? = nil, zmxPath: String? = nil,
    sessionsDirectory: String? = nil, displayName: String? = nil, resuming: Bool = false,
    trustedFolders: [String] = []
  ) -> [String] {
    let model =
      versionArguments(settings) + startupArguments + modelArguments(for: tier)
      + permissionArguments(settings)
      + presenceArguments(
        hooksFile: hooksFile, sessionName: sessionName, zmxPath: zmxPath,
        sessionsDirectory: sessionsDirectory, displayName: displayName)
      + nameArguments(displayName: displayName, resuming: resuming)
    guard let prompt, !prompt.isEmpty else {
      // A resumed session is a fresh process: grants it was launched with don't carry over.
      return model + resumeGrants(settings, workspacePaths)
        + trustArguments(settings, folders: trustedFolders)
    }
    let briefingDirectory = (briefingPath as NSString?)?.deletingLastPathComponent
    switch self {
    case .claudeCode:
      let system = briefingPath.map { ["--append-system-prompt-file", $0] } ?? []
      return model + system + [prompt]
    case .copilotCLI:
      // Copilot gates tools, paths and URLs separately, so `--allow-all-tools` alone
      // leaves a session unable to touch anything outside its working directory — its
      // own project when it opened in a worktree, and the briefing either way. Both
      // failures read as the agent ignoring instructions (issues #2 and #4), which is
      // why the directories are granted explicitly rather than trusted to the tool flag.
      let access = settings.copilotPermissions.readableDirectories(
        workspacePaths + [briefingDirectory].compactMap { $0 })
      // `/loop` — an alias of `/every` — is behind Copilot's experimental flag, so
      // without this the directive a time-based node opens with is not a command at all
      // and the session reads it as prose: no schedule, one pass, then idle. Passed only
      // for a prompt that actually is one, so an ordinary Copilot session keeps the
      // CLI's own defaults.
      let experimental = SessionPrompt.mentionsRecurrence(prompt) ? ["--experimental"] : []
      return model + access + experimental + ["--interactive", prompt]
    case .codex:
      // Same shape as Claude Code — an interactive TUI taking its prompt positionally —
      // so the briefing rides the same way Copilot's does: `--add-dir` for access, a
      // preamble to point at it. Codex has no `--append-system-prompt` equivalent.
      let access = settings.codexApprovals.writableDirectories(workspacePaths)
      guard let briefingPath, let briefingDirectory else { return model + access + [prompt] }
      return model + access + ["--add-dir", briefingDirectory]
        + [
          SessionPrompt.composed(
            preamble: SessionBriefing.pointer(toBriefingAt: briefingPath), prompt: prompt)
        ]
    case .openCode:
      // The prompt is the value of `--prompt`, the briefing a pointer inside it. No
      // directory grant: OpenCode's `read` permission defaults to allow, and `--auto`
      // approves everything not explicitly denied, so the briefing is readable as is.
      guard let briefingPath else { return model + ["--prompt", prompt] }
      return model
        + [
          "--prompt",
          SessionPrompt.composed(
            preamble: SessionBriefing.pointer(toBriefingAt: briefingPath), prompt: prompt),
        ]
    case .pi:
      // Positional, like Claude Code's. The briefing rides as a pointer inside the prompt:
      // pi's `read` has no path gate, so it needs no directory grant either.
      guard let briefingPath else { return model + [Self.piMessage(prompt)] }
      return model
        + [
          Self.piMessage(
            SessionPrompt.composed(
              preamble: SessionBriefing.pointer(toBriefingAt: briefingPath), prompt: prompt))
        ]
    case .antigravity:
      // `--prompt-interactive` opens the TUI already running the prompt. The briefing
      // rides as a pointer with no folder grant: auto mode and skip-permissions both read
      // outside the workspace without asking, and the grant's bytes cost the briefing
      // itself on a deep project path.
      let trust = trustArguments(settings, folders: trustedFolders)
      guard let briefingPath else {
        return model + trust + ["--prompt-interactive", prompt]
      }
      return model + trust
        + [
          "--prompt-interactive",
          SessionPrompt.composed(
            preamble: SessionBriefing.pointer(toBriefingAt: briefingPath), prompt: prompt),
        ]
    case .nod:
      // The briefing by path, like Claude Code's: the runtime reads it into its system
      // prompt, so the prompt stays the human's own words.
      return model + (briefingPath.map { ["--briefing", $0] } ?? []) + ["--prompt", prompt]
    }
  }

  /// What a Nod session is launched with ahead of `launchArguments`: which node it is
  /// (where its state lives, what the graphcode MCP server reports as "self"), the loop
  /// type that picks its model, and the engine. Empty for every CLI.
  public func nodArguments(
    nodeID: UUID, loopType: LoopType, settings: GraphcodeSettings, start: NodStart? = nil,
    missedPick: String? = nil,
    workingDirectory: String? = nil, goalFile: String? = nil, inheritFile: String? = nil,
    unattended: Bool = false
  ) -> [String] {
    guard self == .nod else { return [] }
    let start = start ?? settings.nod.start(for: loopType)
    var arguments = ["--node", nodeID.uuidString]
    if let workingDirectory { arguments += ["--cwd", workingDirectory] }
    arguments += ["--engine", start.engine.rawValue, "--loop-type", loopType.nodArgument]
    if let model = start.argument { arguments += ["--model", model] }
    if let level = start.level { arguments += ["--level", level.rawValue] }
    if let missedPick { arguments += ["--instead-of", missedPick] }
    if let goalFile { arguments += ["--goal-file", goalFile] }
    if let inheritFile { arguments += ["--inherit", inheritFile] }
    if unattended { arguments.append("--unattended") }
    return arguments
  }

  /// pi reads a positional argument that starts with `-` as an option and one that starts
  /// with `@` as a file to attach (`cli/args.js`), so a goal opening with a bullet or a
  /// mention would never reach the agent. A leading space keeps it a message. `--` is not
  /// an option: it cannot rescue `@`, and the remote `-e` suffix follows the prompt.
  public static func piMessage(_ prompt: String) -> String {
    prompt.hasPrefix("-") || prompt.hasPrefix("@") ? " " + prompt : prompt
  }

  /// The flag a backend's opening prompt rides behind, or `nil` for one that takes it
  /// positionally. The app assembles a shell string rather than an argv and needs the
  /// same answer `launchArguments` gives.
  public var promptFlag: String? {
    switch self {
    case .claudeCode, .codex, .pi: return nil
    case .copilotCLI: return "--interactive"
    case .openCode, .nod: return "--prompt"
    case .antigravity: return "--prompt-interactive"
    }
  }

  /// Whether a backend that verifies paths needs `--add-dir` for the briefing's folder.
  public var briefingNeedsDirectoryGrant: Bool {
    switch self {
    case .claudeCode, .openCode, .pi, .antigravity, .nod: return false
    case .copilotCLI, .codex: return true
    }
  }

  /// How much a session may do without stopping to ask.
  ///
  /// A loop is unattended by construction — the daemon starts it whether or not a window
  /// is open, and nobody is watching the pane when it asks whether it may edit a file. A
  /// backend left on its interactive default sits at that prompt indefinitely while the
  /// graph reports it as `running`, which is the same "looks alive, does nothing" failure
  /// as the trust-this-folder dialog.
  ///
  /// Claude Code's default is `auto` — guardrails intact, ordinary work approved;
  /// `bypassPermissions` removes the checks entirely and is offered, not defaulted.
  /// Copilot's default is `--yolo`: it gates tools, paths, and URLs as three separate
  /// confirmations, and the narrower `--allow-all-tools` default this used to have left
  /// unattended loops stalling at URL and path dialogs nobody was watching — reported
  /// as `running` the whole time. See `GraphcodeSettings.CopilotPermissions` for the
  /// full reasoning; the narrower modes remain for attended use.
  /// Public because the app builds its own argv rather than going through
  /// `launchArguments`: `GhosttyTerminalView` assembles a *shell command string*, where
  /// the daemon assembles an argv array. Both still have to answer this question the same
  /// way, and the app answering it by omission is what left app-created sessions on the
  /// CLI's interactive default while daemon-created ones were on `auto`.
  public func permissionArguments(_ settings: GraphcodeSettings) -> [String] {
    switch self {
    case .claudeCode: return settings.claudePermissionMode.arguments
    case .copilotCLI: return settings.copilotPermissions.arguments
    case .codex: return settings.codexApprovals.arguments
    case .openCode: return settings.openCodePermissions.arguments
    case .pi: return settings.piProjectTrust.arguments
    case .antigravity: return settings.antigravityPermissions.arguments
    case .nod: return []
    }
  }

  /// Folder trust a session is launched with, for the backend that takes it per session
  /// rather than from a config file graphcode would have to edit. `folders` is where the
  /// session opens, not every path its work spans: agy matches trust exactly against its
  /// resolved cwd, so nothing else would count, and each extra path costs typed-line bytes.
  /// Public because the app assembles its own shell string
  /// (`GhosttyTerminalView.launchPrefix`).
  public func trustArguments(_ settings: GraphcodeSettings, folders: [String]) -> [String] {
    guard self == .antigravity else { return [] }
    return settings.antigravityPermissions.trustArguments(folders)
  }

  private func resumeGrants(_ settings: GraphcodeSettings, _ paths: [String]) -> [String] {
    switch self {
    case .copilotCLI: return settings.copilotPermissions.readableDirectories(paths)
    case .codex: return settings.codexApprovals.writableDirectories(paths)
    case .claudeCode, .openCode, .pi, .antigravity, .nod: return []
    }
  }

  /// Whether the backend can pick a session back up from a persisted ID (`--resume`).
  /// The one answer both resumers consult — the daemon's ensure
  /// (`ZmxSessionLauncher.resumeArguments`) and the app's reboot restore
  /// (`GhosttyTerminalView.resumeCommand`) — so a backend gaining or losing resume
  /// support changes both paths together rather than one silently drifting.
  public var supportsResume: Bool {
    self == .claudeCode || self == .copilotCLI || self == .codex || self == .openCode
      || self == .pi || self == .antigravity || self == .nod
  }

  /// The argv that picks `sessionID` back up. OpenCode's `--session` and Codex's
  /// `resume <id>` both name the exact conversation rather than selecting the last one.
  public func resumeArguments(sessionID: String) -> [String] {
    switch self {
    case .claudeCode, .copilotCLI, .nod: return ["--resume", sessionID]
    case .codex: return ["resume", sessionID]
    case .openCode, .pi: return ["--session", sessionID]
    case .antigravity: return ["--conversation", sessionID]
    }
  }

  /// Environment a session needs for its reporting to reach graphcode — the fourth
  /// shape of the `presenceArguments` problem. OpenCode takes no hook flag; its plugin
  /// is named by a config file, and `OPENCODE_CONFIG` is the one route that *merges over*
  /// the user's own config instead of replacing it (`OPENCODE_CONFIG_DIR` would drop
  /// their providers and plugins on the floor — read off the config loader, not the docs).
  /// The environment that delivers the briefing at `briefingPath`, for the one backend
  /// that takes it that way (`SessionBriefing.copilotInstructionsDirectoryVariable`).
  public func briefingEnvironment(briefingPath: String?) -> [String: String] {
    guard self == .copilotCLI, let briefingPath else { return [:] }
    return SessionBriefing.copilotInstructionsEnvironment(briefingPath: briefingPath)
  }

  public func presenceEnvironment(hooksFile: URL?) -> [String: String] {
    switch self {
    case .openCode:
      return hooksFile.map { ["OPENCODE_CONFIG": $0.path] } ?? [:]
    case .claudeCode, .copilotCLI, .codex, .pi, .antigravity, .nod:
      return [:]
    }
  }

  /// The argv that makes a backend's session observable — what graphcode adds so that
  /// "is this loop actually working?" has an answer.
  ///
  /// The two backends answer it from opposite ends, which is why one function takes both
  /// arguments rather than each getting its own:
  ///
  /// - **Claude Code pushes.** It has lifecycle hooks, so it is handed a settings file
  ///   whose hooks write the answer into the session's own label store (`PresenceHooks`).
  ///   By *path*, like the briefing and for the same reason: `--settings` also takes a
  ///   JSON string, and inlining several hundred bytes of shell would overrun the
  ///   `MAX_CANON`-capped line `zmx` types (see `SessionBriefing`).
  /// - **Copilot is read.** It has no hook mechanism at all, so nothing can be installed
  ///   into it; instead it is given a *name*, which is the only handle that ties the
  ///   session-state directory it writes back to the node that owns it
  ///   (`CopilotSessionLog`). Without this flag the directory is a bare UUID Copilot
  ///   chose, and its event log — which marks turn boundaries better than any transcript
  ///   graphcode reads — belongs to nobody.
  ///
  /// Empty when the handle isn't available, which leaves presence at the heuristic: what
  /// every session did before any of this existed.
  public func presenceArguments(
    hooksFile: URL?, sessionName: String? = nil, zmxPath: String? = nil,
    sessionsDirectory: String? = nil, displayName: String? = nil
  ) -> [String] {
    switch self {
    case .claudeCode:
      return hooksFile.map { ["--settings", $0.path] } ?? []
    case .copilotCLI:
      return sessionName.map { name in
        [
          "--name",
          displayName.map { Self.copilotSessionName(title: $0, sessionName: name) } ?? name,
        ]
      } ?? []
    case .codex:
      // Codex reports only the *end* of a turn, through `notify`. Its other edge is
      // covered without asking Codex anything: see `ZmxSessionLauncher.codexPresence`.
      // A remote launch has no local hooks file and names the one its ensure wrote on
      // the host, which only a remote `sessionsDirectory` distinguishes from a local
      // launch whose write failed.
      if let hooksFile {
        return ["-c", PresenceHooks.codexNotifyOverride(scriptPath: hooksFile.path)]
      }
      return sessionsDirectory == nil ? [] : ["-c", PresenceHooks.remoteCodexNotifyOverride]
    case .openCode:
      // Reports through a plugin, which rides in the environment rather than the argv —
      // see `presenceEnvironment`.
      return []
    case .pi:
      // An extension, loaded by path alongside the user's own — see `PiPresenceExtension`.
      return hooksFile.map { ["-e", $0.path] } ?? []
    case .antigravity:
      // A workspace folder whose `.agents/hooks.json` agy loads beside the user's own —
      // see `AntigravityPresenceHooks`.
      return hooksFile.map { ["--add-dir", $0.path] } ?? []
    case .nod:
      return []
    }
  }

  /// The argv that shows a loop's title as its session's name, for the backends whose name
  /// is a plain label. Copilot's `--name` doubles as graphcode's lookup key, so its title
  /// rides in `presenceArguments` instead (`copilotSessionName`).
  ///
  /// Claude Code takes `--name` on resume too, which carries a sidebar rename into the
  /// session. pi appends a fresh `session_info` record for every `--name`, even an
  /// unchanged one, so it is named once, at first launch.
  public func nameArguments(displayName: String?, resuming: Bool) -> [String] {
    guard let name = displayName.flatMap(Self.sessionLabel) else { return [] }
    switch self {
    case .claudeCode: return ["--name", name]
    case .pi: return resuming ? [] : ["--name", name]
    case .copilotCLI, .codex, .openCode, .antigravity, .nod: return []
    }
  }

  /// What to type into a live session to show a loop's new title, for the backends that
  /// apply it mid-turn without interrupting. Local Claude Code receives title updates
  /// through its hooks instead; remote Claude keeps the typed fallback until remote hooks
  /// carry desired titles.
  public func renameCommand(
    displayName: String?, sessionName: String, isRemote: Bool = false
  ) -> String? {
    guard let name = displayName.flatMap(Self.sessionLabel) else { return nil }
    switch self {
    case .claudeCode: return isRemote ? "/rename \(name)" : nil
    case .copilotCLI:
      return "/rename \(Self.copilotSessionName(title: name, sessionName: sessionName))"
    case .codex, .openCode, .pi, .antigravity, .nod: return nil
    }
  }

  /// OpenCode's TUI has no title flag (`--title` is `opencode run`'s alone), so the title
  /// rides to graphcode's plugin, which sets it when the session is created
  /// (`OpenCodePresencePlugin`). A resumed session keeps the title it already has.
  public func nameEnvironment(displayName: String?) -> [String: String] {
    // Every launch path pastes environment values inside double quotes in a shell string,
    // where these would expand or end the quote — and a title is anyone's to write.
    let inert = displayName.map { $0.filter { !"\"$`\\!".contains($0) } }
    guard self == .openCode, let name = inert.flatMap(Self.sessionLabel) else { return [:] }
    return [Self.sessionTitleVariable: name]
  }

  public static let sessionTitleVariable = "GRAPHCODE_SESSION_TITLE"

  /// A loop's title as one line a session picker can show, or `nil` when nothing is left.
  public static func sessionLabel(_ title: String) -> String? {
    let line = title.components(separatedBy: CharacterSet.newlines.union(.controlCharacters))
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    return line.isEmpty ? nil : line
  }

  /// Copilot's name for a titled session: the title, then enough of the node's id for
  /// `CopilotSessionLog` to find it again. Copilot refuses `--name` beside `--resume`, so
  /// a later rename of the loop can only reach a live session (`renameCommand`).
  public static func copilotSessionName(title: String, sessionName: String) -> String {
    // Copilot 1.0.96 rejects a name with a double quote or over 100 characters and keeps
    // the old one.
    let usable = title.filter { $0 != "\"" }
    guard let label = sessionLabel(usable) else { return sessionName }
    let suffix = " · \(copilotNameSuffix(of: sessionName))"
    let fitted = label.prefix(copilotNameLimit - suffix.count)
      .trimmingCharacters(in: .whitespaces)
    return fitted + suffix
  }

  /// Whether `recorded`, a `name:` read back out of Copilot's `workspace.yaml`, belongs to
  /// the session graphcode runs as `sessionName` — under either naming.
  public static func isCopilotSessionName(_ recorded: String, for sessionName: String) -> Bool {
    if recorded == sessionName { return true }
    let unquoted =
      recorded.count > 1 && recorded.first == recorded.last
        && (recorded.first == "\"" || recorded.first == "'")
      ? String(recorded.dropFirst().dropLast()) : recorded
    return unquoted.hasSuffix(" · \(copilotNameSuffix(of: sessionName))")
  }

  /// `isCopilotSessionName` for a remote host's shell, as a `grep` still to be given its
  /// file. The closing bracket's class is YAML's closing quote, whichever one the writer
  /// picked.
  public static func copilotNameMatcher(for sessionName: String) -> String {
    "grep -qE '^name: (\(sessionName)|.* · \(copilotNameSuffix(of: sessionName))[\"'\\'']?)$'"
  }

  private static let copilotNameLimit = 100

  static func copilotNameSuffix(of sessionName: String) -> String {
    let id =
      sessionName.hasPrefix("graphcode-")
      ? sessionName.dropFirst("graphcode-".count) : Substring(sessionName)
    return String(id.prefix(8))
  }
}

extension LoopType {
  /// `graphcode-nod --loop-type`'s spelling — NodRuntime/README.md.
  public var nodArgument: String {
    switch self {
    case .sketch: return "main"
    case .goalBased: return "goal"
    case .timeBased: return "timed"
    case .turnBased: return "turn"
    case .composite: return "composite"
    }
  }
}
