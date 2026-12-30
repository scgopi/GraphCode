import Foundation

/// The lifecycle hooks a backend runs to report what its session is doing, and the file
/// they are handed to it in.
///
/// This is the write half of a channel that only ever had a reader.
/// `ZmxSessionLauncher.presence(of:)` has always known how to read `zmx get <session>
/// presence`, but nothing wrote that label, so every reading fell through to
/// `.idle`/`.heuristic` and `LoopState` was the only signal any surface had. A goal loop
/// is `.running` from creation until something resolves it, so its card read RUNNING
/// whether its agent was working or had finished an hour ago — which is the complaint
/// this exists to answer, not a cosmetic one: `.running` is also what the attention
/// rollup and `MessageBus.deliverability` key off.
///
/// **graphcode writes its own settings file rather than editing the human's.** The
/// obvious route — hooks in `~/.claude/settings.json` — is a file people hand-edit and
/// commit, and `ZmxSessionLauncher`'s note that "graphcode does not install those hooks
/// itself" was really a refusal to write there. `claude --settings <file>` loads an
/// *additional* source, which makes the question moot: the hooks live under
/// `~/.graphcode/` and apply to exactly the sessions graphcode launches.
public enum PresenceHooks {
  /// Written hook files live here, one per backend that has a hook mechanism.
  public static var directory: URL {
    SupportDirectory.url.appendingPathComponent("hooks", isDirectory: true)
  }

  public static func file(forBackend backend: CLISessionBackendKind) -> URL {
    directory.appendingPathComponent("\(backend.rawValue).json")
  }

  /// OpenCode's reporter, a plugin rather than a hook script, kept beside the config
  /// that names it — see `OpenCodePresencePlugin`.
  public static var openCodePluginFile: URL {
    directory.appendingPathComponent("opencode-presence.js")
  }

  /// pi's reporter, an extension handed to the session by path with `-e` — see
  /// `PiPresenceExtension`.
  public static var piExtensionFile: URL {
    directory.appendingPathComponent("pi-presence.js")
  }

  /// The `PreToolUse` reporter, kept as a file next to the settings that name it: it is a
  /// dozen lines of `case` and `sed`, and `zmx` types a launch command into a tty capped
  /// at `MAX_CANON` — the same reason the settings themselves travel by path.
  public static var activityScriptFile: URL {
    directory.appendingPathComponent("activity.sh")
  }

  /// The `Stop`/`SessionEnd` usage reporter, a file for the same `MAX_CANON` reason.
  public static var usageScriptFile: URL {
    directory.appendingPathComponent("usage.sh")
  }

  /// The `Notification` reporter — the one hook whose meaning depends on its payload.
  public static var notificationScriptFile: URL {
    directory.appendingPathComponent("notification.sh")
  }

  /// Syncs loop title updates into Claude Code via `hookSpecificOutput.sessionTitle` on
  /// `SessionStart` and `UserPromptSubmit`.
  public static var sessionTitleScriptFile: URL {
    directory.appendingPathComponent("session-title.sh")
  }

  /// Codex's `notify` program, a file so the `-c` override that names it stays a path —
  /// inlined, the script alone overran the typed line once a briefing rode beside it.
  public static var codexNotifyScriptFile: URL {
    directory.appendingPathComponent("codex-notify.sh")
  }

  /// Which of a backend's lifecycle events mean what, in the backend's own event names.
  ///
  /// `nil` for a backend with no hook mechanism at all, which is the honest answer for
  /// Copilot — its presence has to come from somewhere else entirely rather than from a
  /// hook file it would ignore.
  ///
  /// `SubagentStop` is deliberately absent from Claude Code's list: it fires when a
  /// *sub*-agent finishes while the main agent is still working, so reporting idle there
  /// would blank the card in the middle of a fan-out. `PreToolUse` is there for the
  /// opposite reason — a loop woken by its own `/loop` or `/schedule` never submits a
  /// user prompt, so without it a self-driving loop would stay idle through work it is
  /// visibly doing.
  ///
  /// `SessionStart` is idle because opening a session starts no turn: Claude Code runs it to
  /// completion before the prompt it was launched with, whose `UserPromptSubmit` then says
  /// busy. Reported as busy, a loop resumed without a prompt stayed that way until someone
  /// typed into it, holding every follow-up and heartbeat meant for it.
  static func events(forBackend backend: CLISessionBackendKind) -> [(String, Presence)]? {
    switch backend {
    case .claudeCode:
      return [
        ("SessionStart", .idle),
        ("UserPromptSubmit", .busy),
        ("PreToolUse", .busy),
        ("Notification", .awaitingInput),
        ("Stop", .idle),
        ("SessionEnd", .absent),
      ]
    case .copilotCLI, .codex, .openCode, .pi, .antigravity, .nod:
      // OpenCode and pi report through a plugin, not through a hooks table — see
      // `OpenCodePresencePlugin`. Antigravity's hooks are its own file format
      // (`AntigravityPresenceHooks`). Nod's runtime reports its own events.
      return nil
    }
  }

  /// The `SessionStart` sources that report a presence. `compact` is left out because it also
  /// fires in the middle of a turn, so whatever was last reported still holds.
  static let sessionOpeningSources = "startup|resume|clear|fork"

  /// One hook body: report a presence, and never fail.
  ///
  /// `exit 0` is load-bearing rather than tidy — Claude Code reads a hook's exit status,
  /// and a non-zero one from `Stop` blocks the very stop it was reporting. The
  /// `$ZMX_SESSION` guard covers the case where this file reaches a session graphcode
  /// didn't start: there is no session store to write into, and `zmx set` against a name
  /// that doesn't exist is an error a human would see on their own terminal.
  ///
  /// `clearingActivity` drops the activity label in the same write, and every event
  /// except `PreToolUse` asks for it. Only a tool call knows what a session is doing; the
  /// moment it answers, stops, or ends, the last thing it was doing is a sentence about
  /// the past, and a card still reading "editing LoopNode.swift" under an IDLE pill is
  /// exactly the stale claim the presence work removed from the pill itself.
  static func report(_ presence: Presence, zmxPath: String, clearingActivity: Bool = false)
    -> String
  {
    // `k=` is how `zmx` removes a label, so this is one process, not two.
    let labels = "presence=\(presence.rawValue)" + (clearingActivity ? " activity=" : "")
    return "if [ -n \"$ZMX_SESSION\" ]; then \(singleQuoted(zmxPath)) set \"$ZMX_SESSION\" "
      + "\(labels) >/dev/null 2>&1; fi; exit 0"
  }

  /// The `PreToolUse` body that runs `activityScript`, guarded so a missing file is a
  /// no-op rather than a hook error printed on the human's own turn.
  ///
  /// Left as a second command beside the presence report rather than folded into the
  /// script: presence is the signal the pill, the attention rollup and `MessageBus` all
  /// key off, and it must not stop being reported because a `sed` in the reporter of a
  /// nicety went wrong.
  static func reportActivity(scriptPath: String) -> String {
    "if [ -r \(scriptPath) ]; then /bin/sh \(scriptPath); fi; exit 0"
  }

  /// The `Notification` body: the reporter decides from the payload, and a missing
  /// reporter falls back to what every notification meant before it existed —
  /// `awaitingInput`, the state a human is shown when a loop needs them. Falling back
  /// to *that* rather than to nothing is deliberate: a loop that genuinely asked a
  /// question must never become invisible because a script was not there.
  static func reportNotification(scriptPath: String, zmxPath: String) -> String {
    "if [ -r \(scriptPath) ]; then /bin/sh \(scriptPath); else "
      + "\(report(.awaitingInput, zmxPath: zmxPath, clearingActivity: true)); fi; exit 0"
  }

  /// What a `Notification` means, by its kind (issue #306).
  ///
  /// Claude Code fires a `Notification` for several unrelated things and names which in
  /// `notification_type`. Mapping every one to `awaitingInput` was the defect: about a
  /// minute after a turn ends it sends `idle_prompt` — "still idle" — and that flipped
  /// every resting loop to *needs a human*. Staged follow-ups and Mailroom wakes deliver
  /// only on `presence == idle`, so for any Claude Code loop idle over a minute, which
  /// is most loops most of the time, `mail watch` and `node send --follow-up` silently
  /// delivered nothing (0 of 18 measured), and the sidebar said NEEDS YOU of a loop that
  /// needed nobody.
  ///
  /// The mapping errs the other way on purpose. Only `idle_prompt` confirms idle.
  /// `permission_prompt` and `elicitation_dialog` are a real question to the human and
  /// stay `awaitingInput`; `auth_success` is neither and leaves presence alone; and a
  /// kind this script does not know — including no kind at all, from a Claude Code that
  /// predates the field — keeps today's behaviour, because the failure on that side is
  /// worse: a loop that genuinely needs someone, invisible.
  static func notificationScript(zmxPath: String) -> String {
    """
    # Written by graphcode. Reports what a Claude Code notification means for this
    # session's presence: idle_prompt confirms idle; a real prompt to the human is
    # awaitingInput; anything unknown is treated as one, never as idle.
    [ -n "$ZMX_SESSION" ] || exit 0
    payload=$(head -c 4096 | tr '\\n' ' ')
    kind=$(printf '%s' "$payload" |
      sed -n 's/.*"notification_type"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p')
    case "$kind" in
      idle_prompt) presence=idle ;;
      auth_success) exit 0 ;;
      *) presence=awaitingInput ;;
    esac
    \(singleQuoted(zmxPath)) set "$ZMX_SESSION" "presence=$presence" activity= >/dev/null 2>&1
    exit 0
    """
  }

  /// The `Stop`/`SessionEnd` body that runs `usageScript`, guarded the same way and for
  /// the same reasons as `reportActivity` — and kept beside the presence report rather
  /// than folded in, so token accounting going wrong can never stop presence being
  /// reported.
  static func reportUsage(scriptPath: String) -> String {
    "if [ -r \(scriptPath) ]; then /bin/sh \(scriptPath); fi; exit 0"
  }

  static func reportSessionTitle(event: String, scriptPath: String) -> String {
    "if [ -r \(scriptPath) ]; then /bin/sh \(scriptPath) \(event); fi; exit 0"
  }

  /// Delivers graphcode's desired title to Claude Code via `hookSpecificOutput.sessionTitle`.
  ///
  /// Uses a three-way comparison against the last applied title so an in-session `/rename`
  /// is never overwritten, skips `UserPromptSubmit` in ~5ms via `cmp` when already synced,
  /// and streams stdin in linear O(N) time with `RS="\""` under `LC_ALL=C awk` (skipping
  /// unneeded string values like large prompts without building them, and using no
  /// `python3` dependency that could trigger macOS's CLT stub dialog).
  static func sessionTitleScript(
    sessionsDirectory: String = localSessionsExpression,
    rampFlagPath: String = localSessionNamingRampExpression
  ) -> String {
    #"""
    # Written by graphcode. Keeps Claude Code's session title aligned with the loop title.
    [ -n "$ZMX_SESSION" ] || exit 0
    [ -f \#(rampFlagPath) ] || exit 0
    event="$1"
    [ "$event" = "SessionStart" ] || [ "$event" = "UserPromptSubmit" ] || exit 0
    node_id="${ZMX_SESSION#\#(SurfaceRef.zmxSessionPrefix)}"
    [ "$node_id" != "$ZMX_SESSION" ] || exit 0
    sessions_dir=\#(sessionsDirectory)
    title_file="$sessions_dir/$node_id.title"
    applied_file="$sessions_dir/$node_id.applied-title"
    [ -s "$title_file" ] || exit 0
    if [ "$event" = "UserPromptSubmit" ] && [ -r "$applied_file" ] && cmp -s "$title_file" "$applied_file" 2>/dev/null; then
      exit 0
    fi
    tmp_file="$applied_file.tmp.$$"
    GC_EVENT="$event" GC_TITLE="$title_file" GC_APPLIED="$applied_file" GC_TMP="$tmp_file" \
    LC_ALL=C awk '
      function init_tables(    i, h) {
        h = "0123456789abcdef"
        for (i = 1; i <= 16; i++) {
          hexv[substr(h, i, 1)] = i - 1
          hexv[toupper(substr(h, i, 1))] = i - 1
        }
        for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i)
        ctl[sprintf("%c", 8)] = "\\b"; ctl[sprintf("%c", 12)] = "\\f"
        ctl["\n"] = "\\n"; ctl["\r"] = "\\r"; ctl["\t"] = "\\t"
      }
      function read_file(path,    s, line, first, rc, c, saved_rs) {
        saved_rs = RS; RS = "\n"
        s = ""; first = 1
        while ((rc = (getline line < path)) > 0) {
          s = first ? line : (s "\n" line)
          first = 0
        }
        if (rc == 0) close(path)
        RS = saved_rs
        while (length(s) > 0) {
          c = substr(s, length(s), 1)
          if (c == "\n" || c == "\r") s = substr(s, 1, length(s) - 1)
          else break
        }
        return s
      }
      function write_tmp(path, val) {
        printf "%s", val > path
        close(path)
      }
      function json_escape(s,    out, i, n, c) {
        out = ""; n = length(s)
        for (i = 1; i <= n; i++) {
          c = substr(s, i, 1)
          if (c == "\\") out = out "\\\\"
          else if (c == "\"") out = out "\\\""
          else if (c in ctl) out = out ctl[c]
          else out = out c
        }
        return "\"" out "\""
      }
      function trailing_bs(s,    n, k) {
        n = length(s); k = 0
        while (k < n && substr(s, n - k, 1) == "\\") k++
        return k
      }
      function utf8(cp) {
        if (cp < 128) return sprintf("%c", cp)
        if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + (cp % 64))
        if (cp < 65536) {
          return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + (int(cp / 64) % 64), 128 + (cp % 64))
        }
        return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + (int(cp / 4096) % 64),
          128 + (int(cp / 64) % 64), 128 + (cp % 64))
      }
      function hex4(s, p,    k, ch, v) {
        v = 0
        for (k = 0; k < 4; k++) {
          ch = substr(s, p + k, 1)
          if (!(ch in hexv)) return -1
          v = v * 16 + hexv[ch]
        }
        return v
      }
      function unescape(s,    out, bs, n, c, cp, lo) {
        if (index(s, "\\") == 0) return s
        out = ""
        while ((bs = index(s, "\\")) > 0) {
          if (bs > 1) out = out substr(s, 1, bs - 1)
          n = length(s)
          if (bs == n) { bad = 1; return "" }
          c = substr(s, bs + 1, 1)
          if (c == "\"" || c == "\\" || c == "/") { out = out c; s = substr(s, bs + 2) }
          else if (c == "b") { out = out sprintf("%c", 8); s = substr(s, bs + 2) }
          else if (c == "f") { out = out sprintf("%c", 12); s = substr(s, bs + 2) }
          else if (c == "n") { out = out "\n"; s = substr(s, bs + 2) }
          else if (c == "r") { out = out "\r"; s = substr(s, bs + 2) }
          else if (c == "t") { out = out "\t"; s = substr(s, bs + 2) }
          else if (c == "u") {
            if (bs + 5 > n) { bad = 1; return "" }
            cp = hex4(s, bs + 2)
            if (cp < 0) { bad = 1; return "" }
            s = substr(s, bs + 6)
            if (cp >= 55296 && cp <= 56319 && substr(s, 1, 2) == "\\u" && length(s) >= 6) {
              lo = hex4(s, 3)
              if (lo >= 56320 && lo <= 57343) {
                cp = 65536 + (cp - 55296) * 1024 + (lo - 56320)
                s = substr(s, 7)
              }
            }
            out = out utf8(cp)
          } else { bad = 1; return "" }
        }
        return out s
      }
      BEGIN {
        RS = "\""
        init_tables()
        in_str = 0; depth = 0; started = 0; done = 0; bad = 0
        state = 0
        cur_key = ""; capture = 0; str_buf = ""; str_first = 1
        source = ""; session_title = ""
      }
      {
        if (bad) next
        if (done) { bad = 1; next }
        if (!in_str) {
          chunk = $0
          gsub(/[ \t\n\r]+/, "", chunk)
          n = length(chunk)
          for (i = 1; i <= n; i++) {
            c = substr(chunk, i, 1)
            if (done) { bad = 1; break }
            if (!started) {
              if (c == "{") { started = 1; depth = 1; state = 0; continue }
              bad = 1; break
            }
            if (c == "{" || c == "[") {
              if (depth == 1) {
                if (state != 2) { bad = 1; break }
                state = 3
              }
              depth++
            } else if (c == "}" || c == "]") {
              depth--
              if (depth < 0) { bad = 1; break }
              if (depth == 0) {
                if (c != "}" || (state != 0 && state != 3)) { bad = 1; break }
                done = 1
              }
            } else if (depth == 1) {
              if (c == ":") {
                if (state != 1) { bad = 1; break }
                state = 2
              } else if (c == ",") {
                if (state != 3) { bad = 1; break }
                state = 0
              } else if (state == 2) {
                state = 3
              }
            }
          }
          if (bad) next
          if (!done) {
            if (depth == 1 && state != 0 && state != 2) { bad = 1; next }
            if (depth == 1 && (state == 0 || cur_key == "source" || cur_key == "session_title")) {
              capture = 1
            } else {
              capture = 0
            }
            str_buf = ""; str_first = 1
            in_str = 1
          }
        } else {
          if (capture) {
            str_buf = str_first ? $0 : (str_buf "\"" $0)
            str_first = 0
          }
          if (trailing_bs($0) % 2 == 1) next
          in_str = 0
          if (depth == 1) {
            if (state == 0) {
              cur_key = unescape(str_buf)
              state = 1
            } else if (state == 2) {
              if (cur_key == "source") source = unescape(str_buf)
              else if (cur_key == "session_title") session_title = unescape(str_buf)
              cur_key = ""
              state = 3
            }
          }
          str_buf = ""; str_first = 1
        }
      }
      END {
        if (bad || !done || in_str) exit 0
        event = ENVIRON["GC_EVENT"]
        if (event == "SessionStart" && source != "startup" && source != "resume" && source != "fork") {
          exit 0
        }
        desired = read_file(ENVIRON["GC_TITLE"])
        if (desired == "") exit 0
        applied = read_file(ENVIRON["GC_APPLIED"])
        if (desired == session_title) {
          if (applied != desired) write_tmp(ENVIRON["GC_TMP"], desired)
          exit 0
        }
        if (session_title != "" && session_title != applied) exit 0
        write_tmp(ENVIRON["GC_TMP"], desired)
        printf "{\"hookSpecificOutput\":{\"hookEventName\":%s,\"sessionTitle\":%s}}\n",
          json_escape(event), json_escape(desired)
      }
    ' 2>/dev/null
    if [ -f "$tmp_file" ]; then
      mv -f "$tmp_file" "$applied_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null
    fi
    exit 0
    """#
  }

  /// This session's cumulative token spend, summed from its own transcript — the write
  /// half of `LoopNode.usage`, which shipped with a reader (`ZmxSessionLauncher.usage`),
  /// a rollup, a cost panel, and — once budgets landed — an *enforcer*, and nothing at
  /// all that wrote it. `UsageSample`'s docs said "install a hook that runs `zmx set
  /// usage=inputTokens=…`", and no such hook could even work: a `zmx` label value takes
  /// only `[A-Za-z0-9._-]`, so the documented format was unstorable. This writes the
  /// `key.value_key.value` form `UsageSample.parse` reads for exactly that reason.
  ///
  /// The transcript is the source because it is the only thing on disk the backend
  /// itself wrote per turn: every assistant record carries its `usage` block, and the
  /// literal `"input_tokens":` match cannot collide with the `cache_…_input_tokens`
  /// keys (their preceding byte is `_`, not `"`), which are summed separately below —
  /// a budget is spent by what the API metered, cache reads included.
  ///
  /// **One count per message, not per line.** Claude Code writes one JSONL record per
  /// content block — a turn with text plus three tool calls is four records — and
  /// every record repeats the same message-level `usage`. A naive line-sum therefore
  /// overcounted roughly 2× (measured on a real transcript: 1,524,855 vs 768,566 after
  /// dedup), tripping budgets at half their stated bound. Records dedup on the
  /// message `id` (`"id":"msg_…"`), and a record with a usage block but no such id —
  /// not a shape Claude Code writes today — still counts rather than silently
  /// vanishing.
  ///
  /// Runs on `Stop` — once per turn, when the spend just changed — never per tool call:
  /// it reads the whole transcript, and `PreToolUse` frequency would price it wrong.
  /// Cannot fail and cannot block, same contract as every hook here: every path exits 0.
  static func usageScript(zmxPath: String) -> String {
    """
    # Written by graphcode. Reports this session's token spend, for the usage rollup
    # and goal budgets.
    [ -n "$ZMX_SESSION" ] || exit 0
    payload=$(head -c 4096 | tr '\\n' ' ')
    transcript=$(printf '%s' "$payload" |
      sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p')
    [ -r "$transcript" ] || exit 0
    label=$(awk '
      function grab(key,    s, t, n) {
        n = 0
        s = $0
        while (match(s, key "[0-9]+")) {
          t = substr(s, RSTART, RLENGTH)
          gsub(/[^0-9]/, "", t)
          n += t
          s = substr(s, RSTART + RLENGTH)
        }
        return n
      }
      {
        if (match($0, /"id":"msg_[A-Za-z0-9]+"/)) {
          id = substr($0, RSTART, RLENGTH)
          if (seen[id]++) next
        }
        input += grab("\\"input_tokens\\":")
        input += grab("\\"cache_creation_input_tokens\\":")
        input += grab("\\"cache_read_input_tokens\\":")
        output += grab("\\"output_tokens\\":")
      }
      END { if (input + output > 0) printf "input.%d_output.%d", input, output }
    ' "$transcript" 2>/dev/null)
    [ -n "$label" ] || exit 0
    \(singleQuoted(zmxPath)) set "$ZMX_SESSION" "usage=$label" >/dev/null 2>&1
    exit 0
    """
  }

  /// What the session is doing, in its own words, derived from the `PreToolUse` payload
  /// on stdin — `"editing LoopNode.swift"`, `"running make check"`.
  ///
  /// This is the write half of `LoopNode.activity`, which shipped with a reader, a card
  /// row and a fallback, and nothing at all that wrote it. Without it every busy loop's
  /// card said RUNNING over the sentence it was created with, however long ago that was
  /// and whatever it had moved on to since.
  ///
  /// **Why the value is encoded.** A `zmx` label store is `k=v` pairs separated by spaces
  /// and its parser takes only `[A-Za-z0-9._-]` in a value, so `activity=editing Loop.swift`
  /// silently stores `editing`. Every disallowed byte becomes a space, every space becomes
  /// `_20` and every literal underscore `_5F` — percent-encoding with `_` for `%`, since
  /// `%` is no more allowed than a space is. `ZmxSessionLauncher.decodedActivity` reads it
  /// back.
  ///
  /// **It cannot fail and it cannot block.** A `PreToolUse` hook exiting 2 blocks the tool
  /// call it was only trying to describe, and any other non-zero exit prints a hook error
  /// over the human's session. Every path here ends `exit 0`. The payload is read with
  /// `head -c` for the same reason: a `Write` of a large file arrives here in full, and
  /// this is not the place to spend it.
  static func activityScript(zmxPath: String) -> String {
    """
    # Written by graphcode. Reports what this session is doing, for its card in the graph.
    [ -n "$ZMX_SESSION" ] || exit 0
    payload=$(head -c 4096 | tr '\\n' ' ')
    field() {
      printf '%s' "$payload" |
        sed -n "s/.*\\"$1\\"[[:space:]]*:[[:space:]]*\\"\\([^\\"]*\\)\\".*/\\1/p"
    }
    tool=$(field tool_name)
    case "$tool" in
      Edit|Write|MultiEdit|NotebookEdit) target=$(field file_path); phrase="editing ${target##*/}" ;;
      Read) target=$(field file_path); phrase="reading ${target##*/}" ;;
      Bash|BashOutput) phrase="running $(field command)" ;;
      Grep) phrase="searching for $(field pattern)" ;;
      Glob) phrase="looking for $(field pattern)" ;;
      WebSearch) phrase="searching the web for $(field query)" ;;
      WebFetch) target=$(field url); target=${target#*//}; phrase="reading ${target%%/*}" ;;
      Task|Agent) phrase="delegating $(field description)" ;;
      Skill) phrase="running the $(field skill) skill" ;;
      TodoWrite|TaskCreate|TaskUpdate) phrase="planning" ;;
      mcp__*) phrase="using ${tool##*__}" ;;
      "") phrase="" ;;
      *) phrase="using $tool" ;;
    esac
    encoded=$(printf '%s' "$phrase" | cut -c1-64 |
      sed 's/_/_5F/g' | tr -c 'A-Za-z0-9._-' ' ' | tr -s ' ' |
      sed 's/^ *//; s/ *$//; s/ /_20/g')
    \(singleQuoted(zmxPath)) set "$ZMX_SESSION" "activity=$encoded" >/dev/null 2>&1
    exit 0
    """
  }

  /// Captures Claude Code's session ID for `--resume` after a reboot.
  ///
  /// `$CLAUDE_CODE_SESSION_ID` is set by Claude Code in its own process environment, so
  /// every hook script inherits it; a version that doesn't export it still sends
  /// `session_id` in the hook's stdin JSON, which is read instead. The node UUID is
  /// extracted from `$ZMX_SESSION` (`graphcode-<UUID>`), and the ID is written to the
  /// `SessionIDStore` path. Skipped for a session graphcode didn't start.
  ///
  /// `sessionsDirectory` is shell *text*, not a path, for the same reason
  /// `remotePathExpression` is one: a hook that runs on another machine has to name that
  /// machine's home directory, and only a shell there can expand it. A hook file carrying
  /// this Mac's `/Users/<me>/.graphcode` wrote nothing at all on a Codespace, where
  /// `/Users` doesn't exist and the agent user can't create it.
  /// The pointer is overwritten every session start, and the `.history` line beside it
  /// is what makes that recoverable: `<epoch> <session-id> <cwd>`, appended and never
  /// rewritten. See `SessionIDStore.historyFile` for the failure that motivated it.
  /// Written before the pointer so a history line can never be missing for an ID the
  /// pointer already names.
  static func captureSessionID(sessionsDirectory: String) -> String {
    "[ -n \"$ZMX_SESSION\" ] || exit 0; i=\"$CLAUDE_CODE_SESSION_ID\"; "
      + "[ -n \"$i\" ] || i=$(sed -n "
      + "'s/.*\"session_id\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p' | head -n 1); "
      + "[ -n \"$i\" ] || exit 0; node_id=\"${ZMX_SESSION#\(SurfaceRef.zmxSessionPrefix)}\"; "
      + "mkdir -p \(sessionsDirectory); printf '%s %s %s\\n' \"$(date +%s)\" \"$i\" \"$PWD\" "
      + ">> \(sessionsDirectory)/\"$node_id\".history 2>/dev/null; "
      + "printf '%s' \"$i\" > \(sessionsDirectory)/\"$node_id\".id; exit 0"
  }

  /// Where `captureSessionID` writes, as the shell text each side needs: a quoted
  /// absolute path locally (the `SessionIDStore` directory), a `$HOME` expression
  /// remotely.
  static var localSessionsExpression: String {
    singleQuoted(SupportDirectory.url.appendingPathComponent("sessions", isDirectory: true).path)
  }

  public static let remoteSessionsExpression = "\"$HOME/.graphcode/sessions\""

  /// Where `activityScript` lands, in the same two shapes and for the same reason.
  static var localActivityScriptExpression: String {
    singleQuoted(activityScriptFile.path)
  }

  public static let remoteActivityScriptExpression = "\"$HOME/.graphcode/hooks/activity.sh\""

  /// Where `usageScript` lands, in the same two shapes again.
  static var localUsageScriptExpression: String {
    singleQuoted(usageScriptFile.path)
  }

  public static let remoteUsageScriptExpression = "\"$HOME/.graphcode/hooks/usage.sh\""

  /// Where `notificationScript` lands, in the same two shapes.
  static var localNotificationScriptExpression: String {
    singleQuoted(notificationScriptFile.path)
  }

  static var localSessionTitleScriptExpression: String {
    singleQuoted(sessionTitleScriptFile.path)
  }

  static var localSessionNamingRampExpression: String {
    singleQuoted(SessionNaming.rampFlag.path)
  }

  public static let remoteNotificationScriptExpression =
    "\"$HOME/.graphcode/hooks/notification.sh\""

  public static let remoteOpenCodeConfigPath = "$HOME/.graphcode/hooks/openCode.json"
  public static let remotePiExtensionPath = "$HOME/.graphcode/hooks/pi-presence.js"
  public static let remotePiExtensionExpression = "\"\(remotePiExtensionPath)\""
  public static let remoteOpenCodePluginExpression =
    "\"$HOME/.graphcode/hooks/opencode-presence.js\""
  public static let remoteCodexNotifyScriptExpression = "\"$HOME/.graphcode/hooks/codex-notify.sh\""

  /// The remote twin of `SessionIDStore.file(forNodeID:)` — the file the remote
  /// `SessionStart` hook wrote, as a shell expression the ensure dial can `cat`.
  ///
  /// Composed from `remoteSessionsExpression` rather than restated: writer and reader
  /// drifting apart would not fail loudly, it would make every remote resume fall
  /// silently through to the opening prompt — the bug this whole path exists to end. The
  /// file name matches what `captureSessionID` derives from `$ZMX_SESSION` for the same
  /// reason it takes the prefix from `SurfaceRef`.
  public static func remoteSessionIDExpression(forNodeID nodeID: UUID) -> String {
    "\(remoteSessionsExpression)/\"\(nodeID.uuidString).id\""
  }

  /// What the last remote resume of this node's ID was, for the next ensure to judge
  /// (`ZmxSessionLauncher.resumeOrFreshScript`).
  public static func remoteSessionHistoryExpression(forNodeID nodeID: UUID) -> String {
    "\(remoteSessionsExpression)/\"\(nodeID.uuidString).history\""
  }

  static func remoteResumeAttemptExpression(forNodeID nodeID: UUID) -> String {
    "\(remoteSessionsExpression)/\"\(nodeID.uuidString).resume\""
  }

  /// The settings JSON for a backend, or `nil` when it has no hooks to configure.
  /// Serialized rather than interpolated so a support directory containing a quote is a
  /// path, not a syntax error.
  public static func json(
    forBackend backend: CLISessionBackendKind, zmxPath: String,
    sessionsDirectory: String? = nil, activityScriptPath: String? = nil,
    usageScriptPath: String? = nil, openCodePluginPath: String? = nil,
    notificationScriptPath: String? = nil, sessionTitleScriptPath: String? = nil,
    includeSessionTitle: Bool = true
  ) -> String? {
    if backend == .openCode {
      return OpenCodePresencePlugin.config(
        pluginPath: openCodePluginPath ?? openCodePluginFile.path)
    }
    guard let events = events(forBackend: backend) else { return nil }
    let sessions = sessionsDirectory ?? localSessionsExpression
    let script = activityScriptPath ?? localActivityScriptExpression
    let usage = usageScriptPath ?? localUsageScriptExpression
    let notification = notificationScriptPath ?? localNotificationScriptExpression
    let sessionTitle = sessionTitleScriptPath ?? localSessionTitleScriptExpression
    let hooks = events.reduce(into: [String: [Matcher]]()) { result, event in
      let isToolUse = event.0 == "PreToolUse"
      let isNotification = event.0 == "Notification" && backend == .claudeCode
      let isSessionStart = event.0 == "SessionStart" && backend == .claudeCode
      let presence = Command(
        command: isNotification
          ? reportNotification(scriptPath: notification, zmxPath: zmxPath)
          : report(event.1, zmxPath: zmxPath, clearingActivity: !isToolUse))
      var commands = isSessionStart ? [] : [presence]
      if isToolUse && backend == .claudeCode {
        commands.append(Command(command: reportActivity(scriptPath: script)))
      }
      if isSessionStart {
        commands.append(Command(command: captureSessionID(sessionsDirectory: sessions)))
      }
      if includeSessionTitle && backend == .claudeCode
        && (event.0 == "SessionStart" || event.0 == "UserPromptSubmit")
      {
        commands.append(
          Command(command: reportSessionTitle(event: event.0, scriptPath: sessionTitle)))
      }
      // Turn end and session end are when the spend just changed and the session can
      // afford a transcript read — never per tool call.
      if (event.0 == "Stop" || event.0 == "SessionEnd") && backend == .claudeCode {
        commands.append(Command(command: reportUsage(scriptPath: usage)))
      }
      result[event.0] = [Matcher(hooks: commands)]
      if isSessionStart {
        result[event.0]?.append(Matcher(matcher: sessionOpeningSources, hooks: [presence]))
      }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(Settings(hooks: hooks)) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// Writes the hook file for `backend` and returns where it landed, or `nil` when the
  /// backend has no hooks, `zmx` isn't installed to report through, or writing failed.
  ///
  /// Rewritten per launch for the same reason `SessionBriefing.write` is: it costs one
  /// small write, and it means an upgraded graphcode's hooks apply to the next session
  /// rather than to the next machine that happens to have no file yet.
  public static func write(forBackend backend: CLISessionBackendKind) -> URL? {
    guard ZmxLocator.isInstalled else { return nil }
    if backend == .pi { return writePiExtension() }
    if backend == .antigravity { return AntigravityPresenceHooks.write() }
    if backend == .codex { return writeCodexNotifyScript() }
    guard let json = json(forBackend: backend, zmxPath: ZmxLocator.binaryURL.path)
    else { return nil }
    let url = file(forBackend: backend)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      // Best-effort, and deliberately not part of the `do`: the settings must still be
      // written if this fails, because presence is the signal that matters and the hook
      // that runs this file checks it is readable first.
      try? activityScript(zmxPath: ZmxLocator.binaryURL.path)
        .write(to: activityScriptFile, atomically: true, encoding: .utf8)
      try? usageScript(zmxPath: ZmxLocator.binaryURL.path)
        .write(to: usageScriptFile, atomically: true, encoding: .utf8)
      try? notificationScript(zmxPath: ZmxLocator.binaryURL.path)
        .write(to: notificationScriptFile, atomically: true, encoding: .utf8)
      if backend == .claudeCode {
        try? sessionTitleScript()
          .write(to: sessionTitleScriptFile, atomically: true, encoding: .utf8)
      }
      if backend == .openCode {
        // Not best-effort: the config names this file, and OpenCode reports a plugin it
        // cannot load as an error in the session. No plugin means no config.
        try OpenCodePresencePlugin.source(
          zmxPath: ZmxLocator.binaryURL.path, sessionsDirectory: SessionIDStore.directory.path
        ).write(to: openCodePluginFile, atomically: true, encoding: .utf8)
      }
      try json.write(to: url, atomically: true, encoding: .utf8)
      return url
    } catch {
      // A session with no hooks is the pre-hook behaviour: presence falls back to the
      // heuristic. Failing the launch over a reporting channel would trade a weaker
      // signal for no loop at all.
      return nil
    }
  }

  /// pi takes the extension itself by path, so there is no settings file: the written
  /// extension is what `-e` names.
  private static func writePiExtension() -> URL? {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try PiPresenceExtension.source(
        zmxPath: ZmxLocator.binaryURL.path, sessionsDirectory: SessionIDStore.directory.path
      ).write(to: piExtensionFile, atomically: true, encoding: .utf8)
      return piExtensionFile
    } catch {
      return nil
    }
  }

  /// Codex's reporter, written where `codexNotifyOverride(scriptPath:)` names it.
  private static func writeCodexNotifyScript() -> URL? {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try codexNotifyScript(zmxPath: ZmxLocator.binaryURL.path)
        .write(to: codexNotifyScriptFile, atomically: true, encoding: .utf8)
      return codexNotifyScriptFile
    } catch {
      return nil
    }
  }

  // MARK: - Remote sessions

  /// Where the hooks land on a remote host — a `$HOME` expression rather than a path,
  /// because only a shell on that machine knows the home directory, and Claude Code is
  /// handed the flag inside a shell script exactly so this expands there
  /// (`ZmxSessionLauncher.loginShellInvocation`'s `scriptSuffix`).
  public static let remotePathExpression = "$HOME/.graphcode/hooks/claude-code.json"

  /// The shell fragment a remote ensure/attach runs before creating the session: writes
  /// the same hooks the local launcher writes, on the host where they will run — with
  /// the captured session ID landing in *that* host's `~/.graphcode/sessions`, which is
  /// where `ZmxSessionLauncher.remoteEnsureInvocation` reads it back to resume. `zmx` by
  /// bare name — the hook's `sh` inherits the agent's `PATH`, which came from the
  /// interactive login shell that found `zmx` in the first place (the same resolution
  /// the connection form validated). Errors are squelched: a host that can't take the
  /// write gets the pre-hook behaviour, a heuristic presence, not a failed launch. The
  /// launch still passes `--settings`; if the file has never once been written the
  /// launch fails visibly in the loop's own terminal, which beats silently running an
  /// unobservable session.
  public static func remoteWriteFragment(
    forBackend backend: CLISessionBackendKind = .claudeCode
  ) -> String? {
    if backend == .openCode {
      let source = OpenCodePresencePlugin.remoteSource(zmxPath: "zmx")
      let configPrefix = "{\"plugin\":[\""
      let configSuffix = "/.graphcode/hooks/opencode-presence.js\"]}"
      return "{ mkdir -p \"$HOME/.graphcode/hooks\""
        + " && printf '%s' \(singleQuoted(source))"
        + " > \(remoteOpenCodePluginExpression)"
        + " && printf '%s%s%s' \(singleQuoted(configPrefix)) \"$HOME\""
        + " \(singleQuoted(configSuffix)) > \"\(remoteOpenCodeConfigPath)\"; }"
        + " 2>/dev/null || true"
    }
    if backend == .pi {
      return "{ mkdir -p \"$HOME/.graphcode/hooks\""
        + " && printf '%s' \(singleQuoted(PiPresenceExtension.remoteSource(zmxPath: "zmx")))"
        + " > \(remotePiExtensionExpression); } 2>/dev/null || true"
    }
    if backend == .antigravity { return AntigravityPresenceHooks.remoteWriteFragment }
    if backend == .codex {
      let script = codexNotifyScript(zmxPath: "zmx", sessionsDirectory: remoteSessionsExpression)
      return "{ mkdir -p \"$HOME/.graphcode/hooks\""
        + " && printf '%s' \(singleQuoted(script))"
        + " > \(remoteCodexNotifyScriptExpression); } 2>/dev/null || true"
    }
    guard backend == .claudeCode else { return nil }
    guard
      let json = json(
        forBackend: .claudeCode, zmxPath: "zmx",
        sessionsDirectory: remoteSessionsExpression,
        activityScriptPath: remoteActivityScriptExpression,
        usageScriptPath: remoteUsageScriptExpression,
        notificationScriptPath: remoteNotificationScriptExpression,
        includeSessionTitle: false)
    else { return nil }
    // `|| true` so both call sites can chain it with `&&` — a failed write must never
    // block the launch it precedes. The reporters go first: the settings that name them
    // are what makes them run, and a host that takes one write and not the other should
    // fail towards a hook file pointing at a script that is already there.
    return "{ mkdir -p \"$HOME/.graphcode/hooks\""
      + " && printf '%s' \(singleQuoted(activityScript(zmxPath: "zmx")))"
      + " > \(remoteActivityScriptExpression)"
      + " && printf '%s' \(singleQuoted(usageScript(zmxPath: "zmx")))"
      + " > \(remoteUsageScriptExpression)"
      + " && printf '%s' \(singleQuoted(notificationScript(zmxPath: "zmx")))"
      + " > \(remoteNotificationScriptExpression)"
      + " && printf '%s' \(singleQuoted(json))"
      + " > \"\(remotePathExpression)\"; } 2>/dev/null || true"
  }

  /// Codex's `-c notify=…` override: the program Codex runs when a turn completes.
  ///
  /// Codex is the third shape of the same problem. It has no `--settings` to layer hooks
  /// into (its `hooks.json` mechanism exists — `hooks.managed_dir` is a real key — but its
  /// file schema is undocumented, a hand-built one was measured *not* to fire, and
  /// `BackendCapabilities` is explicit that a capability claimed on a hunch is the thing
  /// `isSpiked` exists to prevent). It has no `--name` to make its rollout log findable
  /// either. What it does have is `notify`, which fires on `agent-turn-complete` — exactly
  /// the edge a loop that has answered and gone quiet crosses, and exactly the one the
  /// graph was missing.
  ///
  /// Validated as a real key rather than assumed: `codex --strict-config` rejects an
  /// invented field outright ("unknown configuration field") and accepts this one.
  ///
  /// The value is TOML, parsed by Codex out of one argv element, and names a script file
  /// rather than carrying the script: `zmx` types the launch into a `MAX_CANON`-capped line,
  /// and the inline script left no room for the briefing, so every Codex loop launched
  /// unbriefed. Codex appends its event JSON as a further argument, `$1` to the script.
  public static func codexNotifyOverride(scriptPath: String) -> String {
    "notify=[\"/bin/sh\",\(tomlString(scriptPath))]"
  }

  /// The remote twin: only a shell on that host can expand `$HOME`, so `sh -c` does it
  /// there and forwards the event JSON (its `$0`) as the script's `$1`.
  public static let remoteCodexNotifyCommand =
    "exec /bin/sh \(remoteCodexNotifyScriptExpression) \"$0\""

  public static var remoteCodexNotifyOverride: String {
    "notify=[\"/bin/sh\",\"-c\",\(tomlString(remoteCodexNotifyCommand))]"
  }

  /// What `notify` runs: its thread ID is persisted under the node ID so only that node
  /// can resume it after the zmx session disappears, then the turn end is reported.
  static func codexNotifyScript(zmxPath: String, sessionsDirectory: String? = nil) -> String {
    let sessions = sessionsDirectory ?? localSessionsExpression
    return "i=$(printf '%s' \"$1\"|sed -n "
      + "'s/.*\"thread-id\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p'); "
      + "n=\"${ZMX_SESSION#\(SurfaceRef.zmxSessionPrefix)}\"; d=\(sessions); "
      + "if [ -n \"$i\" ]&&[ \"$n\" != \"$ZMX_SESSION\" ];then mkdir -p \"$d\"; "
      + "printf '%s %s %s\\n' \"$(date +%s)\" \"$i\" \"$PWD\" "
      + ">>\"$d/$n.history\" 2>/dev/null; printf %s \"$i\">\"$d/$n.id\"; fi; "
      + "\(singleQuoted(zmxPath)) set \"$ZMX_SESSION\" presence=idle >/dev/null 2>&1; exit 0\n"
  }

  /// A TOML basic string. Only the two escapes this can actually produce are handled,
  /// because the only input is a path and a fixed script.
  static func tomlString(_ value: String) -> String {
    let escaped =
      value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"\(escaped)\""
  }

  /// shlex-style quoting, matching what `zmx` does to every argument it types. Public
  /// because `GhosttyTerminalView` assembles a shell *string* where the daemon assembles
  /// an argv array, so it has to do this quoting itself.
  public static func singleQuoted(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private struct Command: Encodable {
    let type = "command"
    let command: String
  }

  private struct Matcher: Encodable {
    var matcher: String?
    let hooks: [Command]
  }

  private struct Settings: Encodable {
    let hooks: [String: [Matcher]]
  }
}
