import Foundation

/// Starts an unattended node's session — time-based or goal-based — detached, so its
/// loop runs whether or not the app is open. The daemon-side half of
/// `GraphStore.ensureUnattendedSessions`.
///
/// This launches a session and then has nothing more to do with it. It does *not* drive
/// the schedule: the recurrence lives inside the session, expressed in the node's own
/// prompt via the backend's looping skill (see `LoopNode.triggerPrompt`). That split —
/// daemon owns liveness, session owns cadence — is what lets a human attach to a running
/// time-based loop and steer it, which a headless `claude -p` per tick never allowed.
/// A goal-based node's session works the same way; what its opening prompt says is
/// `LoopNode.sessionPrompt`'s business, not this type's.
///
/// The session name is `SurfaceRef(id: node.id).zmxSessionName`, exactly what the app's
/// primary surface attaches to. That shared identity *is* the mechanism: `zmx attach`
/// ignores its command argument when the session already exists (ThirdParty/zmx
/// `src/main.zig`, `ensureSession`), so opening the node joins this very session with its
/// scrollback and live process intact rather than starting a second one.
///
/// Verified against the vendored `zmx` rather than assumed — an earlier version of this
/// staged the prompt in a file for `"$(cat …)"` to expand, which silently fails: `zmx`
/// shell-quotes each argument, so `claude` received the literal `$(cat …)` text as its
/// prompt instead of the prompt itself.
#if os(Windows)
  actor WindowsRemoteBridgePublicationGate {
    static let defaultTimeout: Duration = .seconds(30)

    private struct Pending {
      let token: UUID
      let task: Task<Bool, Never>
    }

    private var pending: [String: Pending] = [:]
    private var latestGeneration: [String: UInt64] = [:]

    func publish(
      authority: String,
      generation: UInt64,
      timeout: Duration = .seconds(30),
      operation: @escaping @Sendable () async -> Bool
    ) async -> Bool {
      latestGeneration[authority] = max(latestGeneration[authority] ?? 0, generation)
      let predecessor = pending[authority]?.task
      let token = UUID()
      let task = Task { [weak self] () -> Bool in
        if let predecessor,
          await Self.waitFor(predecessor, timeout: timeout) == nil
        {
          predecessor.cancel()
        }
        guard let self else { return false }
        guard await isLatest(authority: authority, generation: generation) else {
          await finish(authority: authority, token: token)
          return true
        }
        let result = await operation()
        await finish(authority: authority, token: token)
        return result
      }
      pending[authority] = Pending(token: token, task: task)
      return await task.value
    }

    private static func waitFor(
      _ task: Task<Bool, Never>, timeout: Duration
    ) async -> Bool? {
      await withTaskGroup(of: Bool?.self) { group in
        group.addTask { await task.value }
        group.addTask {
          try? await Task.sleep(for: timeout)
          return nil
        }
        let result = await group.next() ?? nil
        if result == nil {
          task.cancel()
        }
        group.cancelAll()
        return result
      }
    }

    private func isLatest(authority: String, generation: UInt64) -> Bool {
      latestGeneration[authority] == generation
    }

    private func finish(authority: String, token: UUID) {
      guard pending[authority]?.token == token else { return }
      pending.removeValue(forKey: authority)
    }
  }
#endif
public enum ZmxSessionLauncher {
  #if os(Windows)
    /// One bridge owner serves every remote project in this UI process. The bridge state is
    /// per authority, so multiple hosts and projects remain isolated without duplicating
    /// transport setup in the session launcher.
    private final class WindowsRemoteBridgeProvider: @unchecked Sendable {
      private let lock = NSLock()
      private var bridge: (any WindowsRemoteBridgeService)?

      init(bridge: (any WindowsRemoteBridgeService)?) {
        self.bridge = bridge
      }

      func get() -> (any WindowsRemoteBridgeService)? {
        lock.lock()
        defer { lock.unlock() }
        return bridge
      }

      func set(_ bridge: (any WindowsRemoteBridgeService)?) {
        lock.lock()
        self.bridge = bridge
        lock.unlock()
      }
    }

    private static let windowsRemoteBridgeProvider = WindowsRemoteBridgeProvider(
      bridge: try? WindowsRemoteBridge())

    private static let windowsRemoteBridgePublicationGate =
      WindowsRemoteBridgePublicationGate()

    static func setWindowsRemoteBridgeForTesting(
      _ bridge: (any WindowsRemoteBridgeService)?
    ) {
      windowsRemoteBridgeProvider.set(bridge)
    }

    public static func shutdownWindowsRemoteBridge() async {
      guard let bridge = windowsRemoteBridgeProvider.get() else { return }
      if let bridge = bridge as? WindowsRemoteBridge {
        await bridge.shutdown()
      }
      windowsRemoteBridgeProvider.set(nil)
    }
  #endif

  /// `zmx kill <name>` is a no-op (with a stderr note) when nothing matches, so this is
  /// safe for a node whose session was never started or has already exited.
  static func killArguments(forNode node: LoopNode) -> [String] {
    ["kill", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName]
  }

  /// `zmx send <name> <text>` types text into a live session — the transport a
  /// `.message` edge rides on (docs/02-graph-of-loops.md#inter-loop-messaging-in-practice).
  /// Returns false when there's no live session to deliver into, so the caller can
  /// report an undelivered message rather than assume it landed.
  ///
  /// One write for the whole message, which is why nothing on the delivery path calls
  /// this: `sendWrites` is what `send` types, and a message long enough to need framing
  /// gets none here (issue #277).
  static func sendArguments(_ text: String, toNode node: LoopNode) -> [String] {
    ["send", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, flattened(text)]
  }

  /// The most a single `zmx send` may carry — a bound on the *write*, which is all it
  /// ever was. One send is one uninterrupted write into the session's PTY, and the PTY
  /// itself honours this size: measured on macOS 26, 2 KB writes reach a raw-mode reader
  /// byte-for-byte even when that reader stalls 300 ms between reads, because the zmx
  /// daemon buffers what the kernel will not yet take and drains it on `POLLOUT`.
  ///
  /// It is **not** what keeps a message intact. That was the theory this constant was
  /// introduced with (0.1.29, `d3f7c9a`) and issue #277 disproved it: splitting at this
  /// size still lost the head of every multi-chunk message. See
  /// `maxUnbracketedSendBytes` for what the real limit turned out to be.
  static let maxSendChunkBytes = 2048

  /// The most a message may be before it is typed as a **paste** rather than as
  /// keystrokes — the fix for issue #277, and the one number here that governs whether a
  /// message survives at all.
  ///
  /// What #277 turned out to be: nothing below the agent's own TUI loses anything. The
  /// controls are unambiguous — 2 KB writes reach a raw-mode sink intact, and reach a
  /// sink that stalls 300 ms per read intact too, so the kernel, the PTY and the zmx
  /// daemon are all innocent. The loss is the **composer's** own input handling, which
  /// swallows a large enough burst of keystrokes whole (2634 bytes sent, 590 received;
  /// the `[graphcode] <sender>:` prefix went with the head, which is why grepping a
  /// transcript for `[graphcode]` found only the *undamaged* messages).
  ///
  /// And it cannot be fixed by choosing a smaller chunk, which is the trap: the TUI's
  /// **reads** are not our writes. With a reader stalled 0.5 s, two 512-byte writes
  /// arrived as one 1022-byte read — and an agent mid-turn stalls for far longer than
  /// `interChunkDelay`. Any chunk size can coalesce into a burst above the threshold,
  /// which is why the observed losses (1954, 1096, 2539 bytes) never landed on a chunk
  /// boundary.
  ///
  /// Bracketed paste is the mechanism that does not care: `ESC[200~ … ESC[201~` tells
  /// the TUI where the payload begins and ends, so coalescing is harmless and no
  /// keystroke heuristic applies. Verified intact at 2600 bytes as one write, and as
  /// 512-byte writes inside the brackets. Every backend graphcode launches enables the
  /// mode (`DECSET 2004`) at startup.
  ///
  /// Why a threshold at all, rather than pasting everything: a message this small is
  /// *measured* to arrive intact as plain keystrokes and is the overwhelming majority of
  /// what loops send. Leaving it on the path it already survives keeps the fix confined
  /// to the case that is broken today, where any change can only be an improvement.
  static let maxUnbracketedSendBytes = 1024

  /// The start and end of a bracketed paste (`DECSET 2004`) — what a terminal emits
  /// around text a human pastes, and what makes a long message one payload to the TUI
  /// instead of a burst of keystrokes it is free to drop.
  static let pasteStart = "\u{1B}[200~"
  static let pasteEnd = "\u{1B}[201~"

  /// The beat between chunks — what gives the session's TUI time to drain one write
  /// out of the PTY queue before the next lands on top of it.
  static let interChunkDelay: Duration = .milliseconds(150)

  /// The flattened message, cut into pieces a single `zmx send` can carry. Cuts fall
  /// on character boundaries — a UTF-8 sequence split across two PTY writes would
  /// reassemble in the composer only by luck of scheduling.
  static func messageChunks(_ text: String, limit: Int = maxSendChunkBytes) -> [String] {
    let flat = flattened(text)
    guard flat.utf8.count > limit else { return flat.isEmpty ? [] : [flat] }
    var chunks: [String] = []
    var current = ""
    var currentBytes = 0
    for character in flat {
      let size = character.utf8.count
      if currentBytes + size > limit, !current.isEmpty {
        chunks.append(current)
        current = ""
        currentBytes = 0
      }
      current.append(character)
      currentBytes += size
    }
    if !current.isEmpty { chunks.append(current) }
    return chunks
  }

  /// The exact sequence of `zmx send` payloads that carries one message, in order.
  ///
  /// Short messages are unchanged: one write, plain keystrokes, exactly what shipped
  /// before issue #277 and exactly what was measured to arrive intact. A message over
  /// `maxUnbracketedSendBytes` is wrapped in a bracketed paste and carries a trailer —
  /// see those two for why each is there.
  ///
  /// The brackets ride on the first and last chunk rather than travelling as writes of
  /// their own, so that a start marker can never be separated from the payload it opens
  /// by a failure between two sends.
  static func sendWrites(_ text: String, limit: Int = maxSendChunkBytes) -> [String] {
    let flat = flattened(text)
    guard flat.utf8.count > maxUnbracketedSendBytes else {
      return flat.isEmpty ? [] : [flat]
    }
    var chunks = messageChunks(flat + deliveryTrailer(for: flat), limit: limit)
    chunks[0] = pasteStart + chunks[0]
    chunks[chunks.count - 1] += pasteEnd
    return chunks
  }

  /// What a long message says about itself, so that losing its head stays *reportable*.
  ///
  /// `delivered` has only ever meant "every `zmx send` exited 0", and issue #277 is the
  /// second time that has been true of a message whose text never arrived. Nothing this
  /// side can read back proves otherwise — the composer is not legible through `zmx`,
  /// and a message to a busy loop sits there unsubmitted for as long as the turn lasts —
  /// so the receipt is one the *receiver* can check: a clipped message now arrives
  /// carrying the length and the opening it should have had.
  ///
  /// It rides the tail because the tail is the half that survives. That also answers
  /// #277's third suggestion without moving the `[graphcode] <sender>:` prefix off the
  /// head where it reads naturally: the marker repeats the `[graphcode]` token, so the
  /// obvious audit — grepping a transcript for it — stops being blind to exactly the
  /// messages it should be finding.
  static func deliveryTrailer(for flattenedText: String) -> String {
    let opening = String(flattenedText.prefix(deliveryTrailerOpeningCharacters))
    return " [graphcode] end of a \(flattenedText.count)-character message opening "
      + "\"\(opening)…\" — if it did not reach you whole, say so and ask for a resend."
  }

  /// Enough of the opening to recognise, short enough not to bury the message it guards.
  static let deliveryTrailerOpeningCharacters = 48

  /// Wraps a backend command in an **interactive login** shell, so it resolves the same
  /// way it would if a human typed it into a terminal.
  ///
  /// `-i` is the load-bearing flag, not decoration. `graphcoded` runs under `launchd` with
  /// `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, and a developer's real `PATH` is typically set
  /// in `~/.zshrc` — which zsh reads only when *interactive*. A plain `zsh -l -c` sources
  /// `.zprofile`/`.zlogin` and never `.zshrc`, so the command isn't found. And `zmx run`
  /// executes what it's given under **bash**, which can't see `~/.zshrc` at all, so a bare
  /// `claude …` there fails with `command not found` no matter what.
  ///
  /// Arguments ride in after the script as `$@` rather than being interpolated into it.
  /// zsh hands them to the command untouched, so a goal or prompt containing quotes, `;`,
  /// or `$(…)` is one argument and cannot become shell syntax.
  /// `scriptSuffix` is extra command line that must be *evaluated by this shell* rather
  /// than ride through `"$@"`: positional arguments pass untouched, so a `$HOME` in one
  /// stays a literal dollar sign forever. The remote hooks flag needs the expansion —
  /// the path is on a machine whose home directory only that shell knows.
  /// `zmx set <name> agent=<backend>` — the stamp that says graphcode has launched this
  /// backend into this session, and the signal `daemonReadyCheckCommand` waits on.
  ///
  /// It replaces a gate that could never pass. That one grepped `zmx ls` for the agent's
  /// name in the session's `cmd=` field, and a session created by `zmx run` has no `cmd=`
  /// field at all: zmx records a command only for `attach` (`main.zig:217`, against
  /// `.command = null` for `run` at `:259`) and prints the field only when it is non-nil
  /// (`util.zig:911`). Graphcode launches every loop with `zmx run -d`, so the gate was
  /// unsatisfiable — every Codex pane spun out its sixty seconds and dropped the human
  /// into a bare login shell while the agent underneath it ran fine (issue #272).
  ///
  /// The decoy, for whoever reads this next: `zmx ls` *also* truncates a long `cmd=` to a
  /// literal `...` at a 256-byte cap (`ipc.zig:58`, `main.zig:1322`), which looks like the
  /// bug and is not. Raising that cap or dropping the ellipsis would change nothing here —
  /// a loop session has no `cmd=` to truncate in the first place. Only sessions created by
  /// `attach` carry one at all.
  ///
  /// Written by the daemon in the same breath as the launch rather than from inside the
  /// launch script, for one measured reason: what `zmx run` carries is *typed* into the
  /// session's tty, and a canonical-mode tty drops everything past `MAX_CANON`
  /// (issue #57). A stamp inside that argument spends a budget the Codex launch has
  /// already nearly exhausted — it tipped `theLaunchStillFitsInATypedCommandLine` red the
  /// first time it was tried. Out here it costs the typed line nothing.
  /// The agent a node's readiness is proved with, or `nil` for a backend whose sessions
  /// are judged by name alone.
  ///
  /// Codex only, because Codex is the only backend whose session the daemon creates while
  /// the pane waits on it (`defersCodexLaunchToDaemon`) — the race #228 found. Read from
  /// one place by the gate, the stamp and the repair together, so they cannot drift into
  /// judging different sets of loops; and kept narrow so a bug in any of the three cannot
  /// reach a backend that was never part of this.
  static func readinessAgent(forNode node: LoopNode) -> String? {
    node.backend == .codex ? node.backend.rawValue : nil
  }

  static func agentLabelCommand(zmxPath: String, forNode node: LoopNode) -> String? {
    guard readinessAgent(forNode: node) != nil else { return nil }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    return RemoteProjectLocation.shellQuoted(zmxPath) + " set "
      + RemoteProjectLocation.shellQuoted(name) + " "
      + RemoteProjectLocation.shellQuoted("\(Self.agentLabelKey)=\(node.backend.rawValue)")
      + " >/dev/null 2>&1"
  }

  /// Stamps a session that is alive under this node's name and carries **no** agent
  /// label — the daemon adopting a session it must have launched itself.
  ///
  /// Without it, one failed `zmx set` is permanent. A stamp written only in the launch
  /// branch is only ever retried by another launch, and nothing re-launches a healthy
  /// local loop: the liveness sweep filters to remote projects, the local ensure runs at
  /// graph load, node creation and promotion, and a local send checks `sessionExists`
  /// rather than this gate. The loop would sit unattachable exactly as in #272, but
  /// intermittently — which is worse than the deterministic bug it came from. The repair
  /// still only lands when an ensure runs, and nothing runs one periodically for a local
  /// project; that residual is issue #276.
  ///
  /// Only when there is no label at all, never over one that disagrees: a session already
  /// stamped with a different agent is a session running the wrong thing, and relaunching
  /// it is the right answer, not relabelling it. And only from the daemon — the pane must
  /// keep waiting for positive proof, since a bare attach shell is exactly what #228's
  /// clause exists to reject.
  static func adoptUnlabelledCommand(zmxPath: String, forNode node: LoopNode) -> String? {
    guard let stamp = agentLabelCommand(zmxPath: zmxPath, forNode: node) else { return nil }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let listed = daemonReadyCheckCommand(zmxPath: zmxPath, sessionName: name, agent: nil)
    let unlabelled =
      "! " + RemoteProjectLocation.shellQuoted(zmxPath)
      + " ls 2>/dev/null | grep -q "
      + RemoteProjectLocation.shellQuoted("name=\(name)\t.*\t\(Self.agentLabelKey)=")
    // The stamp cannot decide this branch's answer: having skipped the relaunch is the
    // outcome that matters, and a stamp that failed is retried by the next ensure.
    return "\(listed) >/dev/null 2>&1 && \(unlabelled) && { \(stamp) || true; }"
  }

  /// The label key `agentLabelCommand` writes and `daemonReadyCheckCommand` reads.
  static let agentLabelKey = "agent"

  static func loginShellInvocation(
    of command: String, arguments: [String], environment: [String: String] = [:],
    scriptSuffix: String = "", usesWindowsShell: Bool = false, shell: String? = nil,
    firstMessage: (FirstMessage, flag: String?)? = nil
  ) -> [String] {
    #if os(Windows)
      if usesWindowsShell {
        let environmentPrefix = environment.keys.sorted().flatMap { key in
          let value = environment[key] ?? ""
          let inheritedPrefix = "${\(key):+$\(key),}"
          let windowsValue: String
          if value.hasPrefix(inheritedPrefix) {
            let suffix = String(value.dropFirst(inheritedPrefix.count))
            windowsValue =
              ProcessInfo.processInfo.environment[key].map { "\($0),\(suffix)" } ?? suffix
          } else {
            windowsValue = value
          }
          return ["set", "\(key)=\(windowsValue)", "&&"]
        }
        return environmentPrefix + [command] + arguments
      }
    #endif
    // `env K=V …` rather than exporting: it scopes the variables to this one process, and
    // keeps the script a single `exec` so the shell doesn't linger as a parent. Values are
    // double-quoted because a project path can contain spaces; the whole script is one
    // argument, which `zmx` shell-quotes before typing it.
    let exports =
      environment.keys.sorted()
      .map { key in "\(key)=\"\(environment[key] ?? "")\" " }
      .joined()
    let prefix = exports.isEmpty ? "" : "env \(exports)"
    let resolvedShell = shell ?? ZshLocator.executablePath
    let launch = "exec \(prefix)\(shellWord(command)) \"$@\"\(scriptSuffix)"
    // `$0` has to be something, and it shows up in error messages — name it after us.
    return [
      resolvedShell, "-i", "-l", "-c",
      firstMessage.map {
        $0.script(launching: launch, program: shellWord(command), flag: $1)
      } ?? launch,
      "graphcode",
    ] + arguments
  }

  /// What follows `zmx run <name> -d` for a session on this machine or another: Nod itself where
  /// that is possible (`NodDirectStart`), the login shell everywhere else.
  static func sessionInvocation(
    of command: String, arguments: [String], environment: [String: String],
    scriptSuffix: String = "", backend: CLISessionBackendKind, isRemote: Bool,
    firstMessage: FirstMessage? = nil
  ) -> [String] {
    if startsDirectly(backend, isRemote: isRemote) {
      return NodDirectStart.zmxInvocation(
        of: command, arguments: arguments, environment: environment)
    }
    return loginShellInvocation(
      of: command, arguments: arguments, environment: environment, scriptSuffix: scriptSuffix,
      usesWindowsShell: !isRemote, shell: isRemote ? ZshLocator.defaultPath : nil,
      firstMessage: firstMessage.map { ($0, backend.promptFlag) })
  }

  static func startsDirectly(_ backend: CLISessionBackendKind, isRemote: Bool) -> Bool {
    backend == .nod && !isRemote && NodDirectStart.isPossible()
  }

  /// A bare name like `claude` stays as typed, so every CLI launch is unchanged; a path that
  /// needs it — Nod's runtime inside an app whose name has a space — is single-quoted.
  static func shellWord(_ word: String) -> String {
    let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+,:@%="))
    let isPlain = !word.isEmpty && word.unicodeScalars.allSatisfy(plain.contains)
    return isPlain ? word : PresenceHooks.singleQuoted(word)
  }

  /// `zmx get <name> <key>` reads a per-session label. This is the channel a backend's
  /// own lifecycle hooks report presence through — a Claude Code hook running
  /// `zmx set "$ZMX_SESSION" presence=busy` is what makes a reading `.reported` rather
  /// than inferred.
  ///
  /// graphcode writes those hooks (`PresenceHooks`) but still doesn't touch the user's
  /// own `~/.claude/settings.json`, which is theirs to keep: `claude --settings <file>`
  /// loads an additional source, so the hooks live under `~/.graphcode/` and reach
  /// exactly the sessions graphcode starts.
  static func presenceLabelArguments(forNode node: LoopNode) -> [String] {
    ["get", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "presence"]
  }

  /// `zmx get <name> usage` — the token/cost counterpart to the presence label.
  ///
  /// Same arrangement, same honesty constraint: graphcode cannot see inside a running
  /// `claude`, so the only truthful source is the backend reporting into its session's
  /// label store. A Claude Code hook running `zmx set "$ZMX_SESSION" usage=…` is what
  /// populates this. Without one the answer is nil, and the rollup says "not reported"
  /// rather than showing a zero nobody measured.
  static func usageLabelArguments(forNode node: LoopNode) -> [String] {
    ["get", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "usage"]
  }

  /// `zmx get <name> activity` — the third label on the same channel as presence and
  /// usage, and under the same constraint: a hook writes it or nothing does.
  static func activityLabelArguments(forNode node: LoopNode) -> [String] {
    ["get", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "activity"]
  }

  /// What the session says it is doing, or `nil` when nothing reported.
  ///
  /// Trimmed and truncated here rather than at the card: a label is whatever a hook
  /// wrote, and one that arrives as a paragraph would otherwise reach the graph, the
  /// broadcast, and every card's one-line row.
  static func activity(of node: LoopNode, projectPath: String? = nil) async -> String? {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      guard case .live(let label) = await remoteStatus(of: node, label: "activity", at: remote),
        let label
      else { return nil }
      return parseActivityLabel(label)
    }
    guard ZmxLocator.isInstalled, await sessionExists(node) else { return nil }
    guard
      let session = try? PTYProcessSession(
        executable: ZmxLocator.binaryURL.path,
        arguments: activityLabelArguments(forNode: node))
    else { return nil }
    let (succeeded, output) = await session.waitCollectingOutput()
    guard succeeded else { return nil }
    return parseActivityLabel(output)
  }

  static func parseActivityLabel(_ output: String) -> String? {
    let collapsed =
      output
      .replacingOccurrences(of: "activity=", with: "")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    guard !collapsed.isEmpty else { return nil }
    let decoded =
      decodedActivity(collapsed)
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    guard !decoded.isEmpty else { return nil }
    return String(decoded.prefix(maxActivityLength))
  }

  /// Turns a label value back into the sentence the hook meant to write: `_20` is a space
  /// and `_5F` an underscore, per `PresenceHooks.activityScript`, which encodes because a
  /// `zmx` label value may hold only `[A-Za-z0-9._-]`.
  ///
  /// Anything that isn't `_` followed by two hex digits is text, so a value written by a
  /// graphcode older than the encoding — or by hand — comes back untouched. The one thing
  /// this cannot tell apart is a filename that genuinely reads `_20`, which the writer
  /// would have escaped to `_5F20`; a label from anywhere else with that in it decodes to
  /// a space, and a wrong space in a status line is the smallest failure available here.
  static func decodedActivity(_ value: String) -> String {
    var decoded = ""
    var index = value.startIndex
    while index < value.endIndex {
      let character = value[index]
      let afterEscape = value.index(after: index)
      // Printable ASCII only. The writer emits two escapes and both are in that range;
      // anything else claiming to be one is a control character on its way to a label
      // that is drawn on a card.
      guard character == "_",
        let hexEnd = value.index(afterEscape, offsetBy: 2, limitedBy: value.endIndex),
        let byte = UInt8(value[afterEscape..<hexEnd], radix: 16), (0x20...0x7E).contains(byte)
      else {
        decoded.append(character)
        index = afterEscape
        continue
      }
      decoded.append(Character(UnicodeScalar(byte)))
      index = hexEnd
    }
    return decoded
  }

  /// One line of a 250pt card, at 10.5pt mono. Past this a label is not being read, it
  /// is being truncated somewhere further down where nobody chose the cut.
  static let maxActivityLength = 80

  /// One line, bounded, or `nil` when there is nothing left.
  ///
  /// Every activity reading goes through this whatever backend produced it. The hook
  /// script Claude Code runs caps and flattens its own label before writing it; the
  /// scanned backends read raw arguments straight out of a log, where a single
  /// `cat > file <<'EOF'` heredoc is hundreds of characters across dozens of lines —
  /// measured on a real rollout, not imagined.
  static func condensedActivity(_ value: String) -> String? {
    let collapsed = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !collapsed.isEmpty else { return nil }
    return String(collapsed.prefix(maxActivityLength))
  }

  static func usage(of node: LoopNode, projectPath: String? = nil) async -> UsageSample? {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      guard case .live(let label) = await remoteStatus(of: node, label: "usage", at: remote),
        let label
      else { return nil }
      return UsageSample.parse(label)
    }
    guard ZmxLocator.isInstalled, await sessionExists(node) else { return nil }
    guard
      let session = try? PTYProcessSession(
        executable: ZmxLocator.binaryURL.path,
        arguments: usageLabelArguments(forNode: node))
    else { return nil }
    let (succeeded, output) = await session.waitCollectingOutput()
    guard succeeded else { return nil }
    return UsageSample.parse(output)
  }

  /// The Enter keystroke, sent as its own `zmx send` after the text.
  ///
  /// `zmx send` writes exactly its payload to the PTY and nothing more — submission is
  /// explicitly the caller's job (ThirdParty/zmx `src/main.zig`, `handleSend`). And the
  /// `\r` cannot ride in the same payload as the text: an agent TUI's paste heuristic
  /// treats text-plus-CR arriving in one chunk as a *pasted newline*, so the message
  /// landed in the composer, rendered, and sat there unsent — which is exactly how the
  /// bug was found, a `[graphcode]` message blinking in a Claude input box. A separate
  /// send, after the composer has had a beat to settle, reads as a keystroke.
  static let submitKey = "\r"

  /// How long the composer gets between the text and the Enter. Generous rather than
  /// minimal: this path is a message between loops, where an extra beat costs nothing
  /// and a lost message costs the whole point of sending it.
  static let submitDelay: Duration = .milliseconds(400)

  /// `zmx send`'s exit statuses for a text it did not hand over (its `src/main.zig`): one says
  /// that nothing was typed, the other that the connection broke while it was being written.
  /// A zmx from before them exits 0 in both cases, and is believed.
  static let zmxNothingTyped: Int32 = 75
  static let zmxUnknown: Int32 = 74

  /// How long a piece that was not typed is tried again: the first for a moment, since the
  /// caller can still keep the whole message, the others longer, since the text before them
  /// already waits in the composer.
  static let firstPiecePatience: Duration = .seconds(5)
  static let laterPiecesPatience: Duration = .seconds(20)

  /// Types the pieces of one message and then the Enter, repeating only a piece that was not
  /// typed. A session that is gone took what was typed with it, so the message may be typed
  /// again into the next one.
  static func typeInOrder(
    _ pieces: [String], firstPatience: Duration = firstPiecePatience,
    laterPatience: Duration = laterPiecesPatience, isGone: () async -> Bool,
    send: (String) async -> Int32?
  ) async -> MessageDelivery {
    var giveUp = ContinuousClock.now.advanced(by: firstPatience)
    for (index, piece) in (pieces + [submitKey]).enumerated() {
      if index > 0 {
        try? await Task.sleep(for: index == pieces.count ? submitDelay : interChunkDelay)
      }
      if index == 1 { giveUp = ContinuousClock.now.advanced(by: laterPatience) }
      while true {
        let status = await send(piece)
        if status == 0 { break }
        guard let status, status != zmxUnknown else { return .maybeTyped }
        let untyped: MessageDelivery = index == 0 ? .notTyped : .maybeTyped
        guard status == zmxNothingTyped else { return untyped }
        if await isGone() { return .notTyped }
        guard ContinuousClock.now < giveUp, !Task.isCancelled else { return untyped }
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
    return .typed
  }

  static func send(
    _ text: String, to node: LoopNode, projectPath: String? = nil
  ) async -> MessageDelivery {
    // A remote loop's session lives in another host's zmx daemon — the local socket has
    // never heard of it, so a local send was a guaranteed failure (observed as every
    // message to a remote loop landing in "staged to its memory"). The send rides ssh
    // instead, same as the launch does.
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await sendRemote(text, to: node, at: remote)
    }
    guard ZmxLocator.isInstalled, !text.isEmpty else { return .notTyped }
    guard await sendGate(node) else { return .notTyped }
    // Typed as the writes `sendWrites` frames it into — plain keystrokes when it is
    // short, a bracketed paste when it is not, which is what keeps a long message's head
    // from being swallowed by the composer (`maxUnbracketedSendBytes`, issue #277). The
    // pieces just accumulate in the composer; nothing is submitted until the one Enter,
    // a second, separate keystroke — see `submitKey`.
    let sessionName = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let delivery = await typeInOrder(
      sendWrites(text),
      isGone: {
        switch await sessionTaskState(node, fresh: true) {
        case .absent, .exited: return true
        case .alive, .unknown: return false
        }
      },
      send: { piece in
        guard
          let session = try? PTYProcessSession(
            executable: ZmxLocator.binaryURL.path, arguments: ["send", sessionName, piece])
        else { return zmxNothingTyped }
        return await session.waitForExit().status
      })
    // Typing into a Codex session starts a turn, and Codex has no way to say so itself.
    // Clearing the label here is that missing edge — see `codexPresence`.
    if delivery == .typed, node.backend == .codex { await clearPresenceLabel(of: node) }
    return delivery
  }

  /// Issue #215's gate: whether a keystroke typed now reaches the node's agent rather than
  /// the shell a finished task left behind. Always a listing taken for this send, never
  /// the shared one: a task that ended after the shared listing was taken is a husk that
  /// listing still calls alive. Typing runs after the request is acknowledged, so the
  /// listing costs the sender nothing; it still joins no listing started before it.
  static func sendGate(_ node: LoopNode, listing: SessionListing = .shared) async -> Bool {
    let result = await listing.listing(fresh: true)
    return sessionTaskState(
      lsStatus: result?.status, lsOutput: result?.output ?? "",
      sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName) == .alive
  }

  /// Reads a session's presence, preferring what the backend reported over what we can
  /// infer. A live session with no label is reported as idle at `.heuristic` confidence
  /// rather than guessed at — docs/04-cli-backends.md asks for the fallback to be
  /// visibly lower-confidence, not dressed up as a fact.
  ///
  /// A remote loop's session is asked over ssh — the local zmx has never heard of it,
  /// and asking it anyway is why every remote loop used to read IDLE forever.
  static func presence(of node: LoopNode, projectPath: String? = nil) async -> PresenceReading {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await remotePresence(
        of: node, at: remote,
        liveWithoutLabel: PresenceReading(presence: .idle, confidence: .heuristic))
    }
    guard ZmxLocator.isInstalled else { return .absent }
    // The task state, not the session record, is the truth a husk hides: `zmx ls`
    // prints `ended=`/`exit_code=` only for a completed task (`sessionTaskState`), so
    // an exit read here is zmx's own bookkeeping — never a marker a transcript could
    // have quoted. An exited task's code rides the reading; the wrapper shell left
    // behind has nothing to say.
    switch await sessionTaskState(node) {
    case .absent: return .absent
    case .unknown: return .unknown
    case .exited(let code):
      return PresenceReading(presence: .idle, confidence: .scanned, exitCode: code)
    case .alive: break
    }
    guard
      let session = try? PTYProcessSession(
        executable: ZmxLocator.binaryURL.path,
        arguments: presenceLabelArguments(forNode: node))
    else {
      return PresenceReading(presence: .idle, confidence: .heuristic)
    }

    let (succeeded, output) = await session.waitCollectingOutput()
    if succeeded, let reported = parsePresenceLabel(output), reported == .busy {
      return PresenceReading(presence: reported, confidence: .reported)
    }
    guard succeeded, let reported = parsePresenceLabel(output) else {
      return PresenceReading(presence: .idle, confidence: .heuristic)
    }
    return PresenceReading(presence: reported, confidence: .reported)
  }

  /// Codex's presence, which is read the other way up from everyone else's.
  ///
  /// Codex reports exactly one edge — `notify` fires on `agent-turn-complete`, writing
  /// `presence=idle` (`PresenceHooks.codexNotifyOverride`). Nothing reports the *start* of
  /// a turn, so a missing label on a live session is read as busy rather than as no
  /// information.
  ///
  /// That inversion is sound for this backend specifically, and only this one. A Codex
  /// turn begins in exactly two ways: graphcode launched the session, or graphcode typed
  /// into it — and the second clears the label on the way past (see `send`). It cannot
  /// begin any other way, because `BackendCapabilities` records Codex as having no
  /// in-session recurrence: unlike Claude Code's `/loop`, its agent has no way to wake
  /// itself. So "live, and has not reported finishing a turn" really does mean mid-turn.
  ///
  /// Reported at `.scanned` rather than `.reported` for the half graphcode inferred. If
  /// `notify` never fires — a Codex too old for it, an override the user has replaced —
  /// this degrades to permanently busy, which is the failure it was built to fix. That is
  /// the one thing worth watching when this backend is next spiked against a live login.
  static func codexPresence(of node: LoopNode, projectPath: String? = nil) async
    -> PresenceReading
  {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await remotePresence(
        of: node, at: remote,
        liveWithoutLabel: PresenceReading(presence: .busy, confidence: .scanned))
    }
    guard ZmxLocator.isInstalled else { return .absent }
    switch await sessionTaskState(node) {
    case .absent: return .absent
    case .unknown: return .unknown
    case .exited(let code):
      return PresenceReading(presence: .idle, confidence: .scanned, exitCode: code)
    case .alive: break
    }
    guard
      let session = try? PTYProcessSession(
        executable: ZmxLocator.binaryURL.path,
        arguments: presenceLabelArguments(forNode: node))
    else { return PresenceReading(presence: .busy, confidence: .scanned) }

    let (succeeded, output) = await session.waitCollectingOutput()
    guard succeeded, let reported = parsePresenceLabel(output) else {
      return PresenceReading(presence: .busy, confidence: .scanned)
    }
    return PresenceReading(presence: reported, confidence: .reported)
  }

  /// Clears the presence label so the next reading falls back to busy. Codex only, and
  /// only because Codex is the backend with no way to say a turn has *started* — see
  /// `codexPresence`. Every other backend reports both edges and must not have its label
  /// second-guessed here.
  static func clearPresenceLabel(of node: LoopNode) async {
    guard ZmxLocator.isInstalled else { return }
    guard
      let session = try? PTYProcessSession(
        executable: ZmxLocator.binaryURL.path,
        arguments: [
          "set", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "presence=",
        ])
    else { return }
    _ = await session.waitUntilFinished()
  }

  /// Labels come back as raw text; anything we don't recognise is treated as no label at
  /// all rather than coerced into the nearest case.
  static func parsePresenceLabel(_ output: String) -> Presence? {
    let trimmed =
      output
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "presence=", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return Presence(rawValue: trimmed)
  }

  /// Whether the node has a live session at all. Internal rather than private because
  /// `CopilotSessionLog` needs the same liveness gate before it trusts a log tail: a
  /// killed session's log still ends at whatever it was doing.
  ///
  /// "Live" means the *task inside* the session, not the session itself. A session
  /// whose command has ended still answers `zmx get` forever — `zmx run`'s wrapper
  /// shell stays at its prompt, so the session exists, answers existence checks, and
  /// swallows anything typed at it (issue #215's `node send` that reported "delivered"
  /// into a session whose `claude` had exited). Only a running task is a session a
  /// keystroke can reach.
  ///
  /// `fresh` for a lifecycle decision — a start, a kill, a launch that may have died —
  /// where the shared listing could predate the very change being checked.
  static func sessionExists(
    _ node: LoopNode, projectPath: String? = nil, fresh: Bool = false
  ) async -> Bool {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await runRemoteRetrying(
        remoteStatusInvocation(forNode: node, label: "presence", at: remote))
    }
    return await sessionTaskState(node, fresh: fresh) == .alive
  }

  /// What is actually inside the node's zmx session: a running task (`alive`), a
  /// completed one (`exited`, with the exit code when zmx caught it), or no session at
  /// all (`absent`). Read from the shared listing (`SessionListing`), not a `zmx ls` of
  /// its own: every `ls` probes every session on the machine, so one per node made a
  /// presence pass O(N²) probes, and on a CPU-starved machine a send's gate alone took
  /// longer than the CLI waits for its acknowledgement.
  static func sessionTaskState(_ node: LoopNode, fresh: Bool = false) async -> SessionTaskState {
    guard ZmxLocator.isInstalled else { return .absent }
    let result = await SessionListing.shared.listing(fresh: fresh)
    return sessionTaskState(
      lsStatus: result?.status, lsOutput: result?.output ?? "",
      sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName)
  }

  /// The judgement above, over a `zmx ls` that may never have run. A listing that could
  /// not be taken is not a listing without the session in it: `zmx ls` exits 0 whenever
  /// it runs at all, so a `nil` status (the subprocess threw) and a non-zero one are the
  /// probe failing, never evidence. Reporting either as `.absent` turned one bad tick
  /// into FAILED on every running unattended loop at once. Internal so tests can hold
  /// both failures without a zmx to fail.
  static func sessionTaskState(lsStatus: Int32?, lsOutput: String, sessionName: String)
    -> SessionTaskState
  {
    guard let lsStatus, lsStatus == 0 else { return .unknown }
    return parseSessionTaskState(lsOutput: lsOutput, sessionName: sessionName)
  }

  /// When this node's live session was created, as `parseSessionStart` writes it.
  static func sessionStart(_ node: LoopNode) async -> String? {
    guard ZmxLocator.isInstalled, let result = await SessionListing.shared.listing(),
      result.status == 0
    else { return nil }
    return parseSessionStart(
      lsOutput: result.output,
      sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName)
  }

  /// A UTC stamp such as `2026-12-27T18:37:36`, which compares as text with the timestamps
  /// agents write in their logs.
  static func parseSessionStart(lsOutput: String, sessionName: String) -> String? {
    lsOutput.split(separator: "\n").compactMap { line -> String? in
      let fields = line.split(separator: "\t")
      guard line.split(whereSeparator: \.isWhitespace).contains("name=\(sessionName)"),
        !fields.contains(where: { $0.hasPrefix("ended=") || $0.hasPrefix("err=") })
      else { return nil }
      return fields.first { $0.hasPrefix("created=") }
        .flatMap { stamp(fromCreated: $0.dropFirst("created=".count)) }
    }.max()
  }

  static func stamp(fromCreated seconds: Substring) -> String? {
    guard let seconds = TimeInterval(seconds), seconds > 0 else { return nil }
    return String(Date(timeIntervalSince1970: seconds).ISO8601Format().dropLast())
  }

  /// Where each of these loops' sessions stands, from one fresh listing.
  static func observeSessions(_ ids: Set<UUID>) async -> [UUID: SessionLedger.Observation] {
    guard ZmxLocator.isInstalled, !ids.isEmpty else { return [:] }
    let result = await SessionListing.shared.listing(fresh: true)
    return Dictionary(
      uniqueKeysWithValues: ids.map { id in
        let state = sessionTaskState(
          lsStatus: result?.status, lsOutput: result?.output ?? "",
          sessionName: SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName)
        switch state {
        case .alive:
          NodSessionLog.bankConversation(of: NodSessionLog.fold(forNodeID: id), forNodeID: id)
          return (id, .alive)
        case .unknown: return (id, .unknown)
        case .absent, .exited: return (id, .gone)
        }
      })
  }

  enum SessionTaskState: Equatable {
    case alive
    case exited(exitCode: Int?)
    case absent
    /// `zmx` could not be asked. Distinct from `.absent` for the same reason the remote
    /// probe separates an unreachable host from a missing session: only one of them is
    /// an observation.
    case unknown
  }

  /// Parses the `zmx ls` rows for one session into a `SessionTaskState`. Internal so
  /// tests can hold the real output shapes.
  ///
  /// `ended=` is tab-preceded in the ls line (`…\tcmd=…\tended=<ts>\texit_code=<n>`) and
  /// printed only for a completed task — a live task and an interactive shell never
  /// print it. Matching on the tab keeps a prompt or command that merely *contains* the
  /// text (a pasted goal, say) from counting as a completed task; the same is why the
  /// name is matched as a whole token, so `graphcode-A` is never found inside
  /// `graphcode-AB`'s line.
  ///
  /// Every row naming the session counts, in any order, and they aggregate
  /// conservatively: `.unknown` dominates, then `.alive`, and `.absent` only when no row
  /// says anything else. An `err=` row is `.absent` for exactly one error,
  /// `ConnectionRefused` (the daemon behind it is gone — macOS prints `cleaning up` for
  /// it and deletes the socket). Any other (`Timeout` while a busy daemon missed zmx's
  /// 1 s probe, `Unexpected`, …) is a session zmx could not get an answer out of, which
  /// is not evidence that it is gone: `.unknown`.
  static func parseSessionTaskState(lsOutput: String, sessionName: String) -> SessionTaskState {
    var unknown = false
    var alive = false
    var exited: SessionTaskState?
    for line in lsOutput.split(separator: "\n") {
      guard line.split(whereSeparator: \.isWhitespace).contains("name=\(sessionName)")
      else { continue }
      if let error = errorField(of: line) {
        if error != deadDaemonError { unknown = true }
        continue
      }
      guard line.range(of: "\tended=") != nil || line.range(of: "\texit_code=") != nil else {
        alive = true
        continue
      }
      var exitCode: Int?
      if let range = line.range(of: "\texit_code=") {
        let digits = line[range.upperBound...].prefix { $0.isNumber }
        exitCode = Int(digits)
      }
      exited = exited ?? .exited(exitCode: exitCode)
    }
    if unknown { return .unknown }
    if alive { return .alive }
    return exited ?? .absent
  }

  /// The one `err=` value `zmx ls` prints for a daemon that is definitively gone.
  static let deadDaemonError = "ConnectionRefused"

  /// The value of a row's tab-preceded `err=` field. The tab matters: a command line
  /// that merely contains `err=` is not an error row.
  static func errorField(of line: Substring) -> String? {
    line.split(separator: "\t", omittingEmptySubsequences: false).dropFirst()
      .first { $0.hasPrefix("err=") }
      .map { String($0.dropFirst("err=".count)).trimmingCharacters(in: .whitespaces) }
  }

  /// The shell-level form of the same judgement `sessionTaskState` makes — the check
  /// half of every create-only ensure (`atomicCheckOrRun`, the remote ensure, the
  /// remote send's gate). `zmx get <name>` exits 0 for a husk, so a check keyed on it
  /// believed every dead session alive and nothing could ever be woken (#215); the ls
  /// pipeline exits 0 only when the session is listed *and* its task has not ended.
  /// The name token is matched tab-terminated, the field order `zmx ls` prints, so a
  /// prefix of another session's name cannot pass.
  static func aliveCheckCommand(zmxPath: String, forNode node: LoopNode) -> String {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    return daemonReadyCheckCommand(
      zmxPath: zmxPath, sessionName: name,
      agent: readinessAgent(forNode: node))
  }

  /// `agent` is a `CLISessionBackendKind.rawValue`, the same value the daemon's ensure
  /// stamps (`agentLabelCommand`) — one source for the write and the read, so a backend
  /// whose binary is named differently from its case (`claudeCode` → `claude`) cannot
  /// make the two halves disagree.
  public static func daemonReadyCheckCommand(
    zmxPath: String, sessionName: String, agent: String?
  ) -> String {
    let name = RemoteProjectLocation.shellQuoted("name=\(sessionName)\t")
    var command =
      RemoteProjectLocation.shellQuoted(zmxPath)
      + " ls 2>/dev/null | grep -v -e $'\\tended=' -e $'\\terr=' | grep -q " + name
    if let agent {
      // The label graphcode writes (`agentLabelCommand`), not the process's own command
      // line: `zmx ls` never shows a `cmd=` for a `zmx run` session, so the grep this
      // replaced could not match however long it waited (issue #272).
      // Anchored on the label's own end — a tab, or the end of the line when it is the
      // last label zmx printed. Unanchored, `agent=codexFoo` would satisfy a Codex gate;
      // no backend's rawValue is a prefix of another today, which makes this a trap for
      // whoever adds the one that is, not a live bug.
      command +=
        " && " + RemoteProjectLocation.shellQuoted(zmxPath)
        + " ls 2>/dev/null | grep -v -e $'\\tended=' -e $'\\terr=' | grep -qE "
        + RemoteProjectLocation.shellQuoted(
          "name=\(sessionName)\t.*\t\(Self.agentLabelKey)=\(agent)(\t|$)")
    }
    return command
  }

  /// `logFragment` names the branch in the dial log the way every other launch decision
  /// does — a pane that waited and one that launched have to be told apart afterwards,
  /// and waiting used to be the silent one.
  public static func waitingAttachCommand(
    zmxPath: String, sessionName: String, agent: String?, logFragment: String? = nil
  ) -> [String] {
    let check = daemonReadyCheckCommand(
      zmxPath: zmxPath, sessionName: sessionName, agent: agent)
    let attach =
      RemoteProjectLocation.shellQuoted(zmxPath)
      + " attach " + RemoteProjectLocation.shellQuoted(sessionName)
    // The cap is for a session the daemon never creates — a launch that failed, a loop
    // deleted mid-wait. Unbounded, the pane polls `zmx ls` twenty times a second
    // forever; bounded, it says so and gives up after a minute.
    let script =
      (logFragment.map { "\($0); " } ?? "")
      + "tries=0; until \(check); do tries=$((tries+1)); "
      + "if [ \"$tries\" -ge 600 ]; then "
      + "echo \"graphcode: '\(sessionName)' never became ready to attach\"; exit 1; fi; "
      + "sleep 0.1; done; exec \(attach)"
    return [ZshLocator.executablePath, "-i", "-l", "-c", script]
  }

  public static func startResult(
    _ node: LoopNode, projectPath: String? = nil
  ) async -> Result<CLISessionStartOutcome, CLISessionError> {
    // Nod is given its first message by the app, over its own socket.
    guard projectPath == nil, node.loopType == .sketch, node.backend != .nod else {
      return await startResult(node, projectPath: projectPath, firstMessage: nil)
    }
    let message = FirstMessage(chat: node.id)
    let result = await startResult(node, projectPath: nil, firstMessage: message)
    if case .success = result, !message.isWaiting { message.arrived() }
    return result
  }

  private static func startResult(
    _ node: LoopNode, projectPath: String?, firstMessage: FirstMessage?
  ) async -> Result<CLISessionStartOutcome, CLISessionError> {
    guard ZmxLocator.isInstalled else {
      return .failure(.unavailable("zmx is not installed"))
    }
    if RemoteDaemons.isServing {
      do {
        _ = try ZshLocator.requireExecutablePath()
      } catch {
        return .failure(.unavailable(error.localizedDescription))
      }
    }
    // A session zmx could not get an answer out of is neither adopted nor launched into,
    // and nothing below may kill it: it is reported, and the next ensure asks again.
    let couldNotTell = CLISessionError.failed(
      "zmx could not tell whether the session is running; not launching or ending it "
        + "(\(SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName))")
    switch startGate(for: await lifecycleState(node, projectPath: projectPath)) {
    case .attach:
      guard await firstMessage?.isLeftBehind() == true else { return .success(.attached) }
      await kill(node, projectPath: projectPath)
    case .refuse: return .failure(couldNotTell)
    case .launch: break
    }
    var spawnedProcess: Process?
    let opensBare =
      node.backend != .nod && (node.sessionPrompt == nil || node.sessionPrompt?.isEmpty == true)
    if opensBare {
      let outcome = await start(
        node, projectPath: projectPath, resumeOnly: true, isPatient: false)
      let isAlive = await lifecycleState(node, projectPath: projectPath) == .alive
      // Not the cleanup below: it forgets the conversation, which another try may still open.
      if let result = resumed(outcome, isAlive: isAlive) { return result }
    }
    if opensBare {
      firstMessage?.giveBack()
      guard let executable = node.backend.executableName,
        let quiet = quietArguments(
          forNode: node, resuming: nil, projectPath: projectPath,
          firstMessage: firstMessage?.isWaiting == true ? firstMessage : nil)
      else {
        return .failure(.unavailable("backend has no executable"))
      }
      let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
      #if os(Windows)
        do {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: ZmxLocator.binaryURL.path)
          process.arguments = ["--daemon", name, executable]
          if let directory = workingDirectory(forNode: node, projectPath: projectPath) {
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
          }
          try process.run()
          spawnedProcess = process
        } catch {
          return .failure(.failed("zmx daemon launch failed: \(error)"))
        }
      #else
        let directory = workingDirectory(forNode: node, projectPath: projectPath)
        switch node.backend {
        case .claudeCode: directory.map { ClaudeCodeTrust.ensureTrusted(directory: $0) }
        case .copilotCLI: directory.map { CopilotTrust.ensureTrusted(directory: $0) }
        default: break
        }
        await atomicCheckOrRun(
          sessionName: name, agent: readinessAgent(forNode: node), runArguments: quiet,
          zmxPath: ZmxLocator.binaryURL.path, workingDirectory: directory,
          stampCommand: agentLabelCommand(zmxPath: ZmxLocator.binaryURL.path, forNode: node))
      #endif
    } else {
      await start(node, projectPath: projectPath)
    }
    for delay in [100, 200, 400, 800, 1200] {
      try? await Task.sleep(for: .milliseconds(delay))
      switch await lifecycleState(node, projectPath: projectPath) {
      case .alive:
        spawnedProcess = nil
        return .success(.started)
      case .unknown: return .failure(couldNotTell)
      case .absent, .exited: break
      }
    }
    // The cleanup below kills, so it needs a definite answer first.
    if await lifecycleState(node, projectPath: projectPath) == .unknown {
      return .failure(couldNotTell)
    }
    if let spawnedProcess {
      if spawnedProcess.isRunning { spawnedProcess.terminate() }
      spawnedProcess.waitUntilExit()
    }
    await kill(node, projectPath: projectPath)
    for delay in [100, 200, 400] {
      if await lifecycleState(node, projectPath: projectPath) == .alive {
        await kill(node, projectPath: projectPath)
      }
      try? await Task.sleep(for: .milliseconds(delay))
    }
    switch await lifecycleState(node, projectPath: projectPath) {
    case .alive: return .failure(.failed("zmx session appeared after startup timeout"))
    case .unknown: return .failure(couldNotTell)
    case .absent, .exited: break
    }
    firstMessage?.giveBack()
    return .failure(
      .failed(
        "zmx session did not become live "
          + "(\(SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName))"))
  }

  public static func terminateResult(
    _ node: LoopNode, projectPath: String? = nil
  ) async -> Result<Void, CLISessionError> {
    // `unknown` is not "gone": reporting success here would drop the stored conversation
    // id and tell the caller the session no longer exists while it may be running.
    switch terminateGate(for: await lifecycleState(node, projectPath: projectPath)) {
    case .alreadyGone:
      SessionIDStore.remove(forNodeID: node.id)
      return .success(())
    case .refuse:
      return .failure(.failed("zmx could not tell whether the session is running; not ended"))
    case .kill:
      break
    }
    await kill(node, projectPath: projectPath)
    switch await lifecycleState(node, projectPath: projectPath) {
    case .absent, .exited: return .success(())
    case .alive: return .failure(.failed("zmx session remained after terminate"))
    case .unknown:
      return .failure(.failed("zmx could not confirm the session ended after terminate"))
    }
  }

  /// Nil when there is no conversation, and only then may an empty session take its place.
  static func resumed(
    _ outcome: StartOutcome, isAlive: Bool
  ) -> Result<CLISessionStartOutcome, CLISessionError>? {
    if isAlive { return .success(.started) }
    if outcome == .nothingToResume { return nil }
    return .failure(.failed("the conversation could not be opened now; it is kept"))
  }

  enum StartGate: Equatable {
    case attach
    case launch
    case refuse
  }

  /// What `startResult` does for a session in this state: adopt a live one, launch only
  /// for one that is definitely not there, and refuse — launching or killing nothing — for
  /// one `zmx` could not get an answer out of.
  static func startGate(for state: SessionTaskState) -> StartGate {
    switch state {
    case .alive: return .attach
    case .absent, .exited: return .launch
    case .unknown: return .refuse
    }
  }

  enum TerminateGate: Equatable {
    case alreadyGone
    case kill
    case refuse
  }

  /// What `terminateResult` does: a session shown to be gone is success (and its banked
  /// conversation id is dropped); a live one is killed; an unknown one is neither reported
  /// gone nor killed blind.
  static func terminateGate(for state: SessionTaskState) -> TerminateGate {
    switch state {
    case .absent, .exited: return .alreadyGone
    case .alive: return .kill
    case .unknown: return .refuse
    }
  }

  /// A fresh answer for the lifecycle decisions (start, end, confirm): the local listing's
  /// four-way state, or — for a remote project, whose session only ssh can ask — the
  /// existing presence probe's yes/no.
  private static func lifecycleState(
    _ node: LoopNode, projectPath: String?
  ) async -> SessionTaskState {
    if let projectPath, RemoteProjectLocation.parse(projectPath: projectPath) != nil {
      return await sessionExists(node, projectPath: projectPath, fresh: true) ? .alive : .absent
    }
    return await sessionTaskState(node, fresh: true)
  }

  /// The quick-chat sessions that are live. A session `zmx` could not get an answer out of
  /// is left out, which is the safe side for its one caller: it is not listed as an orphan,
  /// so it is not killed, and the next round asks again. The note of a session that is
  /// certainly gone is forgotten, so that it does not cost a listing each time.
  public static func enumerateSessionIDs() async -> [UUID] {
    guard ZmxLocator.isInstalled else { return [] }
    return await liveSessions(
      among: QuickChatSessionRegistry.ids(), forget: QuickChatSessionRegistry.remove,
      listing: { await SessionListing.shared.listing(fresh: true) })
  }

  /// A note is written once its session runs, so a listing begun after the notes were read
  /// has every one of them that lives.
  static func liveSessions(
    among noted: [UUID], forget: (UUID) -> Void, listing: () async -> ZmxResult?
  ) async -> [UUID] {
    guard !noted.isEmpty else { return [] }
    let result = await listing()
    return noted.filter { id in
      switch sessionTaskState(
        lsStatus: result?.status, lsOutput: result?.output ?? "",
        sessionName: SurfaceRef(id: id, launchesClaudeCode: true).zmxSessionName)
      {
      case .alive: return true
      case .absent: forget(id)
      case .exited, .unknown: break
      }
      return false
    }
  }

  /// Kills the session behind an id that isn't a graph node — a quick chat, or a plain
  /// shell pane the human closed. Public because both are app-owned: no daemon deletes
  /// their sessions for them, the way `GraphStore` does when a loop is deleted.
  /// `projectPath` routes a remote project's session to the kill that runs on its host;
  /// a shell surface has no session id banked for it, so the bookkeeping `kill` does
  /// alongside is all no-ops for it.
  public static func killSession(id: UUID, projectPath: String? = nil) async {
    await kill(LoopNode(id: id, title: ""), projectPath: projectPath)
  }

  static func kill(_ node: LoopNode, projectPath: String? = nil) async {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      guard executable(forNode: node, projectPath: projectPath) != nil else { return }
      await killRemote(node, at: remote)
      return
    }
    await LaunchesInFlight.shared.noteEnding(node.id)
    SessionIDStore.remove(forNodeID: node.id)
    // The next session is a new one and has had no opening pass of its own
    // (`kickOffFirstPass`).
    if let projectPath {
      NodeMemory.clearFirstPass(projectPath: projectPath, nodeID: node.id)
    }
    guard ZmxLocator.isInstalled else { return }
    // Condemned *before* the first attempt: the caller usually drops the graph node —
    // the only other handle on this session — right after this, and a kill that misses
    // with no record leaks a PTY until reboot (#196). The name is absolved only once
    // a successful `zmx ls` confirms the session gone; anything less is reaped later.
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    await CondemnedSessions.shared.condemn(name)
    if await killConfirmingDeath(sessionNamed: name) {
      await CondemnedSessions.shared.absolve(name)
    }
  }

  /// `kill` for a session that is coming straight back: the same confirmed `zmx kill`,
  /// minus everything that makes a kill final. The banked session id stays, so the
  /// relaunch resumes the transcript; the first-pass record stays, so the loop is not
  /// briefed as new; and the name is not condemned, because the reaper would otherwise
  /// take out the very session this brings back. `false` when the old session would not
  /// die — relaunching on top of it is how two agents end up on one name.
  ///
  /// The relaunch is `start`, detached: the ensure a reboot runs, resume-or-fresh with
  /// the same husk check, and it settles for seconds a caller need not wait on. An attended
  /// loop resumes when a human opens it, exactly as after a reboot. Except Nod's: its chat
  /// has no terminal whose attach would start it, so it is resumed here, and never launched
  /// afresh, which would send its first message again.
  static func restart(_ node: LoopNode, projectPath: String? = nil) async -> Bool {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      guard await runRemoteRetrying(remoteKillInvocation(forNode: node, at: remote)) else {
        return false
      }
      DialLog.record(session: name, dial: "restart", event: "killed")
      if node.runsUnattended {
        Task.detached { await startRemote(node, at: remote) }
      }
      return true
    }
    guard ZmxLocator.isInstalled else { return false }
    await LaunchesInFlight.shared.noteEnding(node.id)
    guard await killConfirmingDeath(sessionNamed: name) else { return false }
    DialLog.record(session: name, dial: "restart", event: "killed")
    if node.runsUnattended {
      Task.detached { await start(node, projectPath: projectPath) }
    } else if node.backend == .nod {
      Task.detached { await start(node, projectPath: projectPath, resumeOnly: true) }
    }
    return true
  }

  /// Ends a resolved loop's session for good while keeping what resuming needs: the
  /// banked session id and the first-pass record, as `restart` keeps them — so opening
  /// the loop later picks the conversation back up. `false` when the session would not die.
  static func endKeepingTranscript(_ node: LoopNode, projectPath: String? = nil) async -> Bool {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      guard await runRemoteRetrying(remoteKillInvocation(forNode: node, at: remote)) else {
        return false
      }
      DialLog.record(session: name, dial: "resolved", event: "ended")
      return true
    }
    guard ZmxLocator.isInstalled else { return false }
    await LaunchesInFlight.shared.noteEnding(node.id)
    guard await killConfirmingDeath(sessionNamed: name) else { return false }
    DialLog.record(session: name, dial: "resolved", event: "ended")
    return true
  }

  /// How many terminals are attached to a node's session, or `nil` when that cannot be
  /// told — a remote project, or `zmx` not answering.
  static func attachedClients(_ node: LoopNode, projectPath: String? = nil) async -> Int? {
    if let projectPath, RemoteProjectLocation.parse(projectPath: projectPath) != nil {
      return nil
    }
    guard ZmxLocator.isInstalled, let result = await SessionListing.shared.listing(),
      result.status == 0
    else {
      return nil
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    for line in result.output.split(separator: "\n") {
      let fields = line.split(whereSeparator: \.isWhitespace)
      guard fields.contains("name=\(name)") else { continue }
      return fields.first { $0.hasPrefix("clients=") }
        .flatMap { Int($0.dropFirst("clients=".count)) }
    }
    return nil
  }

  /// Brings a node's session back: the banked conversation when there is one, a fresh
  /// launch on the node's own prompt otherwise. Returns whether an earlier conversation
  /// was resumed — a fresh launch already opened with the prompt, a resume did not.
  static func resume(_ node: LoopNode, projectPath: String? = nil) async -> Bool {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      await startRemote(node, at: remote)
      return true
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    var hadConversation = SessionIDStore.load(forNodeID: node.id) != nil
    if !hadConversation, node.backend == .copilotCLI {
      hadConversation = await CopilotSessionLog.settledDirectory(forSessionNamed: name) != nil
    }
    await start(node, projectPath: projectPath)
    return hadConversation
      && (node.backend == .copilotCLI || SessionIDStore.load(forNodeID: node.id) != nil)
  }

  /// `zmx kill`, then proof: `zmx kill` exits 0 whether or not anything died, and
  /// `zmx get` exits 1 both for absence and for a timeout against a live busy session.
  /// A successful `zmx ls` that contains no row for the name is the only unambiguous
  /// confirmation. Retried a few times — three misses in a row means something
  /// structural, which is what the condemned list's later reap is for.
  static func killConfirmingDeath(
    sessionNamed name: String, zmx: URL = ZmxLocator.binaryURL,
    environment: [String: String]? = nil
  ) async -> Bool {
    for attempt in 1...killAttempts {
      guard
        await runCollectingOutput(zmx, ["kill", name], extraEnvironment: environment) != nil
      else { return false }
      await SessionListing.shared.noteChanged()
      if await sessionNamedState(name, zmx: zmx, environment: environment) == .absent {
        return true
      }
      if attempt < killAttempts {
        try? await Task.sleep(for: .seconds(killRetrySeconds))
      }
    }
    #if !os(Windows)
      // `zmx kill` ends nothing it has no socket for, and says nothing about it.
      if await sessionNamedState(name, zmx: zmx, environment: environment) == .unknown {
        _ = await runCollectingOutput(
          URL(fileURLWithPath: "/bin/sh"),
          ["-c", LostSessionGuard.script, "gc", "recover", name, zmx.path],
          extraEnvironment: environment)
        await SessionListing.shared.noteChanged()
      }
    #endif
    return await sessionNamedState(name, zmx: zmx, environment: environment) == .absent
  }

  static let killAttempts = 3
  static let killRetrySeconds: TimeInterval = 0.5

  /// Retries every recorded kill until each session is confirmed gone — the backstop
  /// for a kill the delete itself could not land: run at daemon startup (a delete whose
  /// daemon died mid-kill) and on a timer (a `zmx` that answered in error). A tick with
  /// nothing condemned costs one file read and no processes.
  public static func reapCondemnedSessions() async {
    guard ZmxLocator.isInstalled else { return }
    for name in await CondemnedSessions.shared.names() {
      if await killConfirmingDeath(sessionNamed: name) {
        await CondemnedSessions.shared.absolve(name)
      }
    }
  }

  /// Whether the node's local session is alive and not a husk — the ensure's own
  /// create-or-run check (`aliveCheckCommand`), asked on its own. A remote session
  /// answers `false`: its liveness is read through presence over ssh (`GraphStore`).
  ///
  /// `false` is **not** "gone": a session zmx could not get an answer out of is also
  /// `false` here. A caller that would launch, kill, resolve or forget on a `false` must
  /// ask `sessionLiveness` instead and handle `.unknown` itself.
  static func isSessionAlive(_ node: LoopNode, projectPath: String? = nil) async -> Bool {
    await sessionLiveness(node, projectPath: projectPath) == .live
  }

  /// The three-way answer behind `isSessionAlive`: `.live` (a running task), `.absent`
  /// (no session, or its task ended — a husk), or `.unknown` (zmx could not be asked, or
  /// could not get an answer out of the session). Only `.absent` is evidence the session
  /// is gone; `.unknown` must never launch, kill, resolve, prune or forget anything.
  ///
  /// A remote session answers `.absent`, exactly as `isSessionAlive` answered `false`:
  /// its liveness is read through presence over ssh.
  static func sessionLiveness(
    _ node: LoopNode, projectPath: String? = nil
  ) async -> SessionLiveness {
    if let projectPath, RemoteProjectLocation.parse(projectPath: projectPath) != nil {
      return .absent
    }
    guard ZmxLocator.isInstalled else { return .absent }
    // Fresh both ways: a "no" decides whether a pane closing resolves the loop, and a
    // "yes" tells a sender their message to a finished loop will be typed in. The shared
    // listing can predate the session starting, or its task ending.
    let result = await SessionListing.shared.listing(fresh: true)
    return sessionLiveness(
      lsStatus: result?.status, lsOutput: result?.output ?? "",
      sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName)
  }

  /// `sessionLiveness` over a listing that may never have run. Internal so tests can hold
  /// the real output shapes without a zmx.
  static func sessionLiveness(lsStatus: Int32?, lsOutput: String, sessionName: String)
    -> SessionLiveness
  {
    switch sessionTaskState(lsStatus: lsStatus, lsOutput: lsOutput, sessionName: sessionName) {
    case .alive: return .live
    case .absent, .exited: return .absent
    case .unknown: return .unknown
    }
  }

  private enum SessionNamedState {
    case present
    case absent
    case unknown
  }

  /// A listing of its own rather than the shared one: this is a kill's confirmation, and
  /// only a listing taken after the kill can confirm it. A row for a daemon that refused
  /// the connection is as gone as no row (zmx on Windows leaves it behind forever); a row
  /// zmx could not get an answer out of is not confirmation of anything.
  private static func sessionNamedState(
    _ name: String, zmx: URL = ZmxLocator.binaryURL, environment: [String: String]? = nil
  ) async -> SessionNamedState {
    guard let result = await listSessions(zmx: zmx, environment: environment), result.status == 0
    else { return .unknown }
    switch parseSessionTaskState(lsOutput: result.output, sessionName: name) {
    case .absent: return .absent
    case .alive, .exited: return .present
    case .unknown: return .unknown
    }
  }
  struct ZmxResult: Equatable, Sendable {
    let status: Int32
    let output: String
  }

  /// Kill and confirmation must still work on a machine that has exhausted its PTYs,
  /// so these one-shot commands use pipes rather than `PTYProcessSession`.
  static func runZmx(_ arguments: [String]) async -> ZmxResult? {
    await runCollectingOutput(ZmxLocator.binaryURL, arguments)
  }

  /// `zmx ls`, with a row for each session it does not show although its process lives. The
  /// processes are read first: a session made meanwhile is then only in the listing.
  static func listSessions(
    zmx: URL = ZmxLocator.binaryURL, environment: [String: String]? = nil
  ) async -> ZmxResult? {
    #if os(Windows)
      return await runCollectingOutput(zmx, ["ls"], extraEnvironment: environment)
    #else
      let living = await runCollectingOutput(
        URL(fileURLWithPath: "/bin/sh"),
        ["-c", LostSessionGuard.script, "gc", "all", SurfaceRef.zmxSessionPrefix, zmx.path],
        extraEnvironment: environment)
      guard
        let listing = await runCollectingOutput(zmx, ["ls"], extraEnvironment: environment)
      else { return nil }
      guard listing.status == 0, let living, living.status == 0 else { return listing }
      return ZmxResult(
        status: 0,
        output: LostSessionGuard.listing(
          listing.output,
          addingLost: living.output.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix(SurfaceRef.zmxSessionPrefix) }))
    #endif
  }

  /// Windows environment names are case-insensitive, so an inherited key that differs from an
  /// injected one only by case is removed first; otherwise the child could see either.
  static func mergedEnvironment(
    _ base: [String: String], adding extra: [String: String]
  ) -> [String: String] {
    var merged = base
    for key in extra.keys {
      #if os(Windows)
        for existing in merged.keys where existing.caseInsensitiveCompare(key) == .orderedSame {
          merged.removeValue(forKey: existing)
        }
      #endif
      merged[key] = extra[key]
    }
    return merged
  }

  /// Runs a process to its exit and returns its status and stdout, without parking a
  /// cooperative-pool thread on either. `readDataToEndOfFile` and `waitUntilExit` both
  /// block their thread, and with every presence read and send doing it at once on a
  /// starved machine they held the daemon's pool for as long as `zmx` took to answer.
  /// The read runs on a GCD thread and the exit arrives through `terminationHandler`,
  /// set before `run` so it cannot be missed; the two are joined, not sequenced,
  /// because reading only after the exit deadlocks a child that filled the pipe.
  static func runCollectingOutput(
    _ executable: URL, _ arguments: [String], extraEnvironment: [String: String]? = nil
  ) async -> ZmxResult? {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    if let extraEnvironment {
      process.environment = mergedEnvironment(
        ProcessInfo.processInfo.environment, adding: extraEnvironment)
    }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = DiscardedStream.handle()
    process.standardInput = FileHandle.nullDevice
    let group = DispatchGroup()
    let collected = CollectedOutput()
    group.enter()
    process.terminationHandler = { _ in group.leave() }
    do { try process.runWithOpenSignals() } catch {
      process.terminationHandler = nil
      return nil
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      collected.data = output.fileHandleForReading.readDataToEndOfFile()
      try? output.fileHandleForReading.close()
      group.leave()
    }
    return await withCheckedContinuation { continuation in
      group.notify(queue: .global(qos: .utility)) {
        continuation.resume(
          returning: ZmxResult(
            status: process.terminationStatus,
            output: String(data: collected.data, encoding: .utf8) ?? ""))
      }
    }
  }

  /// The reader thread's result; the group orders the write before the read.
  private final class CollectedOutput: @unchecked Sendable {
    var data = Data()
  }

  /// `zmx get <name>` exits 0 when the session exists and 1 when it doesn't — raw
  /// existence, which a husk (a session whose task has ended, its wrapper shell still
  /// at the prompt) passes. That is the right answer only for "is there a session
  /// record to interrogate"; every gate that decides whether a keystroke can reach an
  /// agent — sends, presence, the create-only ensures — now asks `sessionTaskState` or
  /// `aliveCheckCommand` instead, which treat an ended task as what it is (issue #215).
  static func existenceCheckArguments(forNode node: LoopNode) -> [String] {
    ["get", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName]
  }

  /// Where `arguments(forNode:)` records a prompt it moved to a file, for a remote launch
  /// that has to put the file on the host before the pointer at it means anything.
  final class ShedPromptReport {
    /// The `~/`-relative path the pointer names, set only for a remote project.
    var remotePath: String?
    /// The bytes that path must hold — the same text written to the local copy.
    var text: String?
  }

  /// The `zmx` argv for a node, or `nil` when there's no prompt to run.
  ///
  /// `zmx run <name> -d <cmd…>` creates the session if it doesn't exist and runs `cmd`
  /// detached. Note `-d` follows the *name*: `zmx run -d <name>` creates a session
  /// literally called `-d`.
  ///
  /// The prompt is passed as its own argument and needs no quoting or staging from us:
  /// `zmx` shell-quotes every argument before typing the command into the session's shell
  /// (`util.shellQuote`, a standard shlex-style single-quote escape), so it reaches
  /// `claude` as exactly one word no matter what quotes, `$(…)`, or `;` it contains.
  ///
  /// `shedPrompt` is how a *remote* caller learns that the argv it just got is a pointer
  /// rather than a prompt, and what has to be on the host for it to mean anything. A
  /// mutable box rather than a richer return type because the shed branch returns from
  /// half a dozen places and only two of them are pointered; every other caller passes
  /// nothing and is unaffected.
  static func arguments(
    forNode node: LoopNode, projectPath: String? = nil,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load(),
    shedPrompt: ShedPromptReport? = nil
  ) -> [String]? {
    let prompt: String
    if let opening = node.sessionPrompt(forProjectPath: projectPath), !opening.isEmpty {
      prompt = opening
    } else {
      if node.backend == .nod {
        return nodRunArguments(forNode: node, projectPath: projectPath, settings: settings)
      }
      #if os(Windows)
        // Windows panes only attach; even an empty Main loop needs a daemon launch.
        guard node.loopType == .sketch else { return nil }
        prompt = ""
      #else
        return nil
      #endif
    }
    // A backend graphcode can't launch has no argv. `canHost` already refuses to create
    // such a node, so this is the belt to that braces — but silently starting the wrong
    // agent is the failure it exists to prevent, so it's worth both.
    guard let executable = executable(forNode: node, projectPath: projectPath) else {
      return nil
    }
    let nodPrefix = nodArguments(forNode: node, projectPath: projectPath, settings: settings)
    let nodContext =
      node.backend == .nod ? nodStart(forNode: node, settings: settings).context : nil
    // CR/LF are the one thing quoting can't save us from: zmx terminates the command it
    // types with `\r`, and the PTY's line discipline would accept the line early at an
    // embedded one, truncating the prompt. Prompts come from a single-line text field, so
    // this only ever fires on a paste.
    let singleLine =
      Self.startsDirectly(
        node.backend, isRemote: projectPath.flatMap(RemoteProjectLocation.parse) != nil)
      ? prompt : Self.flattened(prompt)
    // What the session is told about the graph it belongs to, so a loop can fan work out
    // into more loops when the work genuinely calls for it (`SessionBriefing`). Written to
    // a file and passed by *path*: the prose itself is far longer than a typed command
    // line can carry — see `SessionBriefing` for the failure that taught us so.
    // Read per launch, not cached: changing a setting in the app then applies to the very
    // next loop the daemon starts, with nothing to restart.
    //
    // A remote project's session gets the same briefing at a *remote* path: the ensure
    // dial delivers the file there (`remoteDeliveryScript`) and the forwarded socket
    // (`RemoteSocketForwarder`) makes the CLI it describes actually work from that host.
    let remote = projectPath.flatMap { RemoteProjectLocation.parse(projectPath: $0) }
    let briefingPath: String?
    if settings.briefsSessionsAboutTheGraph, let projectPath {
      briefingPath =
        remote == nil
        ? SessionBriefing.write(projectPath: projectPath)?.path
        : SessionBriefing.text(projectPath: projectPath)
          .map { _ in RemoteGraphAccess.briefingPath(forProjectPath: projectPath) }
    } else {
      briefingPath = nil
    }
    // The node's wake digest (`NodeMemory`): what previous passes learned, budgeted,
    // delivered by path for the same MAX_CANON reason as the briefing. `nil` on a first
    // launch (no memory yet). Pointed at from the *prompt* rather than the shared
    // per-project briefing file, because two nodes launching concurrently rewrite that
    // same AGENTS.md — per-node content there would race. The digest is always written
    // locally — the log lives on this machine either way — and a remote session is
    // pointed at the copy the ensure dial delivers to its own home directory. That
    // delivered copy is what makes a message staged to a sleeping remote loop actually
    // reach it at its next wake.
    let wakeFile =
      projectPath != nil
      ? NodeMemory.writeWakeDigest(
        projectPath: projectPath ?? "", nodeID: node.id,
        mailroomEnabled: settings.mailroomEnabled)
      : nil
    let wakePath: String?
    if let projectPath, remote != nil {
      wakePath =
        wakeFile != nil
        ? RemoteGraphAccess.wakePath(forProjectPath: projectPath, nodeID: node.id) : nil
    } else {
      wakePath = wakeFile?.path
    }
    let promptWithMemory =
      wakePath.map {
        SessionPrompt.composed(preamble: NodeMemory.wakePointer(toDigestAt: $0), prompt: singleLine)
      } ?? singleLine
    // Both the executable and the shape of its arguments come from the node's backend —
    // `claude` takes its prompt positionally and its briefing via `--append-system-prompt`,
    // `copilot` takes both together as `--interactive <prompt>`. Model tier is applied
    // here rather than baked into the prompt: it's the orchestrator's scheduling decision
    // (docs/05-orchestrator.md#responsibilities item 7).
    let tier = node.effectiveModelTier(autoSelecting: settings.autoSelectsModel)
    // The wake digest's directory joins the granted paths: Copilot and Codex verify
    // file access, and a pointer at a file the session is denied reads as the agent
    // ignoring its instructions — the same failure the briefing's `--add-dir` exists
    // to prevent. Claude Code ignores workspace paths, so this costs the others two
    // argv entries and Claude nothing.
    let wakeDirectory: String?
    if let projectPath, remote != nil {
      wakeDirectory =
        wakePath != nil
        ? RemoteGraphAccess.memoryDirectory(forProjectPath: projectPath, nodeID: node.id) : nil
    } else {
      wakeDirectory = wakeFile?.deletingLastPathComponent().path
    }
    let granted = Self.workspacePaths(forNode: node, projectPath: projectPath)
    let paths = granted + (wakeDirectory.map { granted.contains($0) ? [] : [$0] } ?? [])
    // The hooks that make the session report what it is doing (`PresenceHooks`). For a
    // remote project the file can't come from here — it is written *on the remote host*
    // by the ensure script (`remoteEnsureInvocation`) and referenced as a `$HOME` path
    // only the remote shell can mint, via `scriptSuffix` below.
    let hooksFile = remote == nil ? PresenceHooks.write(forBackend: node.backend) : nil
    let reportingPath =
      remote != nil ? "zmx" : (ZmxLocator.isInstalled ? ZmxLocator.binaryURL.path : nil)
    let sessionsDirectory =
      remote != nil ? PresenceHooks.remoteSessionsExpression : nil
    let remoteEnvironmentPath =
      remote != nil && node.backend == .openCode
      ? PresenceHooks.remoteOpenCodeConfigPath : nil
    let remoteHooksSuffix = Self.remoteHooksSuffix(
      forBackend: node.backend, isRemote: remote != nil)
    let arguments =
      nodPrefix
      + node.backend.launchArguments(
        prompt: promptWithMemory, tier: tier, briefingPath: briefingPath,
        settings: settings,
        workspacePaths: paths,
        hooksFile: hooksFile,
        sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
        zmxPath: reportingPath,
        sessionsDirectory: sessionsDirectory,
        displayName: SessionNaming.displayName(forTitle: node.title),
        trustedFolders: Self.trustedFolders(forNode: node, projectPath: projectPath))
    let command =
      [
        "run", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "-d",
      ]
      + Self.sessionInvocation(
        of: executable, arguments: arguments,
        environment: Self.environment(
          forBackend: node.backend, briefingPath: briefingPath, hooksFile: hooksFile,
          remoteHooksPath: remoteEnvironmentPath, nodeID: node.id, projectPath: projectPath,
          displayName: SessionNaming.displayName(forTitle: node.title), nodContext: nodContext),
        scriptSuffix: remoteHooksSuffix, backend: node.backend, isRemote: remote != nil)

    // `zmx` types this command into the session's shell, and a tty in canonical mode
    // discards everything past `MAX_CANON` (1024 bytes on macOS). Overrunning it does not
    // fail loudly: the tail is dropped mid-argument and the shell waits forever at a
    // continuation prompt for a quote that was eaten (issue #57: a multi-KB goal was eaten
    // mid-word, and the node read `running` while no backend process ever existed).
    //
    // Shedding moves the prompt before it drops the briefing. The prompt can travel in a
    // file behind a short pointer and lose nothing; the briefing is the one thing a
    // session cannot rediscover — shedding it first launched medium goals with no idea
    // they were in a graph while longer ones kept it (issue #345). The hooks always stay:
    // a loop that overran the line is exactly the one worth seeing the real state of.
    guard Self.fitsInATypedCommandLine(command) else {
      func shed(prompt: String, briefingPath: String?, extraPath: String?) -> [String] {
        let workspacePaths = paths + (extraPath.map { paths.contains($0) ? [] : [$0] } ?? [])
        let arguments =
          nodPrefix
          + node.backend.launchArguments(
            prompt: prompt, tier: tier, briefingPath: briefingPath, settings: settings,
            workspacePaths: workspacePaths,
            hooksFile: hooksFile,
            sessionName: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
            zmxPath: reportingPath,
            sessionsDirectory: sessionsDirectory,
            displayName: SessionNaming.displayName(forTitle: node.title),
            trustedFolders: Self.trustedFolders(forNode: node, projectPath: projectPath))
        return [
          "run", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "-d",
        ]
          + Self.sessionInvocation(
            of: executable, arguments: arguments,
            environment: Self.environment(
              forBackend: node.backend, briefingPath: briefingPath, hooksFile: hooksFile,
              remoteHooksPath: remoteEnvironmentPath, nodeID: node.id, projectPath: projectPath,
              displayName: SessionNaming.displayName(forTitle: node.title), nodContext: nodContext),
            scriptSuffix: remoteHooksSuffix, backend: node.backend, isRemote: remote != nil)
      }
      let unbriefedCommand = shed(prompt: promptWithMemory, briefingPath: nil, extraPath: nil)

      // The file carries the *unflattened* prompt — a file has no newline hazard, so a
      // pasted multi-line goal survives verbatim where the typed line had to collapse it.
      let filePrompt =
        wakePath.map {
          SessionPrompt.composed(preamble: NodeMemory.wakePointer(toDigestAt: $0), prompt: prompt)
        } ?? prompt
      guard let projectPath,
        let promptFile = NodeMemory.writePrompt(
          filePrompt, projectPath: projectPath, nodeID: node.id)
      else { return unbriefedCommand }
      let remotePromptPath =
        remote == nil
        ? nil : RemoteGraphAccess.promptPath(forProjectPath: projectPath, nodeID: node.id)
      let plainPointer = NodeMemory.promptPointer(
        toPromptAt: remotePromptPath ?? promptFile.path)
      // Called on the returns that type a pointer rather than the prompt itself — those,
      // and only those, leave a remote launch owing the host a file.
      func reportShedPrompt() {
        shedPrompt?.remotePath = remotePromptPath
        shedPrompt?.text = filePrompt
      }
      let directive = node.backend.capabilities.goalDirective
      let promptDirectory =
        remote == nil
        ? promptFile.deletingLastPathComponent().path
        : RemoteGraphAccess.memoryDirectory(forProjectPath: projectPath, nodeID: node.id)
      // Longest first: the goal's opening words help its evaluator, the directive is what
      // arms the goal at all, and the briefing outranks both (issue #345) — so the head
      // shrinks before the directive goes, and the directive goes before the briefing.
      let pointers =
        Self.pointerHeadLengths.map {
          Self.directiveLedPointer(
            plainPointer, prompt: singleLine, directive: directive, headLength: $0)
        } + [plainPointer]
      for pointer in pointers {
        let pointeredCommand = shed(
          prompt: pointer, briefingPath: briefingPath, extraPath: promptDirectory)
        if Self.fitsInATypedCommandLine(pointeredCommand) {
          reportShedPrompt()
          return pointeredCommand
        }
      }
      // Deep support-directory paths can push briefing plus pointer past the line even
      // now. Only then does the briefing go, keeping whichever prompt form is shorter.
      if Self.fitsInATypedCommandLine(unbriefedCommand) { return unbriefedCommand }
      let shortestLed = Self.directiveLedPointer(
        plainPointer, prompt: singleLine, directive: directive, headLength: 0)
      reportShedPrompt()
      return shed(prompt: shortestLed, briefingPath: nil, extraPath: promptDirectory)
    }
    return command
  }

  /// The typed pointer for a prompt that moved to a file, still opening with the backend's
  /// goal directive when the prompt did. `/goal` inside a file is prose: the session read
  /// its instructions and never armed the goal, so its backend recorded no verdict (#346).
  /// The start of the condition rides along — enough for the backend's evaluator, and for
  /// `GoalVerdictReader` to match the verdict to this goal.
  static func directiveLedPointer(
    _ pointer: String, prompt: String, directive: String?,
    headLength: Int = pointerHeadLengths[0]
  ) -> String {
    guard let directive, prompt.hasPrefix(directive + " ") else { return pointer }
    guard headLength > 0 else { return "\(directive) \(pointer)" }
    let condition = prompt.dropFirst(directive.count + 1)
    var head = String(condition.prefix(headLength))
    if condition.count > head.count, let space = head.lastIndex(of: " ") {
      head = String(head[..<space]) + "..."
    }
    return "\(directive) \(head) - \(pointer)"
  }

  /// The condition heads tried, longest first. 120 carries a goal summary's opening words
  /// past a `Done when:` prefix; 0 keeps only the directive, when the line has no more room.
  static let pointerHeadLengths = [120, 40, 0]

  /// `zmx run` argv that resumes an existing backend session instead of starting fresh.
  ///
  /// Used after a reboot: the zmx session is gone, but a persisted session ID lets the
  /// backend pick up where it left off. Falls back to `nil` when resume isn't possible
  /// (unsupported backend, or the executable isn't found).
  ///
  /// Remote projects go through here too, and the three things that differ from a local
  /// resume are the three `arguments(forNode:)` already branches on: no hooks *file* from
  /// this machine (the ensure dial writes one on the host and names it through
  /// `scriptSuffix`), no local `zmx` path to report to, and workspace paths as the remote
  /// host sees them. The `sessionID` a remote caller passes is
  /// `remoteResumeIDPlaceholder` rather than a literal — the ID lives in a file on the
  /// other machine, so only a shell there can read it (`remoteEnsureInvocation`).
  static func resumeArguments(
    forNode node: LoopNode, sessionID: String, projectPath: String? = nil,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load()
  ) -> [String]? {
    guard node.backend.supportsResume else { return nil }
    return quietArguments(
      forNode: node, resuming: sessionID, projectPath: projectPath, settings: settings)
  }

  /// A session with nothing said in it: the conversation `sessionID`, or a new one.
  static func quietArguments(
    forNode node: LoopNode, resuming sessionID: String?, projectPath: String? = nil,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load(), firstMessage: FirstMessage? = nil
  ) -> [String]? {
    guard let executable = executable(forNode: node, projectPath: projectPath) else {
      return nil
    }
    let remote = projectPath.flatMap { RemoteProjectLocation.parse(projectPath: $0) }
    let tier = node.effectiveModelTier(autoSelecting: settings.autoSelectsModel)
    let hooksFile = remote == nil ? PresenceHooks.write(forBackend: node.backend) : nil
    let reportingPath =
      remote != nil ? "zmx" : (ZmxLocator.isInstalled ? ZmxLocator.binaryURL.path : nil)
    let sessionsDirectory =
      remote != nil ? PresenceHooks.remoteSessionsExpression : nil
    let remoteEnvironmentPath =
      remote != nil && node.backend == .openCode
      ? PresenceHooks.remoteOpenCodeConfigPath : nil
    let remoteHooksSuffix = Self.remoteHooksSuffix(
      forBackend: node.backend, isRemote: remote != nil)
    // Copilot's `--name` and `--resume` are mutually exclusive: one creates a new
    // session, the other restores an existing one. A resume session drops `--name`
    // (by passing nil for sessionName) and uses `--resume` alone; the session's
    // name can be set afterward with `/rename` if needed.
    let sessionName: String? =
      node.backend == .copilotCLI && sessionID != nil
      ? nil : SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let resumeName = SessionNaming.resumeDisplayName(
      forTitle: node.title, nodeID: node.id, backend: node.backend, projectPath: projectPath)
    let resumeArgs =
      nodArguments(forNode: node, projectPath: projectPath, settings: settings, fresh: false)
      + node.backend.launchArguments(
        prompt: nil, tier: tier, settings: settings,
        workspacePaths: Self.workspacePaths(forNode: node, projectPath: projectPath),
        hooksFile: hooksFile,
        sessionName: sessionName,
        zmxPath: reportingPath,
        sessionsDirectory: sessionsDirectory,
        displayName: resumeName, resuming: sessionID != nil,
        trustedFolders: Self.trustedFolders(forNode: node, projectPath: projectPath))
      + (sessionID.map(node.backend.resumeArguments) ?? [])
    return [
      "run", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "-d",
    ]
      + Self.sessionInvocation(
        of: executable, arguments: resumeArgs,
        environment: Self.environment(
          forBackend: node.backend,
          briefingPath: Self.resumeBriefingPath(
            forBackend: node.backend, projectPath: projectPath, isRemote: remote != nil,
            settings: settings),
          hooksFile: hooksFile, remoteHooksPath: remoteEnvironmentPath, nodeID: node.id,
          projectPath: projectPath),
        scriptSuffix: remoteHooksSuffix, backend: node.backend, isRemote: remote != nil,
        firstMessage: firstMessage)
  }

  /// The binary a node's session runs: the backend's CLI by name, which its login shell
  /// finds on PATH, or Nod's runtime by absolute path (`NodRuntimeLocator`). Nod has no
  /// remote launch yet — the bundle it would run from is on this machine.
  static func executable(forNode node: LoopNode, projectPath: String?) -> String? {
    guard node.backend == .nod else { return node.backend.executableName }
    guard NodAvailability.placeRefusal(forProjectAt: projectPath) == nil else { return nil }
    return NodRuntimeLocator.binaryURL()?.path
  }

  /// `nodArguments` for a launch from here: the node's working directory, and its goal
  /// written where `--goal-file` points. Empty for every other backend. The lineage brief
  /// rides a fresh launch only — a resumed conversation already has what it inherited.
  /// A composite child is unattended like a timed loop: nobody is watching it to answer.
  static func nodArguments(
    forNode node: LoopNode, projectPath: String?, settings: GraphcodeSettings,
    fresh: Bool = true
  ) -> [String] {
    guard node.backend == .nod else { return [] }
    if !NodRuntimeLocator.isTestHost { NodRuntimeLocator.loadModelLists() }
    let start = nodStart(forNode: node, settings: settings)
    return node.backend.nodArguments(
      nodeID: node.id, loopType: node.loopType, settings: settings, start: start,
      missedPick: fresh ? settings.nod.missedPick(of: node, startingOn: start) : nil,
      workingDirectory: workingDirectory(forNode: node, projectPath: projectPath),
      goalFile: NodRuntimeLocator.writeGoal(of: node)?.path,
      inheritFile: fresh ? node.lineage?.briefPath : nil,
      unattended: node.loopType == .timeBased || node.lineage?.kind == .compositeChild)
  }

  static func nodStart(forNode node: LoopNode, settings: GraphcodeSettings) -> NodStart {
    NodAvailability.isHost
      ? HostNodSettings(settings.nod).start(for: node) : settings.nod.start(for: node)
  }

  /// A Nod session with nothing to say yet — a main loop with no starting note. Unlike a
  /// CLI's, its launch still carries arguments: which node it is, and where its state lives.
  static func nodRunArguments(
    forNode node: LoopNode, projectPath: String?, settings: GraphcodeSettings
  ) -> [String]? {
    guard let executable = executable(forNode: node, projectPath: projectPath) else {
      return nil
    }
    return ["run", SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, "-d"]
      + sessionInvocation(
        of: executable,
        arguments: nodArguments(forNode: node, projectPath: projectPath, settings: settings),
        environment: environment(
          forBackend: .nod, briefingPath: nil, nodeID: node.id, projectPath: projectPath,
          nodContext: nodStart(forNode: node, settings: settings).context),
        backend: .nod, isRemote: false)
  }

  /// Stands in for a remote session ID that this machine cannot know: the ID was written
  /// by a hook on the remote host and is read back there, so what travels in the argv is
  /// a shell variable reference, not a value. `remoteQuotedCommand` is the one place that
  /// renders it — every other argument is quoted into a literal, and this one must not be.
  static let remoteResumeIDPlaceholder = "__graphcode_remote_resume_id__"

  /// The shell variable `remoteEnsureInvocation` assigns the captured ID to, and that
  /// `remoteResumeIDPlaceholder` expands into. Public because the app's reboot-restore
  /// dial reads the same file into the same variable (`GhosttyTerminalView.remoteCommand`).
  public static let remoteResumeIDVariable = "GRAPHCODE_RESUME_ID"

  /// The directories a loop's work legitimately spans: the project, and its worktree when
  /// it has one. A backend that verifies paths (Copilot) is told about both, because a
  /// loop bound to a worktree opens *there* and would otherwise be denied the repository
  /// it was branched from — see `CopilotPermissions.readableDirectories`.
  ///
  /// The global graph's reserved `graphcode://` path names no directory and is dropped.
  /// A remote project contributes its *remote* path — the directory as the session
  /// running on that host sees it, which is the one a path-verifying backend needs.
  static func workspacePaths(
    forNode node: LoopNode, projectPath: String?, supportDirectory: URL = SupportDirectory.url
  ) -> [String] {
    var paths: [String] = []
    if let projectPath, !projectPath.hasPrefix("graphcode://") {
      if let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
        paths.append(remote.remotePath)
        // Granted whether or not anything is in it yet: an image pasted into the running
        // session lands here (`RemoteAttachmentUpload`), long after launch.
        paths.append(
          RemoteGraphAccess.memoryDirectory(forProjectPath: remote.projectPath, nodeID: node.id))
      } else {
        paths.append(projectPath)
        // On a host that runs its own projects, images still arrive from a Mac.
        if FileManager.default.fileExists(
          atPath: RemoteDaemons.hostMark(in: supportDirectory).path)
        {
          let attachments = NodeMemory.attachmentsDirectory(
            forProjectPath: projectPath, nodeID: node.id, baseURL: supportDirectory)
          try? FileManager.default.createDirectory(
            at: attachments, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
          paths.append(attachments.deletingLastPathComponent().path)
        }
      }
    }
    if let worktree = node.worktreeBinding?.worktreePath { paths.append(worktree) }
    // Codex and Copilot verify paths, and a prompt naming an image the session is denied
    // reads as the agent ignoring its instructions — the same failure the briefing's
    // `--add-dir` exists to prevent. Granted from the paths themselves rather than from
    // the memory directory, so an attachment that came from somewhere else still works.
    for attachment in node.attachments {
      let directory = URL(fileURLWithPath: attachment.path).deletingLastPathComponent().path
      if !paths.contains(directory) { paths.append(directory) }
    }
    return paths
  }

  /// Environment a session needs beyond what its shell provides: Copilot's briefing
  /// (`briefingEnvironment`) and OpenCode's presence plugin (`presenceEnvironment`).
  static func environment(
    forBackend backend: CLISessionBackendKind, briefingPath: String?, hooksFile: URL? = nil,
    remoteHooksPath: String? = nil, nodeID: UUID? = nil, projectPath: String? = nil,
    displayName: String? = nil, nodContext: NodContext? = nil
  ) -> [String: String] {
    if backend == .nod, let nodeID {
      return NodRuntimeLocator.environment(
        forNodeID: nodeID, projectPath: projectPath, context: nodContext)
    }
    let briefing = backend.briefingEnvironment(briefingPath: briefingPath)
      .merging(backend.nameEnvironment(displayName: displayName)) { $1 }
    if backend == .openCode, let remoteHooksPath {
      return briefing.merging(["OPENCODE_CONFIG": remoteHooksPath]) { $1 }
    }
    return briefing.merging(backend.presenceEnvironment(hooksFile: hooksFile)) { $1 }
  }

  /// The briefing a resumed session is launched with. Only Copilot needs one: it rebuilds
  /// its system prompt from the resuming process's environment, where every other
  /// backend's briefing either rides in the conversation it restores or in a flag the
  /// resume never carried.
  static func resumeBriefingPath(
    forBackend backend: CLISessionBackendKind, projectPath: String?, isRemote: Bool,
    settings: GraphcodeSettings
  ) -> String? {
    guard backend == .copilotCLI, settings.briefsSessionsAboutTheGraph, let projectPath else {
      return nil
    }
    return isRemote
      ? SessionBriefing.text(projectPath: projectPath)
        .map { _ in RemoteGraphAccess.briefingPath(forProjectPath: projectPath) }
      : SessionBriefing.write(projectPath: projectPath)?.path
  }

  /// What a remote session's launch appends so its reporter loads — a `$HOME` path only
  /// the remote shell can expand, which is why it rides as script text, not an argument.
  static func remoteHooksSuffix(forBackend backend: CLISessionBackendKind, isRemote: Bool)
    -> String
  {
    guard isRemote else { return "" }
    switch backend {
    case .claudeCode: return " --settings \"\(PresenceHooks.remotePathExpression)\""
    case .pi: return " -e \(PresenceHooks.remotePiExtensionExpression)"
    case .antigravity: return " --add-dir \"\(AntigravityPresenceHooks.remoteFolderPath)\""
    case .copilotCLI, .codex, .openCode, .nod: return ""
    }
  }

  /// Whether the assembled command survives being typed into a terminal. Budgeted well
  /// under `MAX_CANON` because `zmx` shell-quotes every argument before typing it, which
  /// only ever makes the line longer than what's measured here.
  static func fitsInATypedCommandLine(_ command: [String]) -> Bool {
    if NodDirectStart.isDirect(command) {
      return command.reduce(0) { $0 + $1.utf8.count + 3 } <= NodDirectStart.mostBytes
    }
    return command.reduce(0) { $0 + $1.utf8.count + 3 } <= maximumTypedCommandBytes
  }

  /// 1024 is the kernel's limit; this leaves room for quoting and for `zmx`'s own framing.
  static let maximumTypedCommandBytes = 800

  /// Newlines are the one thing quoting can't save us from — see `arguments(forNode:)`.
  /// Messages flatten the same way and for the same reason (`sendArguments`,
  /// `messageChunks`): `zmx` terminates what it types with `\r`, so an embedded
  /// newline would truncate at the first line.
  ///
  /// `ESC` goes for a related reason. It is never message *text*: typed as a keystroke
  /// it is a composer's cancel key, and inside a bracketed paste an `ESC[201~` in the
  /// payload would close the paste early and type the remainder as keystrokes — the
  /// exact failure `sendWrites` exists to prevent, reintroduced from the inside.
  static func flattened(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\u{1B}", with: "")
  }

  /// Where a session that is asked about folder trust opens, as it will see the path: the
  /// local working directory under both spellings, or the remote one unresolved, since
  /// only that host could resolve it. A global-graph loop opens at home, so home it is.
  static func trustedFolders(forNode node: LoopNode, projectPath: String?) -> [String] {
    guard node.backend == .antigravity else { return [] }
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return [
        SessionTransplant.remoteWorkingDirectory(forNode: node, at: remote), remote.remotePath,
      ]
    }
    return workingDirectory(forNode: node, projectPath: projectPath)
      .map(GraphcodeSettings.AntigravityPermissions.localSpellings) ?? []
  }

  /// Where an unattended session should open, mirroring what the app already does for a
  /// loop a human opens (`LoopWorkspaceView.surfaceView`): the node's own worktree if it
  /// has one, otherwise the project it belongs to.
  ///
  /// Falling through to `nil` means inheriting the caller's directory, and `graphcoded`'s
  /// is `/` under launchd — which is how an unattended loop ended up running somewhere
  /// unrelated to the project it was created in. `projectPath` is checked for being a real
  /// directory rather than trusted: the global Orchestrator Graph's path is the reserved
  /// URI `graphcode://global`, which names no directory at all.
  static func workingDirectory(forNode node: LoopNode, projectPath: String?) -> String? {
    if let worktree = node.worktreeBinding?.worktreePath { return worktree }
    guard let projectPath else { return nil }
    // A global-graph loop — a watcher, or any trigger that belongs to no folder — opens
    // at home. Its reserved `graphcode://` path names no directory, and falling through
    // to nil would leave an unattended session in the daemon's own cwd, `/` under launchd.
    if projectPath.hasPrefix("graphcode://") { return NSHomeDirectory() }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: projectPath, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return nil }
    return projectPath
  }

  // MARK: - Remote projects

  /// The local `ssh` argv that makes sure a remote node's session exists — `zmx get`
  /// checks and `zmx run` creates, **in one remote shell**, create-only either way.
  /// The zmx argv is exactly the local one — session name, detach, nested login shell,
  /// backend command — assembled into one quoted string, because ssh joins its
  /// arguments with spaces and hands them to the remote shell. `cd` first so the
  /// session opens in the repository, the remote twin of `workingDirectory`.
  ///
  /// One shell, not two ssh round-trips, and the difference was a bug, not tidiness:
  /// check-then-run left seconds of ssh latency between the two, and the app's own
  /// terminal attach creates the session too (`zmx attach` creates if needed). A
  /// `zmx run` that lands second doesn't fail — it *types the entire launch command
  /// into the now-live agent* — which surfaced as the whole zsh/copilot line sitting
  /// unsent in a remote Copilot's input bar. The `||` closes that window to what a
  /// single shell costs.
  static func remoteEnsureInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load(),
    bridgeState: RemoteBridgeWireState? = nil, onlyAfterReboot: Bool = false,
    resumeOnly: Bool = false
  ) -> [String]? {
    remoteEnsureDial(
      forNode: node, at: location, settings: settings, bridgeState: bridgeState,
      onlyAfterReboot: onlyAfterReboot, resumeOnly: resumeOnly)?.invocation
  }

  /// `remoteEnsureInvocation` with the stdin it must be fed: every delivered file rides
  /// there (`RemotePayloadSpool`), so the command line stays the same few kilobytes
  /// however much the loop remembers.
  static func remoteEnsureDial(
    forNode node: LoopNode, at location: RemoteProjectLocation,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load(),
    bridgeState: RemoteBridgeWireState? = nil, onlyAfterReboot: Bool = false,
    resumeOnly: Bool = false
  ) -> (invocation: [String], input: Data)? {
    guard
      let built = remoteEnsureDialScript(
        forNode: node, at: location, settings: settings, bridgeState: bridgeState,
        onlyAfterReboot: onlyAfterReboot, resumeOnly: resumeOnly)
    else { return nil }
    return (
      location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(built.script)),
      built.input
    )
  }

  /// The ensure script itself, apart from the ssh wrapper, so a test can run it against a
  /// fake `zmx`.
  static func remoteEnsureDialScript(
    forNode node: LoopNode, at location: RemoteProjectLocation,
    settings: GraphcodeSettings = GraphcodeSettingsStore.load(),
    bridgeState: RemoteBridgeWireState? = nil, onlyAfterReboot: Bool = false,
    resumeOnly: Bool = false
  ) -> (script: String, input: Data)? {
    let spool = RemotePayloadSpool()
    let shedPrompt = ShedPromptReport()
    // A Main loop with no opening note has no fresh launch to describe, and still has a
    // conversation to resume.
    let zmxArguments =
      resumeOnly
      ? nil
      : arguments(
        forNode: node, projectPath: location.projectPath, settings: settings,
        shedPrompt: shedPrompt)
    guard resumeOnly || zmxArguments != nil else { return nil }
    // The remote twin of the local alive check, read from ONE `zmx ls` (`probe` below): raw
    // existence (`zmx get`) answers for a husk too — the wrapper shell stays at its prompt
    // after the command inside exits — so an ensure keyed on it could never revive a dead
    // remote loop (#215). Only a listed session whose task has not ended counts as alive.
    // The launch, behind the delivery of the one file it cannot do without. Nothing is
    // prefixed when the prompt was typed in full, which is the ordinary case.
    let launchCommand = zmxArguments.map {
      ownedLaunch(remoteQuotedCommand(["zmx"] + $0), of: node, at: location, dial: "ensure")
    }
    // The prompt file is written before the listing (`promptDeliveryCommand`, below); a
    // failed write still takes the launch with it, through `gc_pok`.
    let promptDeliveryCommand = remotePromptDelivery(shedPrompt, forNode: node, spool: spool)
    let run =
      promptDeliveryCommand == nil
      ? launchCommand : launchCommand.map { "[ \"$gc_pok\" = 1 ] && \($0)" }
    // Copilot only, and remote only: an unattended Copilot queues its `--interactive`
    // goal behind a per-session folder-trust dialog that nobody is present to answer,
    // so a fresh remote Copilot loop booted to an idle screen with its goal parked
    // forever (`--yolo` does not cover folder trust — measured). Pre-trusting the one
    // repository the loop was pointed at, on the host it runs on, is the same consent
    // the human gave by creating the loop there. The write is additive and idempotent
    // (the `trustedFolders` list in `~/.copilot/config.json`, schema read off a real
    // "remember this folder" answer), and any failure — no python3, malformed config —
    // falls back to today's behaviour: the dialog, answerable by opening the loop.
    // Claude Code's twin is its first-run trust dialog, which a fresh unattended
    // `claude` answers by exiting 1 (issue #215); the seed and its `~/.claude.json`
    // shape are `claudeTrustSeedScript`'s.
    let trustSeed: String = {
      switch node.backend {
      case .copilotCLI: return copilotTrustSeedScript(forRemotePath: location.remotePath) + "; "
      case .claudeCode: return claudeTrustSeedScript(forRemotePath: location.remotePath) + "; "
      case .codex, .openCode, .pi, .antigravity, .nod: return ""
      }
    }()
    let hooksWrite =
      PresenceHooks.remoteWriteFragment(forBackend: node.backend)
      .map { $0 + "; " } ?? ""
    let delivery =
      remoteDeliveryScript(
        forNode: node, at: location, settings: settings, bridgeState: bridgeState,
        spool: spool
      )
      .map { $0 + "; " } ?? ""
    guard
      let create = remoteCreateScript(
        forNode: node, freshRun: run, at: location, settings: settings, resumeOnly: resumeOnly)
    else { return nil }
    // The trust seed and the hooks file are genuinely create-only — a folder-trust
    // dialog is answered per session start, and Claude Code reads `--settings` once at
    // startup, so refreshing either mid-run does nothing for the session already
    // running. This used to run per ensure, which was once at load and once per node
    // created; the liveness sweep dials every minute, and a `python3` per loop per
    // minute to rewrite files nothing will re-read is pure cost.
    // Copilot has no hooks to bank its own resume ID, so the ensure banks it from the
    // session-state directory while the session is alive — the `&& { … } || { … }` is
    // safe only because the bank fragment always exits 0 (`remoteIDBankFragment`); a
    // fragment that could fail would send an alive tick into the create branch.
    let bank: String = {
      switch node.backend {
      case .copilotCLI:
        return " && { " + CopilotSessionLog.remoteIDBankFragment(forNodeID: node.id) + "; }"
      case .claudeCode, .codex, .openCode, .pi, .antigravity, .nod:
        return ""
      }
    }()
    // The readiness stamp closes the create branch, after the launch it describes
    // (`agentLabelCommand`, issue #272). Joined with `;` rather than `&&` because the
    // create script is an if/else whose exit status belongs to whichever branch ran —
    // and it is safe to run unconditionally here, since `zmx set` against a session that
    // was never created fails and leaves no label for the gate to find.
    let launch =
      agentLabelCommand(zmxPath: "zmx", forNode: node)
      .map { "\(create) && { \($0) || true; }" } ?? create
    // The boot this session is alive in, recorded by the daemon as well as by a pane
    // attach (`RemoteBootMarker`): it is how a pane, and `rebootProbeScript`, tell a
    // session that died with the machine from one that ended.
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let markerWrite = RemoteBootMarker.writeFragment(forSessionName: name)
    let attachments = RemoteAttachmentUpload.attachmentsDirectory(
      forProjectPath: location.projectPath, nodeID: node.id)
    let attachmentsMake =
      "mkdir -p -m 700 ~/" + RemoteProjectLocation.shellQuoted(String(attachments.dropFirst(2)))
      + " 2>/dev/null"
    // A reboot restore leaves the marker to the next probe, which writes it once it finds the
    // session running. `zmx run` succeeding says only that the session was made: stamped
    // here, one whose agent then died would never be tried again, and a pane reconnecting
    // to it would read "ended" and close.
    let missing =
      "{ \(attachmentsMake); \(launch); }" + (onlyAfterReboot ? "" : " && { \(markerWrite); }")
    // A finished loop is only brought back after a reboot: `gc_reboot_ok` is 1 unless this
    // is such a sweep and the host has not rebooted since the session's boot marker.
    let rebootGate: String = {
      guard onlyAfterReboot else { return "gc_reboot_ok=1; " }
      let marker = RemoteBootMarker.markerExpression(forSessionName: name)
      return "\(RemoteBootMarker.captureFragment); gc_last=$(cat \(marker) 2>/dev/null); "
        + "gc_reboot_ok=0; if [ -n \"$gc_boot\" ] && [ -n \"$gc_last\" ] "
        + "&& [ \"$gc_boot\" != \"$gc_last\" ]; then gc_reboot_ok=1; fi; "
    }()
    // ONE `zmx ls`, taken last, immediately before the `case` that decides the launch, and
    // classified into `gc_lv`: nothing runs between that listing and `zmx run`. Everything
    // that has to happen before a launch is done before the listing and is decided without
    // it: the delivery by its receipt alone (`remoteDeliveryReceipt`), the shed-prompt file
    // unconditionally (one small idempotent write that nothing re-reads while a session
    // lives), and the folder-trust seed and hooks file only while `zmx get` misses (an
    // additive read-modify-write of the agent's own config, which a live agent may be
    // writing too; `get` is a hint for that, never a liveness decision, so a busy live
    // session at worst gets one redundant idempotent seed). Only a definite absent or
    // ended task is launched into. A live one banks and stamps; an unlabelled live Codex
    // one is adopted; `unknown`, a failed listing and a live session of another agent are
    // skipped and logged, to be asked again by the next sweep tick.
    let probe = livenessProbeFragment(
      zmxPath: "zmx", sessionName: name, agent: readinessAgent(forNode: node))
    let adopt = agentLabelCommand(zmxPath: "zmx", forNode: node).map { "{ \($0) || true; }" } ?? ":"
    let skip = { (event: String) in DialLog.fragment(session: name, dial: "ensure", event: event) }
    let receipt = remoteDeliveryReceipt(forNode: node, at: location, settings: settings)
    let preparation = trustSeed + hooksWrite
    let prepare =
      preparation.isEmpty
      ? ""
      : "if [ \"$gc_reboot_ok\" = 1 ] && ! \(quotedCommand(["zmx", "get", name])) >/dev/null 2>&1; "
        + "then \(preparation)true; fi; "
    let promptDelivery =
      promptDeliveryCommand.map { "gc_pok=1; \($0) || gc_pok=0; " } ?? "gc_pok=1; "
    let settled = forgetSettledAttempt(
      PresenceHooks.remoteResumeAttemptExpression(forNodeID: node.id))
    let decision =
      "\(probe); \(recoverLostFragment(zmxPath: "zmx", sessionName: name)); case \"$gc_lv\" in "
      + "live) \(settled)true\(bank) && { \(markerWrite); } || true;; "
      + "unlabelled) \(adopt);; "
      + "absent) if [ \"$gc_reboot_ok\" = 1 ]; then "
      + ownedLaunch(
        endFinishedSessionFragment(sessionName: name) + missing, of: node, at: location,
        dial: "ensure")
      + "; fi;; "
      + "unknown) \(skip("skipped-unknown"));; "
      + "lsfail) \(skip("skipped-ls-failed"));; "
      + "mismatch) \(skip("skipped-agent-mismatch"));; "
      + "esac"
    let claim = remoteLaunchClaim(forSessionNamed: name)
    let claimed =
      takeRemoteClaimFragment(claim)
      + "if ! mkdir \(claim) 2>/dev/null; then \(skip("skipped-claimed")); else "
      + "\(releaseRemoteClaimOnExit(claim))\(decision); fi"
    let script =
      "cd \(RemoteProjectLocation.shellQuoted(location.remotePath)) && { "
      + ProjectOwnership.macCheckFragment(at: location)
      + "if [ \"$gc_own\" = 0 ]; then \(skip("skipped-not-owner")); \(OutdatedNotices.fragment); else \(rebootGate)"
      + deliveryFragment(
        delivery, receipt: receipt, bridgeStateGeneration: bridgeState.map(\.generation))
      + promptDelivery + prepare + "\(claimed); fi; }"
    let spooled =
      spool.prelude.map { "\($0){ \(script); }; gc_rc=$?; \(spool.cleanup); exit $gc_rc" }
      ?? script
    return (spooled, spool.input)
  }

  /// The delivery, run when the host's receipt differs from the one this ensure would write
  /// (the shim changed, or a delivered file did) or the bridge generation moved. It does not
  /// look at the session at all: the launch reads these files, so they have to be current
  /// before it, and the receipt (`remoteDeliveryReceipt`) is what says whether they are.
  ///
  /// It cannot follow the trust seed and the hooks file behind the existence check. Those
  /// are read once at session start; the CLI shim is re-executed for as long as the session
  /// lives, and it speaks a wire protocol to this daemon (`RemoteGraphAccess.cliShimStamp`
  /// has the full reasoning). Skipping it for a live session means a graphcode upgrade never
  /// reaches a remote host whose loops are still running.
  ///
  /// Nor can it stay unconditional, which is what made it a `python3` and ~20 KB of base64
  /// per loop per minute once the sweep existed. The receipt splits the difference: a
  /// healthy tick costs a `cat` on the same host, and the delivery itself runs only when it
  /// has something new to say.
  static func deliveryFragment(
    _ delivery: String, receipt: String, bridgeStateGeneration: UInt64? = nil
  ) -> String {
    guard !delivery.isEmpty else { return "" }
    let stamp = RemoteProjectLocation.shellQuoted(receipt)
    // Tilde, unquoted, so the remote shell expands it — the same one constant the
    // installer expands with `expanduser`. The receipt is written last and only on
    // success, so a delivery that failed anywhere leaves no matching receipt and the next
    // dial tries again.
    let stampFile = RemoteGraphAccess.shimStampPath
    let bridgeChanged =
      bridgeStateGeneration.map {
        " || [ \"$(cat \(RemoteGraphAccess.bridgeStateGenerationPath) 2>/dev/null)\" != "
          + RemoteProjectLocation.shellQuoted(String($0)) + " ]"
      } ?? ""
    return "if [ \"$(cat \(stampFile) 2>/dev/null)\" != \(stamp) ]"
      + bridgeChanged + "; then "
      + delivery + "fi; "
  }

  /// What the ensure dial runs when the check found no session: resume the backend
  /// session the last one left behind, or start fresh when there is nothing to resume.
  ///
  /// The choice is made *on the remote host*, in the shell that is already there, because
  /// that is the only side that can answer it. The ID was written by the `SessionStart`
  /// hook into the remote `~/.graphcode/sessions` (`PresenceHooks.captureSessionID`), and
  /// `SessionIDStore` — the local path's source — reads this Mac's disk, where a remote
  /// loop's ID has never existed. Deciding here also keeps the whole ensure one ssh
  /// round-trip, which is the property `remoteEnsureInvocation` exists to protect.
  ///
  /// An empty or missing file falls through to the fresh launch, which is the right
  /// answer for a first launch and for a Codespace *rebuild*: everything outside
  /// `/workspaces` is gone, so the transcript `--resume` would name is gone with it.
  ///
  /// **An ID is dropped only once the backend itself says that it knows no such conversation**
  /// (`resumeOrFreshScript`). It used to be removed before the attempt, so that an ID whose
  /// transcript had expired could not be retried forever — but that made every failure look
  /// like that one. A `zmx run` that spawned nothing on a host still booting, or a second
  /// reboot before the agent's `SessionStart` hook wrote the ID back, lost the conversation,
  /// and the loop started its task over.
  ///
  /// `resumeOnly` is for a loop a human attends: its conversation comes back or nothing
  /// does. No deaths are counted there, because the pane that opens the loop makes that
  /// judgement for itself.
  static func remoteCreateScript(
    forNode node: LoopNode, freshRun: String?, at location: RemoteProjectLocation,
    settings: GraphcodeSettings, resumeOnly: Bool = false
  ) -> String? {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let log = { (event: String) in
      DialLog.fragment(session: name, dial: "ensure", event: event) + "; "
    }
    let resumeArgv = resumeArguments(
      forNode: node, sessionID: remoteResumeIDPlaceholder,
      projectPath: location.projectPath, settings: settings)
    let idFile = PresenceHooks.remoteSessionIDExpression(forNodeID: node.id)
    if resumeOnly {
      guard let resumeArgv else { return nil }
      return "\(remoteResumeIDVariable)=$(cat \(idFile) 2>/dev/null); "
        + "[ -n \"$\(remoteResumeIDVariable)\" ] && { \(log("resume"))"
        + ownedLaunch(
          remoteQuotedCommand(["zmx"] + resumeArgv), of: node, at: location, dial: "ensure")
        + "; }"
    }
    guard let freshRun else { return nil }
    guard let resumeArgv else { return log("fresh") + freshRun }
    return resumeOrFreshScript(
      idFile: idFile,
      attemptFile: PresenceHooks.remoteResumeAttemptExpression(forNodeID: node.id),
      historyFile: PresenceHooks.remoteSessionHistoryExpression(forNodeID: node.id),
      resume: log("resume")
        + ownedLaunch(
          remoteQuotedCommand(["zmx"] + resumeArgv), of: node, at: location, dial: "ensure"),
      failed: log("resume-failed"), gone: log("resume-gone"), fresh: log("fresh") + freshRun)
  }

  private static func ownedLaunch(
    _ command: String, of node: LoopNode, at location: RemoteProjectLocation, dial: String
  ) -> String {
    ProjectOwnership.ifStillOwner(
      command, at: location,
      otherwise: DialLog.fragment(
        session: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName, dial: dial,
        event: "skipped-not-owner") + "; \(OutdatedNotices.fragment)")
  }

  /// How soon after a resume its agent must end for that to count as a resume that failed:
  /// generous, because `claude --resume` on a host that has just booted is slow to fail.
  static let remoteResumeDeathSeconds = 300

  /// Resumes the banked ID, or launches fresh when there is none or its conversation is gone.
  ///
  /// Gone is what the backend said when it ended (`gc_said`, `endFinishedSessionFragment`). A
  /// resume that keeps ending for another reason is tried once per ensure, and then reported
  /// (`KeptConversation.failedMarker`) with the ID kept. The count is cleared with that report,
  /// so that the restart a human asks for tries again.
  ///
  /// The attempt file holds `<id> <deaths> <epoch>` of the last resume, written before it is
  /// launched. The next ensure that finds no live session judges that resume from the
  /// listing it already has (`gc_rows`): only a session whose task *ended* soon after the
  /// attempt counts. A session that is simply not there never reached the agent — `zmx run`
  /// failed, or the host went down again — and 126/127 means the agent's CLI could not be
  /// run; neither says anything about the conversation. An ID file newer than the attempt
  /// was written by the agent itself, so that resume took.
  ///
  /// The deaths have to be in a row. Most backends never write their ID again, so for
  /// them a resume that took shows only in its session having lasted: the count starts over
  /// when that one ends late, and `forgetSettledAttempt` clears it while it still runs.
  static func resumeOrFreshScript(
    idFile: String, attemptFile: String, historyFile: String, resume: String, failed: String,
    gone: String, fresh: String
  ) -> String {
    let id = "$\(remoteResumeIDVariable)"
    return "\(remoteResumeIDVariable)=$(cat \(idFile) 2>/dev/null); gc_deaths=0; "
      + "gc_last=$(cat \(attemptFile) 2>/dev/null); "
      + "if [ -n \"\(id)\" ] && [ \"${gc_last%% *}\" = \"\(id)\" ] "
      + "&& ! [ \(idFile) -nt \(attemptFile) ]; then "
      + "gc_last=${gc_last#* }; gc_deaths=${gc_last%% *}; gc_at=${gc_last#* }; "
      + "case \"$gc_deaths:$gc_at\" in :*|*:|*[!0-9:]*) gc_deaths=0; gc_at=0;; esac; "
      + "gc_ended=$(printf '%s\\n' \"$gc_rows\" "
      + "| sed -n \"s/.*${gc_tab}ended=\\([0-9][0-9]*\\).*/\\1/p\" | head -1); "
      + "if [ -n \"$gc_ended\" ] && [ \"$gc_ended\" -ge \"$gc_at\" ] "
      + "&& ! printf '%s\\n' \"$gc_rows\" | grep -q \"${gc_tab}exit_code=12[67]\"; then "
      + "if [ $((gc_ended - gc_at)) -lt \(remoteResumeDeathSeconds) ]; "
      + "then gc_deaths=$((gc_deaths + 1)); else gc_deaths=0; fi; fi; fi; "
      + "gc_gone=; if [ -n \"\(id)\" ] && "
      + "\(KeptConversation.isGoneFragment(idVariable: remoteResumeIDVariable)); "
      + "then gc_gone=1; fi; "
      + "if [ -n \"\(id)\" ] && [ -z \"$gc_gone\" ] "
      + "&& [ \"$gc_deaths\" -lt \(remoteResumeDeaths) ]; then "
      + "printf '%s %s %s' \"\(id)\" \"$gc_deaths\" \"$(date +%s)\" >|\(attemptFile); "
      + "if [ \"$gc_deaths\" -ge \(KeptConversation.troubleAfter) ]; "
      + "then \(sayExitCode(KeptConversation.troubleMarker)); fi; \(resume); "
      + "elif [ -n \"\(id)\" ] && [ -z \"$gc_gone\" ]; then \(failed)rm -f \(attemptFile); "
      + "\(sayExitCode(KeptConversation.failedMarker)); "
      + "else if [ -n \"\(id)\" ]; then \(gone)"
      + KeptConversation.recordFragment(
        idVariable: remoteResumeIDVariable, historyFile: historyFile)
      + "rm -f \(idFile) \(attemptFile); fi; \(fresh); fi"
  }

  private static func sayExitCode(_ marker: String) -> String {
    "printf '\(marker)=%s\\n' \"$(printf '%s\\n' \"$gc_rows\" "
      + "| sed -n \"s/.*${gc_tab}exit_code=\\([0-9][0-9]*\\).*/\\1/p\" | head -1)\""
  }

  static let remoteResumeDeaths = 4

  /// Run for a session seen alive: an attempt this old took.
  private static func forgetSettledAttempt(_ attemptFile: String) -> String {
    "find \(attemptFile) -mmin +\(remoteResumeDeathSeconds / 60) -exec rm -f {} \\; 2>/dev/null; "
  }

  /// `launchClaim`, on the host: a pane restoring an attended loop and this daemon doing
  /// the same are on different machines, and only the host sees both.
  private static func remoteLaunchClaim(forSessionNamed name: String) -> String {
    "\"$HOME/.graphcode/launching/\(name)\""
  }

  private static func takeRemoteClaimFragment(_ claim: String) -> String {
    "mkdir -p \"$HOME/.graphcode/launching\" 2>/dev/null; "
      + "find \(claim) -maxdepth 0 -mmin +2 -exec rmdir {} \\; 2>/dev/null || :; "
  }

  /// Lets go of a claim however the shell ends, a dropped connection included. Past the age
  /// at which a claim counts as abandoned it may be somebody else's by now.
  private static func releaseRemoteClaimOnExit(_ claim: String) -> String {
    "gc_claimed=$(date +%s); trap '\(releaseOwnRemoteClaim(claim))' EXIT; "
      + "trap 'exit 129' HUP; trap 'exit 143' TERM; "
  }

  private static func releaseOwnRemoteClaim(_ claim: String) -> String {
    "[ $(($(date +%s) - gc_claimed)) -ge 120 ] || rmdir \(claim) 2>/dev/null"
  }

  /// For a pane that waits for a person instead of launching. The claim may be somebody
  /// else's by the time it ends, so its exit no longer removes it.
  public static func remotePaneClaimRelease(sessionName: String) -> String {
    let claim = remoteLaunchClaim(forSessionNamed: sessionName)
    return "[ -z \"$gc_claimed\" ] || { \(releaseOwnRemoteClaim(claim)); trap - EXIT; }; "
  }

  /// `paneClaimFragment` for a pane whose session is on another machine: held until the
  /// pane's shell exits, or until `remotePaneClaimHandoff`.
  public static func remotePaneClaimFragment(sessionName: String) -> String {
    let claim = remoteLaunchClaim(forSessionNamed: sessionName)
    return takeRemoteClaimFragment(claim)
      + "gc_n=0; until mkdir \(claim) 2>/dev/null; do gc_n=$((gc_n+1)); "
      + "[ \"$gc_n\" -ge 100 ] && break; sleep 0.1; done; "
      + "if [ \"$gc_n\" -lt 100 ]; then \(releaseRemoteClaimOnExit(claim))fi; "
  }

  /// Goes right before the `exec` of a `zmx attach`, which runs no exit trap: the claim
  /// outlives it by long enough for the session to exist. Through `/bin/sh`, because the
  /// pane's zsh is interactive and has a terminal: a job of its own would turn the shell's
  /// exit status into 0, which closes the pane, and be killed with the claim still held.
  public static func remotePaneClaimHandoff(sessionName: String) -> String {
    let release =
      "(sleep 3; rmdir \(remoteLaunchClaim(forSessionNamed: sessionName))) >/dev/null 2>&1 &"
    return "[ \"$gc_n\" -ge 100 ] || /bin/sh -c \(RemoteProjectLocation.shellQuoted(release)); "
  }

  /// Ends the shell a finished agent left under `sessionName`, holding the claim so that it
  /// is never one `graphcoded` is relaunching at this moment.
  public static func remoteClearHuskFragment(sessionName: String) -> String {
    let claim = remoteLaunchClaim(forSessionNamed: sessionName)
    let isHusk =
      "zmx ls 2>/dev/null | grep \"name=\(sessionName)$(printf '\\t')\" "
      + "| grep -q \"$(printf '\\t')ended=\""
    return "if \(isHusk); then ( \(remotePaneClaimFragment(sessionName: sessionName))"
      + "if \(isHusk); then \(quotedCommand(["zmx", "kill", sessionName])) >/dev/null 2>&1; "
      + "sleep 1; fi ); fi; "
  }

  /// The delivery receipt: the shim's stamp plus a digest of every file the delivery carries
  /// (briefing, wake digest, …). It is what lets an ensure decide to deliver from the host's
  /// stamp alone, with no listing in the decision: a missing session needs its delivered
  /// files current, and they are current exactly when the receipt matches.
  static func remoteDeliveryReceipt(
    forNode node: LoopNode?, backend: CLISessionBackendKind? = nil,
    at location: RemoteProjectLocation, settings: GraphcodeSettings
  ) -> String {
    let files = remoteDeliveryFiles(
      forNode: node, backend: backend, at: location, settings: settings)
    var material = Data()
    for path in files.keys.sorted() {
      material.append(Data(path.utf8))
      material.append(0)
      material.append(Data((files[path] ?? "").utf8))
      material.append(0)
    }
    return RemoteGraphAccess.cliShimStamp + "-" + String(GraphcodeSHA256.hex(material).prefix(16))
  }

  /// The files a remote session needs on its own disk, as one installer fragment
  /// (`RemoteGraphAccess.installerScript`): always the CLI shim, plus the briefing when
  /// briefing is on and the node's wake digest when it has one. `node` is optional
  /// because the app's *attach* delivers too, before any node exists to have memory.
  /// Public for exactly that caller (`GhosttyTerminalView.remoteCommand`).
  public static func remoteDeliveryScript(
    forNode node: LoopNode?, backend: CLISessionBackendKind? = nil,
    at location: RemoteProjectLocation, settings: GraphcodeSettings,
    bridgeState: RemoteBridgeWireState? = nil, spool: RemotePayloadSpool? = nil
  ) -> String? {
    _ = bridgeState
    // The shim's receipt, written only once every file has landed — see
    // `installerScript`. It is what lets a later ensure skip a delivery it doesn't need
    // without ever claiming a shim the host never received.
    return RemoteGraphAccess.installerScript(
      files: remoteDeliveryFiles(forNode: node, backend: backend, at: location, settings: settings),
      receipt: (
        path: RemoteGraphAccess.shimStampPath,
        content: remoteDeliveryReceipt(
          forNode: node, backend: backend, at: location, settings: settings)
      ),
      spool: spool)
  }

  /// The delivery for a prompt that moved to a file (issue #57), as its own command
  /// chained *into* the fresh launch — `nil` when the prompt was typed in full.
  ///
  /// It does not ride `remoteDeliveryScript`'s manifest, and the split is the fix rather
  /// than tidiness. That manifest is one `python3` carrying the 45 KB shim, the briefing
  /// and the wake digest — ~105 KB of base64 in a single argv string, against a Linux
  /// `MAX_ARG_STRLEN` of 128 KiB — and it ends in `|| true`, deliberately, because a
  /// session without its briefing is still a session. A session without its *prompt* is
  /// not: shedding now moves the prompt to a file before it drops the briefing (#345), so
  /// far more remote loops launch pointered, and any failure in that one best-effort
  /// command left the agent booting with its entire brief being a path that isn't there.
  ///
  /// So the prompt travels alone, in a command small enough not to share that fate, and
  /// un-neutered: the `&&` in the caller means a delivery that fails takes the launch
  /// with it. The node then stays honestly not-running and the next liveness sweep
  /// retries, which is the same posture `startRemote` already takes on a dial that fails.
  static func remotePromptDelivery(
    _ shedPrompt: ShedPromptReport, forNode node: LoopNode, spool: RemotePayloadSpool? = nil
  ) -> String? {
    guard let path = shedPrompt.remotePath, let text = shedPrompt.text else { return nil }
    guard
      let install = RemoteGraphAccess.installerScript(
        files: [path: text], neutered: false, spool: spool)
    else { return nil }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    // Logged on the remote host's dial log rather than swallowed: a launch that never
    // happens is invisible otherwise, and this is exactly the failure that used to
    // surface only as an agent reporting that its instructions do not exist.
    let log = DialLog.fragment(session: name, dial: "ensure", event: "prompt-undelivered")
    return "{ \(install) || { \(log); false; }; }"
  }

  /// `remoteDeliveryScript`'s manifest: home-relative path → content. Copilot's copy of the
  /// briefing (`SessionBriefing.copilotInstructionsFile`) goes only to a Copilot session,
  /// named by `node` or, for the app's attach, by `backend`.
  static func remoteDeliveryFiles(
    forNode node: LoopNode?, backend: CLISessionBackendKind? = nil,
    at location: RemoteProjectLocation, settings: GraphcodeSettings
  ) -> [String: String] {
    var files = [RemoteGraphAccess.cliInstallPath: RemoteGraphAccess.cliShimSource]
    if settings.briefsSessionsAboutTheGraph,
      let text = SessionBriefing.text(projectPath: location.projectPath)
    {
      files[RemoteGraphAccess.briefingPath(forProjectPath: location.projectPath)] = text
      if (node?.backend ?? backend) == .copilotCLI {
        files[RemoteGraphAccess.copilotInstructionsPath(forProjectPath: location.projectPath)] =
          text
      }
    }
    if let node {
      let wakeURL = NodeMemory.directory(
        forProjectPath: location.projectPath, nodeID: node.id
      ).appendingPathComponent(NodeMemory.wakeFileName)
      if let wake = try? String(contentsOf: wakeURL, encoding: .utf8) {
        files[RemoteGraphAccess.wakePath(forProjectPath: location.projectPath, nodeID: node.id)] =
          wake
      }
      // An oversized prompt (issue #57) is deliberately *not* here: it is the one file a
      // launch cannot start without, so it travels un-neutered in the create branch
      // instead — see `remotePromptDelivery`.
    }
    return files
  }

  public static func remoteBridgeStateTransfer(
    _ state: RemoteBridgeWireState, at location: RemoteProjectLocation
  ) -> (invocation: [String], input: Data)? {
    guard let data = try? JSONEncoder().encode(state) else { return nil }
    let script = RemoteGraphAccess.bridgeStateInstallerScript(
      length: data.count, sha256: GraphcodeSHA256.hex(data))
    return (
      location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(script)),
      data
    )
  }

  /// `quotedCommand`, except that arguments naming graphcode's own remote files —
  /// the `~/.graphcode/…` paths `RemoteGraphAccess` mints — keep their tilde outside
  /// the quotes as `~/'…'`, so the *remote* login shell expands it before `zmx`
  /// re-quotes the argv it received. Nothing local knows the remote home directory,
  /// and a fully-quoted `~` would reach the backend as a literal it can't open.
  /// Scoped to the `~/.graphcode/` prefix rather than any `~/` so a prompt that
  /// happens to start with a tilde is never rewritten.
  static func remoteQuotedCommand(_ argv: [String]) -> String {
    argv.map { argument in
      if argument == remoteResumeIDPlaceholder {
        return "\"$\(remoteResumeIDVariable)\""
      }
      return argument.hasPrefix("~/.graphcode/")
        ? "~/" + RemoteProjectLocation.shellQuoted(String(argument.dropFirst(2)))
        : RemoteProjectLocation.shellQuoted(argument)
    }.joined(separator: " ")
  }

  /// The additive, idempotent trust write described above. The repository path rides as
  /// an argument rather than being interpolated into the program, so a hostile path
  /// cannot become Python syntax; the whole command is neutered with `|| true` because
  /// a failed seed must never block the launch it precedes.
  static func copilotTrustSeedScript(forRemotePath remotePath: String) -> String {
    // Real config files open with `// …` comment lines Copilot writes above the JSON, so
    // a plain `json.load` fails — and, `|| true`d, failed silently for as long as this
    // script existed. The comment header is stripped for parsing and restored on write.
    let program =
      "import json,os,sys; p=os.path.expanduser('~/.copilot/config.json'); "
      + "r=open(p).read() if os.path.exists(p) else ''; "
      + "h=[l for l in r.splitlines() if l.strip().startswith('//')]; "
      + "b='\\n'.join(l for l in r.splitlines() if not l.strip().startswith('//')); "
      + "c=json.loads(b) if b.strip() else {}; "
      + "f=c.get('trustedFolders') or []; t=sys.argv[1]; "
      + "(t in f) or (f.append(t), c.update(trustedFolders=f), "
      + "open(p,'w').write('\\n'.join(h+[json.dumps(c)])+'\\n'))"
    return quotedCommand(["python3", "-c", program, remotePath]) + " 2>/dev/null || true"
  }

  /// Claude Code's twin of the Copilot seed above (`remoteEnsureInvocation`): a fresh
  /// unattended `claude` stops on its first-run trust dialog and exits 1 when nobody
  /// answers (issue #215), and the only record of the answer is
  /// `projects[<path>].hasTrustDialogAccepted = true` in `~/.claude.json` — the same
  /// consent the human gave by pointing the loop there. Plain JSON, no comment header,
  /// and `~/.claude.json` already exists on any host Claude Code has been used on, so
  /// the seed reads, adds the one key, writes back — additive and idempotent, a path
  /// argument rather than interpolation, and `|| true` for the same reason: a failed
  /// seed falls back to the dialog, answerable by opening the loop.
  static func claudeTrustSeedScript(forRemotePath remotePath: String) -> String {
    let program =
      "import json,os,sys; p=os.path.expanduser('~/.claude.json'); "
      + "c=json.load(open(p)) if os.path.exists(p) and open(p).read(1) else {}; "
      + "e=c.setdefault('projects',{}).setdefault(sys.argv[1],{}); "
      + "(e.get('hasTrustDialogAccepted') is True) or e.update(hasTrustDialogAccepted=True); "
      + "open(p,'w').write(json.dumps(c))"
    return quotedCommand(["python3", "-c", program, remotePath]) + " 2>/dev/null || true"
  }

  /// One argv as one shell-safe string — each argument quoted, so a prompt containing
  /// quotes, `$(…)`, or `;` stays one word through the remote shell exactly as it does
  /// through zmx's own quoting locally. Public because the app's remote *attach* is
  /// built from the same pieces (`GhosttyTerminalView.remoteCommand`).
  public static func quotedCommand(_ argv: [String]) -> String {
    argv.map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
  }

  /// The remote twin of the local text-then-Enter delivery, in one ssh round-trip:
  /// type, give the composer its beat, then the Enter as its own keystroke — the same
  /// paste-heuristic dance the local path does, run on the host that owns the session.
  /// `zmx send` into a session whose *task* has ended exits 0, typing the message at the
  /// husk's shell prompt and reporting a delivery nobody received (#215), and an older zmx
  /// exits 0 for a session that does not exist. So the whole delivery is gated on the same
  /// alive check the remote ensure uses, and a dead remote loop reports failure and the
  /// caller stages the message, exactly like local.
  ///
  /// `typeInOrder` as shell, because only the host can repeat one piece without a second
  /// dial. It ends with zmx's own two statuses, and prints `remoteTypingMarker` before the
  /// first piece: a link that breaks after it may have broken after the typing.
  static func remoteSendInvocation(
    _ text: String, toNode node: LoopNode, at location: RemoteProjectLocation
  ) -> [String] {
    // Framed exactly like the local path — the composer on the far side is the same
    // program with the same appetite (issue #277) — but chained into the one ssh
    // round-trip, with the same drain beat between writes.
    let sessionName = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let row = RemoteProjectLocation.shellQuoted("name=\(sessionName)\t")
    let gone =
      "gc_gone() { gc_ls=$(zmx ls 2>/dev/null) || return 1; "
      + "gc_row=$(printf '%s\\n' \"$gc_ls\" | grep \(row)); "
      + "[ -z \"$gc_row\" ] || printf '%s' \"$gc_row\" | grep -q $'\\tended='; }; "
    let send =
      "gc_send() { while :; do \(quotedCommand(["zmx", "send", sessionName])) \"$1\"; gc_code=$?; "
      + "[ $gc_code -eq 0 ] && return 0; "
      + "if [ $gc_code -eq \(zmxUnknown) ] || [ $gc_code -gt 128 ]; then return \(zmxUnknown); fi; "
      + "[ $gc_code -eq \(zmxNothingTyped) ] || return $2; "
      + "gc_gone && return \(zmxNothingTyped); "
      + "[ $(date +%s) -lt $gc_end ] || return $2; sleep 0.25; done; }; "
    let patience = { (duration: Duration) in
      "gc_end=$(($(date +%s) + \(duration.components.seconds)))"
    }
    var steps = ["printf '%s\\n' \(remoteTypingMarker)", patience(firstPiecePatience)]
    let pieces = sendWrites(text)
    for (index, piece) in (pieces + [submitKey]).enumerated() {
      if index == 1 { steps.append(patience(laterPiecesPatience)) }
      if index > 0 { steps.append(index == pieces.count ? "sleep 0.4" : "sleep 0.15") }
      let otherwise = index == 0 ? zmxNothingTyped : zmxUnknown
      steps.append("gc_send \(RemoteProjectLocation.shellQuoted(piece)) \(otherwise)")
    }
    if node.backend == .codex {
      steps.append("{ \(quotedCommand(["zmx", "set", sessionName, "presence="])) || true; }")
    }
    let script =
      aliveCheckCommand(zmxPath: "zmx", forNode: node)
      + " >/dev/null 2>&1 && "
      + ownedLaunch(
        gone + send + steps.joined(separator: " && "), of: node, at: location, dial: "send")
    return location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(script))
  }

  static let remoteTypingMarker = "graphcode-typing"

  /// ssh's own failure (255) looks the same before and after the script ran, so the marker
  /// decides it.
  static func remoteDelivery(status: Int32?, output: String) -> MessageDelivery {
    switch status {
    case 0: return .typed
    case zmxNothingTyped: return .notTyped
    case zmxUnknown: return .maybeTyped
    default: return output.contains(remoteTypingMarker) ? .maybeTyped : .notTyped
    }
  }

  static func sendRemote(
    _ text: String, to node: LoopNode, at location: RemoteProjectLocation
  ) async -> MessageDelivery {
    guard !text.isEmpty else { return .notTyped }
    RemoteProjectLocation.prepareControlSocketDirectory()
    let invocation = remoteSendInvocation(text, toNode: node, at: location)
    guard
      let session = try? PTYProcessSession(
        executable: invocation[0], arguments: Array(invocation.dropFirst()))
    else { return .notTyped }
    let result = await session.waitForExit()
    OutdatedNotices.shared.read(result.output, from: location)
    return remoteDelivery(status: result.status, output: result.output)
  }

  /// What a remote session probe learned — and the three-way split is the point.
  /// `.unreachable` (the ssh dial failed) is a fact about the *link*; `.absent` (ssh
  /// answered, no such session) is a fact about the *session*. Collapsing them is how a
  /// network drop used to read as a stopped loop.
  enum RemoteSessionStatus: Equatable {
    case unreachable
    case absent
    case exited(code: Int)
    case live(label: String?)
  }

  /// The one line of a probe's output this side parses. A marker rather than raw
  /// output because the remote login shell is interactive (`remoteLoginShellCommand`
  /// explains why) and a `~/.zshrc` is free to print whatever it likes first.
  static let remoteProbeMarker = "graphcode-status:"

  /// One ssh round-trip that answers existence and reads one label: exists-then-read as
  /// two dials would double the poll's connection count for no information.
  ///
  /// The script always exits 0 when it ran at all, so the process's exit status is left
  /// meaning exactly one thing: the transport. ssh failing (255) or the remote shell
  /// never reaching the script are `.unreachable`; what the session is up to travels on
  /// the marker line instead.
  static func remoteStatusInvocation(
    forNode node: LoopNode, label: String, at location: RemoteProjectLocation
  ) -> [String] {
    let script = remoteStatusScript(forNode: node, label: label)
    return location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(script))
  }

  /// The probe script itself, apart from the ssh wrapper, so a test can run it against a
  /// fake `zmx`.
  static func remoteStatusScript(forNode node: LoopNode, label: String) -> String {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let read = quotedCommand(["zmx", "get", name, label])
    // One `zmx ls`, classified like the local parser (`livenessProbeFragment`): `absent`
    // only when ssh answered and the session is definitely not running. A listing that
    // failed, or a row zmx could not get an answer out of, is `unknown` — which parses as
    // `.unreachable`, never as a session that is gone.
    let probe = livenessProbeFragment(zmxPath: "zmx", sessionName: name, agent: nil)
    let script =
      "\(probe); case \"$gc_lv\" in "
      + "live) echo \"\(remoteProbeMarker) live $(\(read) 2>/dev/null)\";; "
      + "absent) gc_row=$(printf '%s\\n' \"$gc_rows\" | grep -F \"${gc_tab}ended=\" | head -1); "
      + "if [ -n \"$gc_row\" ]; then "
      + "gc_done=$(printf '%s' \"$gc_row\" | sed -n 's/.*\\texit_code=\\([0-9][0-9]*\\).*/\\1/p'); "
      + "echo \"\(remoteProbeMarker) exited ${gc_done:-1}\"; "
      + "else echo '\(remoteProbeMarker) absent'; fi;; "
      + "*) echo '\(remoteProbeMarker) unknown';; esac"
    return script
  }

  static func remoteStatus(
    of node: LoopNode, label: String, at location: RemoteProjectLocation
  ) async -> RemoteSessionStatus {
    let (succeeded, output) = await collectRemoteOutput(
      remoteStatusInvocation(forNode: node, label: label, at: location), location: location)
    return parseRemoteStatus(succeeded: succeeded, output: output)
  }

  /// The last marker line wins: everything before it is `~/.zshrc` chatter, and a probe
  /// that exited 0 without ever printing the marker didn't run, which is `.unreachable`
  /// too — not proof of anything about the session.
  static func parseRemoteStatus(succeeded: Bool, output: String) -> RemoteSessionStatus {
    guard succeeded else { return .unreachable }
    let lines = output.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let marked = lines.last(where: { $0.hasPrefix(remoteProbeMarker) }) else {
      return .unreachable
    }
    let status = marked.dropFirst(remoteProbeMarker.count)
      .trimmingCharacters(in: .whitespaces)
    if status == "absent" { return .absent }
    if status.hasPrefix("exited "),
      let code = Int(status.dropFirst("exited ".count).trimmingCharacters(in: .whitespaces))
    {
      return .exited(code: code)
    }
    guard status.hasPrefix("live") else { return .unreachable }
    let label = status.dropFirst("live".count).trimmingCharacters(in: .whitespaces)
    return .live(label: label.isEmpty ? nil : label)
  }

  /// The remote read behind `presence(of:projectPath:)` — both flavours share it, and
  /// differ only in what a live-but-silent session should be called (idle for a backend
  /// whose hooks report both edges, busy for Codex — see `codexPresence`).
  static func remotePresence(
    of node: LoopNode, at location: RemoteProjectLocation,
    liveWithoutLabel: PresenceReading
  ) async -> PresenceReading {
    presenceReading(
      from: await remoteStatus(of: node, label: "presence", at: location),
      liveWithoutLabel: liveWithoutLabel)
  }

  static func presenceReading(
    from status: RemoteSessionStatus, liveWithoutLabel: PresenceReading
  ) -> PresenceReading {
    switch status {
    case .unreachable: return .unknown
    case .absent: return .absent
    case .exited(let code):
      return PresenceReading(presence: .idle, confidence: .scanned, exitCode: code)
    case .live(let label):
      guard let label, let reported = parsePresenceLabel(label) else { return liveWithoutLabel }
      return PresenceReading(presence: reported, confidence: .reported)
    }
  }

  /// Bounded retry with backoff for remote commands whose failure is overwhelmingly a
  /// transport blip — the multiplexed master redialing after a drop. Strictly for
  /// idempotent commands: ensure is create-only and kill is a no-op on a dead session,
  /// where a retried *send* could type the same message twice (its caller already has a
  /// staging fallback for the honest failure).
  static func runRemoteRetrying(
    _ invocation: [String],
    attempts: Int = 3,
    standardInput: Data? = nil,
    timeout: Duration? = nil
  ) async -> Bool {
    await runRemoteRetryingCollecting(
      invocation, attempts: attempts, standardInput: standardInput, timeout: timeout
    ).succeeded
  }

  /// Takes the place of every remote dial made below it, for tests only.
  @TaskLocal static var dialsForTests: (@Sendable ([String]) -> Bool)?

  /// `runRemoteRetrying`, keeping what the last attempt printed — ssh's own stderr is
  /// the only witness to a dial that failed before the remote script began.
  ///
  /// The input is written off the calling task: a PTY write blocks until ssh reads it,
  /// which it does only once the connection is up, and a codespace that is starting can
  /// hold that for minutes. Once the child exits its slave end closes and a pending
  /// write fails rather than waiting forever.
  static func runRemoteRetryingCollecting(
    _ invocation: [String],
    attempts: Int = 3,
    standardInput: Data? = nil,
    timeout: Duration? = nil
  ) async -> (succeeded: Bool, output: String) {
    if let dialsForTests { return (dialsForTests(invocation), "") }
    RemoteProjectLocation.prepareControlSocketDirectory()
    guard attempts > 0 else { return (false, "") }
    var output = ""
    for attempt in 1...attempts {
      guard !Task.isCancelled else { return (false, output) }
      guard
        let session = try? PTYProcessSession(
          executable: invocation[0], arguments: Array(invocation.dropFirst()))
      else { return (false, output) }
      if let standardInput {
        let text = String(decoding: standardInput, as: UTF8.self) + "\n"
        DispatchQueue.global(qos: .utility).async { session.sendInput(text) }
      }
      let result = await waitForRemoteProcess(session, timeout: timeout)
      if result.succeeded { return (true, result.output) }
      output = result.output
      if attempt < attempts, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1 << (attempt - 1)))
      }
    }
    return (false, output)
  }

  /// The ceiling on a one-shot remote read, below `GraphStore`'s 45s presence deadline so
  /// the dial is reaped by its own limit before the store stops waiting for it.
  static let remoteReadTimeout: Duration = .seconds(30)

  /// Runs a remote read whose answer is on stdout, killing the dial when it outlives
  /// `timeout` or its caller is cancelled.
  ///
  /// Only the presence read runs under `GraphStore`'s deadline; activity and summary
  /// reads had no limit at all. A Codespace dial is `gh codespace ssh`, and against a
  /// codespace that is starting gh polls the Codespaces API for up to five minutes before
  /// ssh runs — holding the poll tick, which visits every project in turn, for as long,
  /// and spending calls against the per-user rate limit the whole time (issue #480).
  ///
  /// With a codespace `location`, the read also waits its turn in `breaker`: a codespace
  /// that is down is not dialed off-schedule, and the outcome feeds the shared clock. A
  /// read its caller cancelled says nothing about the codespace and is not counted.
  static func collectRemoteOutput(
    _ invocation: [String],
    timeout: Duration = remoteReadTimeout,
    location: RemoteProjectLocation? = nil,
    breaker: CodespaceDialBreaker = .shared
  ) async -> (succeeded: Bool, output: String) {
    if let location {
      guard await CodespaceRunningCheck.shared.permits(location), await breaker.permits(location)
      else { return (false, "") }
    }
    RemoteProjectLocation.prepareControlSocketDirectory()
    guard !Task.isCancelled,
      let session = try? PTYProcessSession(
        executable: invocation[0], arguments: Array(invocation.dropFirst()))
    else { return (false, "") }
    let result = await waitForRemoteProcess(session, timeout: timeout)
    if let location, !Task.isCancelled {
      await breaker.record(location, reached: result.succeeded)
      if result.succeeded {
        Task { await CodespaceSSHUser.shared.learnIfNeeded(location) }
      } else {
        CodespaceSSHUser.forget(location)
      }
    }
    return result
  }

  private static func waitForRemoteProcess(
    _ session: PTYProcessSession, timeout: Duration?
  ) async -> (succeeded: Bool, output: String) {
    let waiter = Task { await session.waitCollectingOutput() }
    return await withTaskCancellationHandler(
      operation: {
        guard let timeout else { return await waiter.value }
        let result = await withTaskGroup(of: (succeeded: Bool, output: String)?.self) { group in
          group.addTask { await waiter.value }
          group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
          }
          let first = await group.next() ?? nil
          if first == nil {
            waiter.cancel()
            session.terminate()
          }
          group.cancelAll()
          return first
        }
        guard let result else {
          _ = await waiter.value
          return (false, "")
        }
        return result
      },
      onCancel: {
        session.terminate()
      })
  }

  static func remoteKillInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation
  ) -> [String] {
    location.sshInvocation(
      remoteCommand: location.remoteLoginShellCommand(remoteKillScript(forNode: node, at: location))
    )
  }

  static func remoteKillScript(
    forNode node: LoopNode, at location: RemoteProjectLocation
  ) -> String {
    // A session ended on purpose must not read as one a reboot killed, to the pane or to
    // `rebootProbeScript`.
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let marker = RemoteBootMarker.markerExpression(forSessionName: name)
    return ProjectOwnership.macCheckFragment(at: location)
      + "[ \"$gc_own\" = 1 ] || exit 1; rm -f \(marker); "
      + quotedCommand(["zmx"] + killArguments(forNode: node))
      + "; gc_rc=$?; " + LostSessionGuard.definition
      + "case \"$(\(LostSessionGuard.recover(zmxPath: "zmx", sessionName: name)))\" in "
      + "clear) exit \"$gc_rc\";; ended) exit 0;; *) exit 1;; esac"
  }

  static func killRemote(_ node: LoopNode, at location: RemoteProjectLocation) async {
    _ = await runRemoteRetrying(remoteKillInvocation(forNode: node, at: location))
  }

  private static func startRemote(
    _ node: LoopNode, at location: RemoteProjectLocation, onlyAfterReboot: Bool = false,
    resumeOnly: Bool = false
  ) async {
    guard executable(forNode: node, projectPath: location.projectPath) != nil else { return }
    // A codespace that is down is redialed on the shared schedule, not on every sweep.
    guard await CodespaceRunningCheck.shared.permits(location),
      await CodespaceDialBreaker.shared.permits(location)
    else {
      await StartFailures.shared.report(node.id, .notStarted)
      return
    }
    // A dial already in flight for this node is doing this job; a second one racing it
    // is how two `zmx run`s land on one session (`RemoteEnsureGate`).
    guard let lease = await RemoteEnsureGate.shared.begin(node.id) else { return }
    #if os(Windows)
      guard
        location.port == nil
          || (location.port ?? 0) > 0 && (location.port ?? 0) <= Int(UInt16.max)
      else {
        await RemoteEnsureGate.shared.end(node.id, token: lease)
        return
      }
      let authorityPort = location.port.map { UInt16($0) }
      let authority = WindowsSSHAuthority(
        user: location.user, host: location.host, port: authorityPort)
      guard
        let bridge = windowsRemoteBridgeProvider.get(),
        let state = try? await bridge.ensureForwarding(authority: authority)
      else {
        await RemoteEnsureGate.shared.end(node.id, token: lease)
        return
      }
      let bridgeState = RemoteBridgeWireState(remoteBridgeState: state)
      guard let transfer = remoteBridgeStateTransfer(bridgeState, at: location) else {
        await RemoteEnsureGate.shared.end(node.id, token: lease)
        return
      }
      let transferred = await windowsRemoteBridgePublicationGate.publish(
        authority: authority.key,
        generation: bridgeState.generation,
        timeout: WindowsRemoteBridgePublicationGate.defaultTimeout
      ) {
        await runRemoteRetrying(
          transfer.invocation,
          standardInput: transfer.input,
          timeout: WindowsRemoteBridgePublicationGate.defaultTimeout)
      }
      guard transferred else {
        await RemoteEnsureGate.shared.end(node.id, token: lease)
        return
      }
    #else
      let bridgeState: RemoteBridgeWireState? = nil
    #endif
    // macOS keeps the historical Unix-socket forward alive per host. Windows instead
    // established its authenticated loopback TCP bridge above; both paths leave the
    // delivered shim with a local endpoint and keep transport details out of launch
    // command construction.
    #if !os(Windows)
      await RemoteSocketForwarder.shared.ensureForwarding(to: location)
    #endif
    // Create only, in one round-trip — see `remoteEnsureInvocation` for why the check
    // and the run must share a shell. A failure after the retries is the same posture
    // as the local path: no UI here, the node's state stays honest, opening the loop
    // retries.
    if let ensure = remoteEnsureDial(
      forNode: node, at: location, bridgeState: bridgeState, onlyAfterReboot: onlyAfterReboot,
      resumeOnly: resumeOnly
    ) {
      let result = await runRemoteRetryingCollecting(
        ensure.invocation, standardInput: ensure.input.isEmpty ? nil : ensure.input,
        timeout: remoteEnsureDeadline)
      OutdatedNotices.shared.read(result.output, from: location)
      if !Task.isCancelled,
        let report = KeptConversation.report(
          on: node, printedBy: result.output, succeeded: result.succeeded)
      {
        await StartFailures.shared.report(node.id, report)
      }
      if result.succeeded {
        await CodespaceDialBreaker.shared.record(location, reached: true)
        await CodespaceSSHUser.shared.learnIfNeeded(location)
      } else if !Task.isCancelled {
        recordEnsureFailure(
          node: node, invocation: ensure.invocation, input: ensure.input, output: result.output)
      }
    }
    await RemoteEnsureGate.shared.end(node.id, token: lease)
  }

  /// A failed ensure, in this daemon's log. The host's dial log hears of an ensure only
  /// once its script runs, so a dial refused before that — E2BIG, auth, a host that is
  /// down — left no trace on either machine, and its loop's pane waited forever.
  static func recordEnsureFailure(
    node: LoopNode, invocation: [String], input: Data, output: String
  ) {
    let tail = String(
      output.replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .suffix(200))
    DaemonLog.shared.record(
      "remote-ensure-failed",
      [
        ("node", node.id.uuidString),
        ("argvBytes", String(invocation.map(\.utf8.count).max() ?? 0)),
        ("stdinBytes", String(input.count)),
        ("output", tail.trimmingCharacters(in: .whitespaces)),
      ])
  }

  /// Brings back the sessions of finished and attended loops that a reboot of their remote
  /// host killed (`GraphStore.ensureUnattendedSessionsAlive`). One probe dial per host names the
  /// sessions that are missing *and* were last seen alive in an earlier boot; only those
  /// are dialed again, each behind the same boot gate.
  ///
  /// On a codespace the probe runs only when a pane of that host has redialed since the
  /// last probe that answered (`redialStamp`), or the codespace answered after an outage:
  /// a codespace dial spends the human's API quota (issue #480). A plain ssh host is
  /// probed on every sweep, multiplexed over its `ControlMaster`, so its finished loops
  /// come back with no pane open.
  ///
  /// A finished loop arrives as the quiet copy the store made (`GraphStore.rebootRestoreCopy`):
  /// the create resumes the banked conversation, or opens on a note, never on the task. An
  /// attended loop — Main, turn-based — is only ever resumed, and only after its pane has
  /// had a sweep's head start (`RebootProbeGate.decide`): an open pane restores its own loop,
  /// and two launches of one session type the second into the first.
  static func restoreRebootedRemote(
    _ nodes: [LoopNode], projectPath: String, gate: RebootProbeGate = .shared
  ) async {
    guard !nodes.isEmpty, let location = RemoteProjectLocation.parse(projectPath: projectPath)
    else { return }
    let asked = Date()
    guard await gate.panesRedialed(location) else { return }
    // Whoever asked for this probe, it must not be what starts a stopped codespace.
    if location.isCodespace {
      guard await CodespaceRunningCheck.shared.isRunning(location.host) else { return }
    }
    let name = { (node: LoopNode) in
      SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    }
    let isAttended = { (node: LoopNode) in !node.isResolved }
    let probe = location.sshInvocation(
      remoteCommand: location.remoteLoginShellCommand(
        rebootProbeScript(
          forSessionNames: nodes.map(name),
          resumeOnly: Set(nodes.filter(isAttended).map(name)))))
    let (succeeded, output) = await collectRemoteOutput(probe, location: location)
    guard succeeded else { return }
    let rebooted = parseRebootProbe(output)
    let decision = await gate.decide(
      among: nodes.map(name), rebooted: rebooted,
      waiting: Set(nodes.filter(isAttended).map(name)), asked: asked, answered: Date())
    // A loop still to be launched, or launched and not yet seen running, needs another
    // probe, whoever redials.
    if decision.isSettled { await gate.probed(location, at: asked) }
    for node in nodes where decision.launch.contains(name(node)) {
      await startRemote(
        node, at: location, onlyAfterReboot: true, resumeOnly: isAttended(node))
    }
  }

  /// Touched by a remote pane's reconnect loop before every redial
  /// (`SSHReconnectLoop`), and read by `RebootProbeGate`. Per host, not per loop: one
  /// probe answers for every loop on it.
  public static func redialStamp(for location: RemoteProjectLocation) -> URL {
    SupportDirectory.url.appendingPathComponent("remote-redials", isDirectory: true)
      .appendingPathComponent("\(location.host).redial")
  }

  /// Touches `redialStamp` from the daemon: a codespace that just answered after an
  /// outage may have restarted under finished loops whose panes are closed, and nothing
  /// else would ask `restoreRebootedRemote` to probe it.
  static func markRedialed(_ location: RemoteProjectLocation) {
    let stamp = redialStamp(for: location)
    try? FileManager.default.createDirectory(
      at: stamp.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: stamp.path, contents: nil)
    try? FileManager.default.setAttributes(
      [.modificationDate: Date()], ofItemAtPath: stamp.path)
  }

  /// Whether a host's panes have redialed since its last answered probe — the only
  /// state `restoreRebootedRemote` keeps, and always yes for a plain ssh host. Stamps from
  /// before this daemon started count once, so a pane left waiting across a daemon
  /// restart is still answered.
  actor RebootProbeGate {
    static let shared = RebootProbeGate()

    private let stampFor: @Sendable (RemoteProjectLocation) -> URL
    private var probedAt: [String: Date] = [:]
    private var missingSince: [String: Date] = [:]
    private var launches: [String: Int] = [:]

    /// A session that will not stay up is left for its pane rather than launched for ever.
    static let maximumLaunches = 5

    /// Under one plain-ssh sweep, so the second probe to miss a session is the one that acts.
    static let headStart: TimeInterval = 20

    init(
      stampFor: @escaping @Sendable (RemoteProjectLocation) -> URL = {
        ZmxSessionLauncher.redialStamp(for: $0)
      }
    ) {
      self.stampFor = stampFor
    }

    func panesRedialed(_ location: RemoteProjectLocation) -> Bool {
      guard location.isCodespace else { return true }
      guard
        let touched =
          (try? FileManager.default.attributesOfItem(
            atPath: stampFor(location).path))?[.modificationDate] as? Date
      else { return false }
      guard let since = probedAt[location.host] else { return true }
      return touched > since
    }

    /// Recorded only for a probe that answered: one that failed leaves the redial
    /// pending, so the host is probed once it is back even if every pane has paused.
    func probed(_ location: RemoteProjectLocation, at date: Date) {
      probedAt[location.host] = date
    }

    /// What to launch of the sessions a probe just found `rebooted`. Those in `waiting` are
    /// held until a probe asked at least `headStart` after the answer that first missed them.
    func decide(
      among names: [String], rebooted: Set<String>, waiting: Set<String>, asked: Date,
      answered: Date
    ) -> (launch: Set<String>, isSettled: Bool) {
      var launch: Set<String> = []
      var isSettled = true
      for name in names {
        guard rebooted.contains(name) else {
          missingSince.removeValue(forKey: name)
          launches.removeValue(forKey: name)
          continue
        }
        guard launches[name, default: 0] < Self.maximumLaunches else { continue }
        isSettled = false
        let since = missingSince[name]
        missingSince[name] = since ?? answered
        if waiting.contains(name) {
          guard let since, asked.timeIntervalSince(since) >= Self.headStart else { continue }
        }
        launches[name, default: 0] += 1
        launch.insert(name)
      }
      return (launch, isSettled)
    }
  }

  /// Prints `rebooted <name>` for each session that is not running and whose boot marker
  /// names a boot other than this one — the pane's reboot verdict, made for many sessions
  /// in one shell. A host that cannot answer (no boot ID, `zmx` not up yet) prints nothing.
  ///
  /// A session that is running has its marker brought up to this boot: a pane's own restore
  /// leaves the old one, and a session the human then ended would read as one the reboot
  /// killed. `resumeOnly` names are left out when there is no conversation to resume.
  static func rebootProbeScript(
    forSessionNames names: [String], resumeOnly: Set<String> = []
  ) -> String {
    let skipped = names.filter(resumeOnly.contains).map(RemoteProjectLocation.shellQuoted)
    let needsID =
      skipped.isEmpty
      ? ""
      : "case $gc_n in \(skipped.joined(separator: "|"))) "
        + "[ -s \(PresenceHooks.remoteSessionsExpression)/\"${gc_n#\(SurfaceRef.zmxSessionPrefix)}\".id ] "
        + "|| continue;; esac; "
    let quotedNames = names.map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
    return "\(RemoteBootMarker.captureFragment); [ -n \"$gc_boot\" ] || exit 0; "
      + "gc_ls=$(zmx ls 2>/dev/null) || exit 0; gc_tab=$(printf '\\t'); "
      + "for gc_n in \(quotedNames); do "
      + "gc_last=$(cat \"$HOME/.graphcode/boots/$gc_n\" 2>/dev/null); "
      + "[ -n \"$gc_last\" ] && [ \"$gc_last\" != \"$gc_boot\" ] || continue; "
      + "printf '%s\\n' \"$gc_ls\" | grep -v -e \"${gc_tab}ended=\" "
      + "-e \"${gc_tab}err=\(deadDaemonError)${gc_tab}\" -e \"${gc_tab}err=\(deadDaemonError)\\$\" "
      + "| grep -q \"name=$gc_n$gc_tab\" "
      + "&& { printf '%s' \"$gc_boot\" >|\"$HOME/.graphcode/boots/$gc_n\"; "
      + forgetSettledAttempt(
        "\(PresenceHooks.remoteSessionsExpression)/\"${gc_n#\(SurfaceRef.zmxSessionPrefix)}\".resume"
      )
      + "continue; }; "
      + needsID + "printf 'rebooted %s\\n' \"$gc_n\"; done; exit 0"
  }

  static func parseRebootProbe(_ output: String) -> Set<String> {
    Set(
      output.split(whereSeparator: \.isNewline).compactMap { line in
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == "rebooted" else { return nil }
        return String(fields[1])
      })
  }

  enum StartOutcome: Equatable {
    /// Running, or launched, or not something this start may touch.
    case settled
    /// Nothing was launched and nothing is known to be wrong with the conversation.
    case notStarted
    /// The folder the session belongs in is not there — an external volume that has not
    /// mounted yet, after a reboot.
    case directoryMissing
    /// `resumeOnly`, and there is no conversation to resume.
    case nothingToResume
    /// There is a conversation, and what opens it ends every time.
    case failing(LaunchFailure)
  }

  /// `resumeOnly` is for a loop a human attends, or one that has finished: its earlier
  /// conversation comes back or nothing does, and its opening prompt is never replayed.
  /// `isPatient` is off for a caller that comes back by itself and has other loops waiting.
  @discardableResult
  static func start(
    _ node: LoopNode, projectPath: String? = nil, resumeOnly: Bool = false, isPatient: Bool = true
  ) async -> StartOutcome {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      await startRemote(node, at: remote, resumeOnly: resumeOnly)
      return .settled
    }
    guard ZmxLocator.isInstalled else { return .notStarted }
    if let failure = await LaunchesInFlight.shared.beginUnlessFailed(node.id) {
      return .failing(failure)
    }
    let endings = await LaunchesInFlight.shared.endings(of: node.id)
    let outcome = await startLocal(
      node, projectPath: projectPath, resumeOnly: resumeOnly, isPatient: isPatient)
    // Whoever ended the session meanwhile starts it again, or wants it ended.
    let wasEnded = await LaunchesInFlight.shared.endings(of: node.id) != endings
    if case .failing(let failure) = outcome {
      await LaunchesInFlight.shared.fail(node.id, failure)
    } else {
      await LaunchesInFlight.shared.end(node.id)
    }
    switch outcome {
    case .settled: await StartFailures.shared.report(node.id, .took)
    case .failing(let failure) where isPatient:
      await StartFailures.shared.report(node.id, .failed(failure))
    case .notStarted where isPatient && !wasEnded, .directoryMissing where isPatient:
      await StartFailures.shared.report(node.id, .notStarted)
    case .notStarted, .directoryMissing, .nothingToResume, .failing: break
    }
    return outcome
  }

  /// Without its folder a session would open in the daemon's own directory, where
  /// `claude --resume` finds no conversation — and the id of a perfectly good one would be
  /// dropped as dead.
  static func isDirectoryMissing(forNode node: LoopNode, projectPath: String?) -> Bool {
    guard let projectPath else { return false }
    guard let directory = workingDirectory(forNode: node, projectPath: projectPath) else {
      return true
    }
    return !FileManager.default.fileExists(atPath: directory)
  }

  /// Copilot banks no id of its own, so its folder's name is the id. `nil` launches a fresh
  /// conversation, so this waits for the index rather than answer early.
  static func resumableID(
    forNode node: LoopNode, index: CopilotSessionIndex? = nil
  ) async -> String? {
    if let banked = SessionIDStore.load(forNodeID: node.id) { return banked }
    guard node.backend == .copilotCLI else { return nil }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let index = index ?? .shared(for: CopilotSessionLog.stateDirectory)
    return await index.settled(name)?.lastPathComponent
  }

  private static func startLocal(
    _ node: LoopNode, projectPath: String?, resumeOnly: Bool, isPatient: Bool
  ) async -> StartOutcome {
    if RemoteDaemons.isServing {
      do {
        _ = try ZshLocator.requireExecutablePath()
      } catch {
        DialLog.record(
          session: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
          dial: "ensure", event: "missing-zsh")
        DaemonLog.shared.record("missing-zsh", [("error", error.localizedDescription)])
        return .notStarted
      }
    }
    let zmxPath = ZmxLocator.binaryURL.path
    let wd = workingDirectory(forNode: node, projectPath: projectPath)
    if isDirectoryMissing(forNode: node, projectPath: projectPath) {
      DialLog.record(
        session: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
        dial: "ensure", event: "skipped-no-directory")
      return .directoryMissing
    }

    // Same atomic check-or-create as the remote path (`remoteEnsureInvocation`): one
    // `zmx ls` and `zmx run` in one shell, so the app's own `zmx attach` cannot slip in
    // between and create the session first. Without this, a `zmx run` that loses the
    // race types the entire launch command into the now-live agent's input — the
    // `/bin/zsh -i` leak in the Copilot input bar. The check is husk-aware: a session
    // whose task ended is no session a keystroke can reach, so the run branch relaunches
    // it — this is what lets an ensure, a send, or the sweep wake a loop that died
    // unattended (issue #215), which a `zmx get` check could never do. And it is
    // unknown-aware (`launchDecisionScript`): a session `zmx` could not get an answer
    // out of is skipped, not launched into.
    let bankedID = await resumableID(forNode: node)
    // Codex only: its notify hook can bank a thread Codex never persisted, and resuming
    // that id fails over to a fresh launch (#346).
    let sessionID =
      node.backend == .codex
      ? CodexThreadResolver.threadID(forNodeID: node.id, banked: bankedID) : bankedID
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    if let sessionID,
      let resumeArgs = resumeArguments(
        forNode: node, sessionID: sessionID, projectPath: projectPath)
    {
      if SessionNaming.resumeDisplayName(
        forTitle: node.title, nodeID: node.id, backend: node.backend, projectPath: projectPath)
        != nil
      {
        SessionNaming.recordLaunchTitle(for: node)
      }
      // `zmx run -d` reports that the *session* exists, not that what it launched
      // survived: `claude --resume` against a transcript its retention expired dies
      // within a second — and the wrapper shell it was typed with stays behind, a
      // husk that answers `zmx get` — so the ensure returns 0 having achieved
      // nothing. Nothing else notices — the card keeps saying `running` while
      // the loop is gone, and the next ensure retries the same dead ID, because
      // (unlike the remote path) the local one never consumed it. So look again, and
      // the ID goes only when the backend itself says that it knows no such conversation
      // (`KeptConversation`). Anything else that ends the agent is tried again, later each
      // time, and then told to the human. A resume that took is left alone, and its
      // `SessionStart` hook has already rebanked the same ID.
      let endings = await LaunchesInFlight.shared.endings(of: node.id)
      var isFirst = true
      let (verdict, exitCode) = await tryToResume(
        sessionID, of: node.backend, isPatient: isPatient,
        launch: {
          let launch: @Sendable () async -> Bool = {
            // The loop may have been ended while this waited for its turn.
            guard await LaunchesInFlight.shared.endings(of: node.id) == endings else {
              return false
            }
            return await atomicCheckOrRun(
              sessionName: name, agent: readinessAgent(forNode: node), runArguments: resumeArgs,
              zmxPath: zmxPath, workingDirectory: wd,
              logFragment: DialLog.fragment(session: name, dial: "ensure", event: "resume"),
              stampCommand: agentLabelCommand(zmxPath: zmxPath, forNode: node))
          }
          defer { isFirst = false }
          return isFirst ? await launch() : await LaunchTurns.again(launch)
        },
        look: { launched in
          try? await Task.sleep(for: .seconds(launched ? resumeSettleSeconds : 1))
          let state = await sessionTaskState(node, fresh: true)
          let died = resumeRanAndDied(
            launched: launched, state: state, leavesShell: !NodDirectStart.isDirect(resumeArgs))
          return (state, died)
        },
        lastWords: { await lastWords(ofSessionNamed: name) },
        inTrouble: {
          await StartFailures.shared.report(
            node.id, .trouble(KeptConversation.failure(of: node, exitCode: $0)))
        },
        pause: { seconds in
          for _ in 0..<seconds {
            try? await Task.sleep(for: .seconds(1))
            guard await LaunchesInFlight.shared.endings(of: node.id) == endings else {
              return false
            }
          }
          return true
        })
      switch verdict {
      case .took, .retry:
        return .settled
      case .notStarted:
        DialLog.record(session: name, dial: "ensure", event: "resume-not-started")
        if resumeOnly { await clearHusk(of: node, sessionNamed: name) }
        return .notStarted
      case .failing:
        DialLog.record(session: name, dial: "ensure", event: "resume-failed")
        await clearHusk(of: node, sessionNamed: name)
        return .failing(KeptConversation.failure(of: node, exitCode: exitCode))
      case .gone:
        DialLog.record(session: name, dial: "ensure", event: "resume-gone")
      }
      if resumeOnly {
        await clearHusk(of: node, sessionNamed: name)
        return .nothingToResume
      }
      SessionIDStore.remove(forNodeID: node.id)
    }
    if resumeOnly { return .nothingToResume }
    // Asked for only now: a Main loop with no opening note has no fresh launch to describe,
    // and still has a conversation to resume.
    guard let runArgs = arguments(forNode: node, projectPath: projectPath) else {
      return .notStarted
    }
    // The local half of the trust seed the remote ensure has always done: without it a
    // fresh unattended Copilot parks its opening prompt behind the folder-trust dialog
    // and swallows anything typed at it — the first pass included (`CopilotTrust`).
    // Claude Code has its own first-run dialog of the same shape ("Is this a project you
    // created or one you trust?"), which a fresh unattended `claude` exits 1 on — same
    // seed, its own config file (`ClaudeCodeTrust`, issue #215).
    if let directory = wd {
      switch node.backend {
      case .copilotCLI: CopilotTrust.ensureTrusted(directory: directory)
      case .claudeCode: ClaudeCodeTrust.ensureTrusted(directory: directory)
      case .codex, .openCode, .pi, .antigravity, .nod: break
      }
    }
    // Noted *before* the launch: the first pass below waits for a Copilot session
    // directory that was not already there, which is how it tells a session it just
    // started from one this ensure found already running.
    let copilotSessionBefore =
      firstPassMessage(for: node) != nil
      ? await CopilotSessionLog.settledDirectory(forSessionNamed: name)?.lastPathComponent : nil
    SessionNaming.recordLaunchTitle(for: node)
    await atomicCheckOrRun(
      sessionName: name, agent: readinessAgent(forNode: node), runArguments: runArgs,
      zmxPath: zmxPath, workingDirectory: wd,
      logFragment: DialLog.fragment(session: name, dial: "ensure", event: "fresh"),
      stampCommand: agentLabelCommand(zmxPath: zmxPath, forNode: node))
    await kickOffFirstPass(
      of: node, sessionNamed: name, projectPath: projectPath, after: copilotSessionBefore)
    return .settled
  }

  /// The message that gives a Copilot time-based loop the pass its schedule will not give
  /// it for another whole interval, or `nil` for a node that needs no such thing.
  ///
  /// `/loop` is an alias of Copilot's `/every`, and `/every` submits its prompt *after*
  /// the interval has elapsed — documented behaviour, not a bug in it. So an hourly loop
  /// arms correctly and then does nothing for an hour, which from the outside is
  /// indistinguishable from a loop that never started. The directive stays the thing the
  /// session opens with (it must lead its message to be a command at all, see
  /// `SessionPrompt`); this types the same task in afterwards as ordinary input.
  ///
  /// Nothing to do for a heartbeat node — the daemon holds that timer and drives the
  /// first beat itself — or for any backend whose recurrence is not a scheduler.
  static func firstPassMessage(for node: LoopNode) -> String? {
    guard node.backend == .copilotCLI, node.loopType == .timeBased,
      node.effectiveHeartbeatInterval == nil, let prompt = node.sessionPrompt
    else { return nil }
    return SessionPrompt.firstPass(of: prompt)
  }

  /// Types that first pass in, once the session it belongs to is there to receive it.
  ///
  /// Two things had to change after the first attempt shipped and the pass still did not
  /// arrive. It waited for a *new* Copilot session directory and did nothing at all if
  /// none appeared — but which process launches a node's session is a race (the daemon if
  /// it got there first, the app's terminal view if the node was opened before it did,
  /// `GhosttyTerminalView.agentCommand`), and a session the ensure found already running
  /// produces no new directory. And a probe that finds nothing must still send: the loop
  /// is armed either way, so the cost of not sending is an idle interval and the cost of
  /// sending is one pass — which is the pass being asked for.
  ///
  /// What stops it repeating is the marker (`NodeMemory.firstPassMarker`), which records
  /// the session that was served rather than the fact of serving: a new Copilot session
  /// has a new directory and is never mistaken for one already given its pass, and a
  /// daemon restart over the same session sends nothing.
  ///
  /// Every branch is written to the dial log, because the failure this replaces was
  /// invisible from outside — the loop simply sat there, and nothing said whether the
  /// message had been skipped, timed out, or refused.
  private static func kickOffFirstPass(
    of node: LoopNode, sessionNamed name: String, projectPath: String?, after previous: String?
  ) async {
    guard let message = firstPassMessage(for: node), let projectPath else { return }
    Task {
      guard await FirstPassTickets.shared.claim(node.id) else { return }
      defer { Task { await FirstPassTickets.shared.release(node.id) } }
      let deadline = Date().addingTimeInterval(firstPassWaitSeconds)
      var observed: String?
      while Date() < deadline, observed == nil {
        if case .found(let current) = await CopilotSessionLog.lookup(name),
          current.lastPathComponent != previous
        {
          observed = current.lastPathComponent
        } else {
          try? await Task.sleep(for: .seconds(firstPassPollSeconds))
        }
      }
      // The session this pass would belong to: the one that just appeared, the one that
      // was already running when the ensure found it, or — when Copilot's own state
      // directory tells us nothing — the node itself, served once.
      let session = observed ?? previous ?? "unknown"
      guard NodeMemory.firstPassMarker(projectPath: projectPath, nodeID: node.id) != session
      else {
        DialLog.record(session: name, dial: "first-pass", event: "already-served")
        return
      }
      // `unknown` types nothing either, and is logged as what it is.
      switch await sessionTaskState(node, fresh: true) {
      case .alive: break
      case .unknown:
        DialLog.record(session: name, dial: "first-pass", event: "unknown-session")
        return
      case .absent, .exited:
        DialLog.record(session: name, dial: "first-pass", event: "no-session")
        return
      }
      // The directory appears as Copilot opens its session, well before its composer can
      // take input — a fixed settle here made delivery flaky: type during boot and the
      // keystrokes are eaten, landing the pass a retry cycle late or not at all. The
      // signal that boot is over is the session's own scrollback echoing the opening
      // prompt: Copilot renders it only once the UI that also owns the composer is up.
      // A session that never shows it still gets the send — the timeout is a pause, not
      // a veto — and says so in the dial log.
      let ready = await waitUntilScrollbackShows(
        message, sessionNamed: name, deadline: Date().addingTimeInterval(firstPassReadySeconds))
      if !ready { DialLog.record(session: name, dial: "first-pass", event: "not-ready") }
      // Sent, then *verified*: a `zmx send` reports only that the keystrokes reached
      // the PTY, and a Copilot mid-boot — or parked at a dialog the trust seed could
      // not prevent — swallows them whole. The `user.message` event Copilot writes on
      // submission is the proof the pass became a turn; absent, the send is repeated.
      var attempt = 0
      var confirmed = false
      while attempt < firstPassAttempts, !confirmed {
        attempt += 1
        let delivery = await send(message, to: node, projectPath: projectPath)
        if delivery == .notTyped { break }
        let verifyDeadline = Date().addingTimeInterval(firstPassVerifySeconds)
        while Date() < verifyDeadline, !confirmed {
          confirmed = await CopilotSessionLog.hasUserMessage(
            containing: message, inSessionNamed: name)
          if !confirmed { try? await Task.sleep(for: .seconds(firstPassPollSeconds)) }
        }
        if delivery == .maybeTyped { break }
      }
      if confirmed {
        NodeMemory.recordFirstPass(session, projectPath: projectPath, nodeID: node.id)
      }
      DialLog.record(
        session: name, dial: "first-pass",
        event: confirmed
          ? (attempt > 1 ? "sent-after-retry" : "sent")
          : (attempt > 0 ? "undelivered" : "send-failed"))
    }
  }

  /// Holds a `/rename` until typing it can't collide with anything. The first pass types
  /// outside `GraphStore`'s per-session chain, and its text would land in the name; a
  /// question Copilot is waiting on would take the keystrokes as its answer
  /// (`CopilotSessionLog.awaitingDecision`). `false` once the wait runs out: a name that
  /// stays stale costs far less than either collision.
  static func awaitRenameWindow(
    of node: LoopNode, projectPath: String?, polls: Int = renameWindowPolls,
    interval: Duration = renameWindowInterval
  ) async -> Bool {
    for poll in 0..<polls {
      if poll > 0 { try? await Task.sleep(for: interval) }
      if await !FirstPassTickets.shared.isClaimed(node.id),
        await !CopilotSessionLog.awaitingDecision(of: node, projectPath: projectPath)
      {
        return true
      }
    }
    DialLog.record(
      session: SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName,
      dial: "rename", event: "window-closed")
    return false
  }

  /// Eighteen reads over three minutes: longer than a whole first pass or a slow opening,
  /// and few enough that a remote dialog nobody answers costs little.
  static let renameWindowPolls = 18
  static let renameWindowInterval: Duration = .seconds(10)

  /// The verification window per attempt is generous next to the instant write Copilot
  /// actually does, and the attempt count is small: three swallowed sends in a row means
  /// something structural, not something a fourth send fixes.
  static let firstPassAttempts = 3
  static let firstPassVerifySeconds: TimeInterval = 6
  static let firstPassReadySeconds: TimeInterval = 30

  /// Polls the session's scrollback until `text` has been rendered in it. Whitespace is
  /// collapsed out of both sides before matching, because the terminal wraps long lines
  /// wherever its width dictates — the one guarantee is the characters, not the layout.
  private static func waitUntilScrollbackShows(
    _ text: String, sessionNamed name: String, deadline: Date
  ) async -> Bool {
    while Date() < deadline {
      if let scrollback = sessionScrollback(named: name),
        scrollbackShows(text, in: scrollback)
      {
        return true
      }
      try? await Task.sleep(for: .seconds(firstPassPollSeconds))
    }
    return false
  }

  /// Whether the program asks something that Enter would answer: a new model, an update, a
  /// folder to trust. A screen that cannot be read counts as one.
  static func showsDialog(_ node: LoopNode, projectPath: String? = nil) async -> Bool {
    guard node.backend != .nod else { return false }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      let look = remote.sshInvocation(
        remoteCommand: remote.remoteLoginShellCommand("zmx history \(name) | tail -n 60"))
      let (succeeded, screen) = await collectRemoteOutput(look, location: remote)
      return !succeeded || showsDialog(screen)
    }
    let screen = await withDeadline(.seconds(5)) {
      await Task.detached { sessionScrollback(named: name) }.value
    }
    return (screen ?? nil).map(showsDialog) ?? true
  }

  /// A question ends the screen with its hint. Under a chat's own last words, which may ask
  /// for Enter too, there are always the composer and a status line.
  static func showsDialog(_ screen: String) -> Bool {
    let last = screen.split(whereSeparator: \.isNewline)
      .last { $0.contains { $0.isLetter || $0.isNumber } }?.lowercased()
    guard let last, last.contains("enter") else { return false }
    return ["confirm", "continue", "select"].contains { last.contains($0) }
  }

  static func scrollbackShows(_ text: String, in scrollback: String) -> Bool {
    let needle = String(text.filter { !$0.isWhitespace }.prefix(48))
    guard !needle.isEmpty else { return false }
    return scrollback.filter { !$0.isWhitespace }.contains(needle)
  }

  /// `zmx history <name>` — the session's rendered scrollback. A plain pipe rather than
  /// a PTY: history is a one-shot dump, and this is read on a poll.
  private static func sessionScrollback(named name: String) -> String? {
    let process = Process()
    process.executableURL = ZmxLocator.binaryURL
    process.arguments = ["history", name]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = DiscardedStream.handle()
    do { try process.runWithOpenSignals() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    try? pipe.fileHandleForReading.close()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// Long enough for a cold `copilot` to open its session, short enough that a pass sent
  /// without ever seeing one is still early in the interval it is standing in for.
  static let firstPassWaitSeconds: TimeInterval = 45
  static let firstPassPollSeconds: TimeInterval = 0.5
  static let firstPassSettleSeconds: TimeInterval = 3

  /// One first-pass message per node at a time. Two ensure ticks that both see a fresh
  /// session would otherwise type the task in twice.
  private actor FirstPassTickets {
    static let shared = FirstPassTickets()
    private var claimed: Set<UUID> = []
    func claim(_ id: UUID) -> Bool { claimed.insert(id).inserted }
    func release(_ id: UUID) { claimed.remove(id) }
    func isClaimed(_ id: UUID) -> Bool { claimed.contains(id) }
  }

  /// How long a resumed session has to still be there before its launch counts as taken.
  /// Long enough that a dying `claude --resume` is already gone, short enough that a
  /// genuinely dead ID costs one of these per ensure rather than a wasted minute.
  /// Public because the app's launch path makes the same judgement with the same number
  /// (`GhosttyTerminalView.localResumeOrFreshCommand`).
  public static let resumeSettleSeconds: UInt64 = 5

  /// A resume that failed is not always a session that vanished: `claude --resume`
  /// against a dead transcript exits, and the wrapper shell `zmx run` typed it with
  /// stays at its prompt — a husk that answers `zmx get` and once read as a resume that
  /// took. Judged by `sessionTaskState`, so both the vanished session and the husk
  /// count as the death they are.
  ///
  /// Only a session that is definitely not running counts as dead: one `zmx` could not get
  /// an answer out of has not been shown to have died, and calling it dead drops the
  /// banked conversation id and launches a second agent beside it.
  static func resumeDied(after state: SessionTaskState) -> Bool {
    switch state {
    case .absent, .exited: return true
    case .alive, .unknown: return false
    }
  }

  enum ResumeVerdict: Equatable {
    case took
    case retry
    case notStarted
    case failing
    case gone
  }

  static let resumeAttempts = 3
  /// Whether a resume took, judged together with whether this ensure launched anything.
  ///
  /// The state alone is not enough. An ensure that launched nothing — the session was
  /// live, or the listing failed — says nothing about the conversation, yet one missed
  /// listing afterwards used to drop a live loop's id, and the next reboot started it over.
  /// And a launch that leaves no session at all never reached the backend: `zmx run` types
  /// the agent into a shell that outlives it, so an agent that ran and died leaves an ended
  /// task (`exited`), not an absence. Windows `zmx` runs the agent directly, so there an
  /// absence is all a dead one leaves, and so it is for a Nod that was started directly.
  static func resumeRanAndDied(
    launched: Bool, state: SessionTaskState, leavesShell: Bool = true
  ) -> Bool {
    guard launched, resumeDied(after: state) else { return false }
    #if os(Windows)
      return true
    #else
      return state != .absent || !leavesShell
    #endif
  }

  static func resumeVerdict(
    state: SessionTaskState, attempt: Int, deaths: Int, mostDeaths: Int = resumePauses.count + 1
  ) -> ResumeVerdict {
    guard resumeDied(after: state) else { return .took }
    if deaths >= mostDeaths { return .failing }
    return attempt - deaths < resumeAttempts ? .retry : .notStarted
  }

  private static func lastWords(ofSessionNamed name: String) async -> String {
    let said = await withDeadline(.seconds(5)) {
      await Task.detached { sessionScrollback(named: name) }.value
    }
    return (said ?? nil) ?? ""
  }

  /// Ends the shell a dead resume leaves behind, so that opening the loop reaches the
  /// pane's own resume-or-fresh choice instead of attaching to it. Only an ended task:
  /// a pane may have opened a live session under the same name since.
  private static func clearHusk(of node: LoopNode, sessionNamed name: String) async {
    guard case .exited = await sessionTaskState(node, fresh: true) else { return }
    _ = await killConfirmingDeath(sessionNamed: name)
  }

  /// The one launch at a time a session name allows, across the daemon and the app: a
  /// directory, because `mkdir` is the atomic test-and-set both shells have.
  ///
  /// `zmx run` cannot be told "only if absent". Between the listing that found no session
  /// and the run, an opening pane can create it, and the run then types its whole launch
  /// command into the agent the pane started.
  static func launchClaim(forSessionNamed name: String) -> String {
    SupportDirectory.url.appendingPathComponent("launching", isDirectory: true)
      .appendingPathComponent(name).path
  }

  /// `launchDecisionScript`, run only while holding the claim. A pane that holds it is
  /// starting this very session, so losing the claim is a skip, never a wait.
  static func claimedLaunchScript(_ script: String, claim: String, sessionName: String) -> String {
    let path = RemoteProjectLocation.shellQuoted(claim)
    return takeClaimFragment(claim)
      + "if ! mkdir \(path) 2>/dev/null; then "
      + DialLog.fragment(session: sessionName, dial: "ensure", event: "skipped-claimed")
      + "; exit 0; fi; trap 'rmdir '\(RemoteProjectLocation.shellQuoted(path))' 2>/dev/null' EXIT; "
      + script
  }

  /// Makes room for a claim: its parent, and the end of one whose holder was killed.
  private static func takeClaimFragment(_ claim: String) -> String {
    let path = RemoteProjectLocation.shellQuoted(claim)
    let parent = RemoteProjectLocation.shellQuoted((claim as NSString).deletingLastPathComponent)
    return "mkdir -p \(parent) 2>/dev/null; "
      + "find \(path) -maxdepth 0 -mmin +2 -exec rmdir {} \\; 2>/dev/null; "
  }

  /// The pane's half: waits out a daemon launch, which is a listing and a run, then holds
  /// the claim until `zmx attach` — which does not return while the pane is open — has had
  /// time to create the session. Never blocks an opening pane for longer than the wait.
  public static func paneClaimFragment(sessionName: String) -> String {
    let claim = launchClaim(forSessionNamed: sessionName)
    let path = RemoteProjectLocation.shellQuoted(claim)
    return takeClaimFragment(claim)
      + "gc_n=0; until mkdir \(path) 2>/dev/null; do gc_n=$((gc_n+1)); "
      + "[ \"$gc_n\" -ge 100 ] && break; sleep 0.1; done; "
      + "[ \"$gc_n\" -ge 100 ] || { (sleep 3; rmdir \(path)) >/dev/null 2>&1 & }; "
  }

  /// Returns whether this call launched the session.
  ///
  /// `logFragment` rides inside the run branch, so an ensure whose check found the
  /// session alive records nothing — the dial log holds decisions, not ticks. A skipped
  /// launch (`unknown`, or a listing that could not be taken) is a decision too, and is
  /// logged as one.
  ///
  /// The decision is made from ONE `zmx ls` (`launchDecisionScript`), launching only on a
  /// definite absent or ended task: a session `zmx` merely could not get an answer out of
  /// is not a session to type a launch command into.
  @discardableResult
  private static func atomicCheckOrRun(
    sessionName: String, agent: String?, runArguments: [String],
    zmxPath: String, workingDirectory: String?, logFragment: String? = nil,
    stampCommand: String? = nil
  ) async -> Bool {
    #if os(Windows)
      // Windows zmx receives argv directly. POSIX shell quoting turns paths and prompts
      // into literal single-quoted text under cmd.exe, so launch the provider without a
      // shell. zmx rejects a duplicate session atomically, which stays the backstop; the
      // decision to try at all is made from one listing, as the POSIX script does.
      let listing = await boundedListing()
      guard
        shouldLaunch(
          after: sessionTaskState(
            lsStatus: listing?.status, lsOutput: listing?.output ?? "", sessionName: sessionName))
      else {
        DialLog.record(session: sessionName, dial: "ensure", event: "skipped")
        return false
      }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: zmxPath)
      process.arguments = runArguments
      if let workingDirectory {
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
      }
      process.standardOutput = DiscardedStream.handle()
      process.standardError = DiscardedStream.handle()
      var launched = false
      do {
        try process.run()
        await Task.detached { process.waitUntilExit() }.value
        launched = process.terminationStatus == 0
      } catch {}
      await SessionListing.shared.noteChanged()
      return launched
    #else
      let script = launchDecisionScript(
        zmxPath: zmxPath, sessionName: sessionName, agent: agent,
        run: quotedCommand([zmxPath] + runArguments) + " && echo \(launchedMarker)",
        logFragment: logFragment, stampCommand: stampCommand)
      let isDirect = NodDirectStart.isDirect(runArguments)
      if isDirect { NodLoginVariables.shared.renew() }
      let output = await runBounded(
        script: claimedLaunchScript(
          script, claim: launchClaim(forSessionNamed: sessionName), sessionName: sessionName),
        workingDirectory: workingDirectory, deadline: launchDeadline,
        environment: isDirect ? NodLoginVariables.shared.environment : [:])
      await LaunchTurns.terminalIsClosed()
      if output == nil {
        DialLog.record(session: sessionName, dial: "ensure", event: "skipped-timeout")
      }
      await SessionListing.shared.noteChanged()
      return output?.contains(launchedMarker) == true
    #endif
  }

  private static let launchedMarker = "graphcode-launched"

  /// The total wall-clock bound on a launch decision. `zmx ls` has none of its own: zmx
  /// limits each session probe (1 s connect, 5 s read), so a listing takes as long as every
  /// session on the machine adds up to, and a launch waits on it. A decision that did not
  /// finish in time is a skip, never a launch: the shell script is terminated, and the one
  /// thing it could have run after a slow listing is not run.
  static let launchDeadline: Duration = .seconds(60)

  /// A remote ensure dial's ceiling, delivery included, so one wedged host cannot hold the
  /// sweep. A dial that outlives it is killed and counts as a failed attempt, never as a
  /// reason to launch.
  static let remoteEnsureDeadline: Duration = .seconds(120)

  /// `zmx ls` under `launchDeadline`; `nil` (which reads as `unknown`) when it was not done
  /// in time or could not run.
  static func boundedListing(deadline: Duration = launchDeadline) async -> ZmxResult? {
    await withDeadline(deadline) { await listSessions() } ?? nil
  }

  #if !os(Windows)
    /// Runs a launch script under `/bin/sh`, waits at most `deadline` for it, and returns
    /// what it printed. `nil` means the deadline passed and the script was terminated.
    static func runBounded(
      script: String, workingDirectory: String?, deadline: Duration,
      environment: [String: String] = [:]
    ) async -> String? {
      guard
        let session = try? PTYProcessSession(
          executable: "/bin/sh", arguments: ["-c", script], workingDirectory: workingDirectory,
          extraEnvironment: environment)
      else { return "" }
      let result = await withDeadline(deadline) { await session.waitCollectingOutput() }
      guard let result else {
        session.terminate()
        return nil
      }
      return result.output
    }
  #endif

  /// A launch is made only for a session that is definitely not there: no row, a daemon
  /// that refused the connection, or a task that ended. A live one is left alone, and an
  /// unknown one (a listing that failed, or a row `zmx` could not get an answer out of)
  /// waits for the next tick.
  static func shouldLaunch(after state: SessionTaskState) -> Bool {
    startGate(for: state) == .launch
  }

  /// One `zmx ls` taken into a shell variable, and the row for this session classified from
  /// that single snapshot into `gc_lv`:
  /// - `live`: a running task (and, when an agent is named, its readiness label);
  /// - `unlabelled`: a running task that carries no agent label at all (agent named only);
  /// - `mismatch`: a running task labelled for a different agent (agent named only). It is
  ///   still a running task: nothing may be typed into it, so it is never launched into;
  /// - `unknown`: an `err=` row other than `ConnectionRefused` (matched exactly);
  /// - `lsfail`: the listing itself failed;
  /// - `lost`: no row, but a living zmx process of this session (`LostSessionGuard`);
  /// - `absent`: no row or a refused daemon and no such process, or an ended task — the only
  ///   states a launch is made from.
  /// Each extraction ends `|| :` so the fragment is safe under `sh -e` (the remote login
  /// shell): `grep` exits 1 on no match, which is the common case here, not an error. Nothing
  /// relies on `pipefail`.
  /// Every row naming the session counts, and they aggregate like `parseSessionTaskState`:
  /// unknown over live over absent. Row anchoring and the tab-preceded fields mirror the
  /// Swift parser, so a command line that merely contains `err=` or another session's name
  /// is not read as one. `sessionName` and `agent` are node-id and backend-name shaped (no
  /// quoting characters), as everywhere else this module embeds them in a pattern.
  static func livenessProbeFragment(zmxPath: String, sessionName: String, agent: String?)
    -> String
  {
    let zmx = RemoteProjectLocation.shellQuoted(zmxPath)
    let row = "^([^=]*[[:space:]])?name=\(sessionName)(${gc_tab}|\\$)"
    let refused = "${gc_tab}err=\(deadDaemonError)(${gc_tab}|\\$)"
    var fragment =
      "gc_tab=$(printf '\\t'); gc_lv=lsfail; "
      + "if gc_ls=$(\(zmx) ls 2>/dev/null); then "
      + "gc_rows=$(printf '%s\\n' \"$gc_ls\" | grep -E \"\(row)\" || :); "
      + "if printf '%s\\n' \"$gc_rows\" | grep -F \"${gc_tab}err=\" "
      + "| grep -v -E \"\(refused)\" | grep -q .; then gc_lv=unknown; else "
      + "gc_live=$(printf '%s\\n' \"$gc_rows\" "
      + "| grep -v -e \"${gc_tab}err=\" -e \"${gc_tab}ended=\" -e \"${gc_tab}exit_code=\" || :); "
      + "if [ -z \"$gc_live\" ]; then gc_lv=absent; "
    if let agent {
      fragment +=
        "elif printf '%s\\n' \"$gc_live\" "
        + "| grep -q -E \"${gc_tab}\(agentLabelKey)=\(agent)(${gc_tab}|\\$)\"; then gc_lv=live; "
        + "elif printf '%s\\n' \"$gc_live\" | grep -q -F \"${gc_tab}\(agentLabelKey)=\"; "
        + "then gc_lv=mismatch; else gc_lv=unlabelled; "
    } else {
      fragment += "else gc_lv=live; "
    }
    return fragment + "fi; fi; fi; " + LostSessionGuard.definition
      + "if [ \"$gc_lv\" = absent ] "
      + "&& ! printf '%s\\n' \"$gc_rows\" | grep -q -F \"${gc_tab}ended=\"; then "
      + "case \"$(\(LostSessionGuard.look(zmxPath: zmxPath, sessionName: sessionName)))\" in "
      + "clear) ;; living) gc_lv=lost;; *) gc_lv=unknown;; esac; fi"
  }

  /// For `lost`: a session no listing shows, although its process lives. Turned into `absent`
  /// only once that process is gone.
  static func recoverLostFragment(zmxPath: String, sessionName: String) -> String {
    let log = { DialLog.fragment(session: sessionName, dial: "ensure", event: $0) }
    return "if [ \"$gc_lv\" = lost ]; then "
      + "case \"$(\(LostSessionGuard.recover(zmxPath: zmxPath, sessionName: sessionName)))\" in "
      + "clear) gc_lv=absent;; ended) \(log("lost-ended")); gc_lv=absent;; "
      + "listed) \(log("skipped-listed-again"));; "
      + "*) \(log("skipped-unreachable"));; esac; fi"
  }

  /// Ends a remote session whose task is over before another launch, going by the listing
  /// just taken (`gc_rows`).
  ///
  /// `zmx run` types into the shell such a session leaves behind, but the zmx daemon scans
  /// the new output together with the tail of the old, finds the old exit marker there, and
  /// goes on reporting the task as ended. The agent now running reads as dead, and the next
  /// sweep types its launch command into it. An attached pane loses its session to this and
  /// redials (`GhosttyTerminalView.remoteAgentScripts`). What it said last is kept in
  /// `gc_said`, for `resumeOrFreshScript`.
  static func endFinishedSessionFragment(sessionName: String) -> String {
    "gc_said=; if printf '%s\\n' \"$gc_rows\" | grep -q -F \"${gc_tab}ended=\"; then "
      + "gc_said=$(\(quotedCommand(["zmx", "history", sessionName])) 2>/dev/null "
      + "| tail -n 60 | tr -d '[:space:]'); "
      + "\(quotedCommand(["zmx", "kill", sessionName])) >/dev/null 2>&1; gc_n=0; "
      + "while \(quotedCommand(["zmx", "get", sessionName])) >/dev/null 2>&1 "
      + "&& [ \"$gc_n\" -lt 30 ]; do sleep 0.1; gc_n=$((gc_n+1)); done; fi; "
  }

  /// The local check-or-run: `livenessProbeFragment`'s one listing, then — live: nothing;
  /// unlabelled live Codex session: stamp it, never relaunch; unknown, a failed listing or a
  /// live session of another agent: log and skip; absent: log and launch. Switching a live
  /// session to another backend needs a confirmed kill in a later step, never a `run`. The stamp rides in the run branch too, after the
  /// launch it describes and only if that launch was made.
  static func launchDecisionScript(
    zmxPath: String, sessionName: String, agent: String?, run: String,
    logFragment: String?, stampCommand: String?
  ) -> String {
    let launch = stampCommand.map { "\(run) && { \($0) || true; }" } ?? run
    let log = { (event: String) in
      DialLog.fragment(session: sessionName, dial: "ensure", event: event)
    }
    let adopt = stampCommand.map { "{ \($0) || true; }" } ?? ":"
    return livenessProbeFragment(zmxPath: zmxPath, sessionName: sessionName, agent: agent)
      + "; " + recoverLostFragment(zmxPath: zmxPath, sessionName: sessionName)
      + "; case \"$gc_lv\" in "
      + "live) exit 0;; "
      + "unlabelled) \(adopt); exit 0;; "
      + "unknown) \(log("skipped-unknown")); exit 0;; "
      + "lsfail) \(log("skipped-ls-failed")); exit 0;; "
      + "mismatch) \(log("skipped-agent-mismatch")); exit 0;; "
      + "absent) :;; "
      + "*) exit 0;; "
      + "esac; "
      + (logFragment.map { "\($0); " } ?? "") + launch
  }

}

extension ZmxSessionLauncher {
  /// One `zmx ls`, shared by everyone asking about local sessions at about the same time.
  ///
  /// A listing probes every session on the machine, one at a time — and the workspaces
  /// share one zmx directory, so that is every workspace's sessions. Asked once per node,
  /// a presence pass cost N listings of N probes each, and a send took a listing of its
  /// own before typing a key; on a starved machine either took longer than the CLI waits.
  ///
  /// So a reader is handed a listing that is fresh enough rather than a new one:
  /// - during a presence pass (`beginPass`/`endPass`), any listing started since the
  ///   pass began — one per pass, and a send arriving mid-pass shares it;
  /// - otherwise, one started within `reuseWindow`;
  /// - and a listing still being taken is joined rather than duplicated.
  /// None started before the last session this process started or killed
  /// (`noteChanged`) is reused, so a launch's own check never reads a listing older than
  /// the launch. `passReuseLimit` bounds how stale a long pass's listing can get.
  actor SessionListing {
    static let shared = SessionListing()

    private let take: @Sendable () async -> ZmxResult?
    private let reuseWindow: Duration
    private let passReuseLimit: Duration
    private let clock = ContinuousClock()
    private var latest: (startedAt: ContinuousClock.Instant, result: ZmxResult?)?
    private var inFlight: (startedAt: ContinuousClock.Instant, task: Task<ZmxResult?, Never>)?
    private var changedAt: ContinuousClock.Instant?
    private var passStartedAt: ContinuousClock.Instant?
    private var openPasses = 0
    private(set) var listingsTaken = 0

    init(
      reuseWindow: Duration = .seconds(2),
      passReuseLimit: Duration = .seconds(30),
      take: @escaping @Sendable () async -> ZmxResult? = { await listSessions() }
    ) {
      self.reuseWindow = reuseWindow
      self.passReuseLimit = passReuseLimit
      self.take = take
    }

    /// `fresh` asks for a listing started from now on — joined by later readers, never
    /// satisfied by an earlier one.
    func listing(fresh: Bool = false) async -> ZmxResult? {
      let now = clock.now
      // Nothing started before these may answer at all; a listing still being taken
      // finishes after the reader asked, so only these bound joining it.
      let floor = [changedAt, passStartedAt].compactMap { $0 }.max()
      let joinBound = fresh ? now : floor
      var reuseBound = passStartedAt.map { max($0, now - passReuseLimit) } ?? now - reuseWindow
      if let floor { reuseBound = max(reuseBound, floor) }
      if !fresh, let latest, latest.startedAt >= reuseBound { return latest.result }
      // A listing that has run longer than a pass may reuse one is hung, not slow; it
      // is left to its own caller rather than stalling everyone who joins it.
      if let inFlight,
        inFlight.startedAt >= max(joinBound ?? now - passReuseLimit, now - passReuseLimit)
      {
        return await inFlight.task.value
      }
      let startedAt = clock.now
      let take = self.take
      let task = Task { await take() }
      inFlight = (startedAt, task)
      listingsTaken += 1
      let result = await task.value
      if inFlight?.startedAt == startedAt { inFlight = nil }
      if latest.map({ $0.startedAt <= startedAt }) ?? true { latest = (startedAt, result) }
      return result
    }

    func noteChanged() {
      changedAt = clock.now
    }

    func beginPass() {
      if openPasses == 0 { passStartedAt = clock.now }
      openPasses += 1
    }

    func endPass() {
      openPasses = max(0, openPasses - 1)
      if openPasses == 0 { passStartedAt = nil }
    }
  }
}
