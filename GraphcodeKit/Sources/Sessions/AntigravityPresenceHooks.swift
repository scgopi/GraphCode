import Foundation

/// Antigravity's reporter: a `.agents/hooks.json` and the script it runs, in a folder the
/// session takes as an extra workspace with `--add-dir`.
///
/// agy has no flag that names a hooks file, but it loads `.agents/hooks.json` from every
/// workspace folder alongside the user's own `~/.gemini/config/hooks.json` — measured
/// against agy 1.6.1, hooks in an `--add-dir` folder fire with the session's environment,
/// `$ZMX_SESSION` included. So nothing of the user's is edited, and the hooks apply to
/// exactly the sessions graphcode launches.
///
/// A hook runs with the `.agents` folder as its working directory, so the hooks file names
/// its script relatively and is the same on every machine; only the script carries this
/// machine's `zmx` and sessions directory.
public enum AntigravityPresenceHooks {
  static let scriptName = "graphcode-report.sh"

  static var folder: URL {
    PresenceHooks.directory.appendingPathComponent("antigravity", isDirectory: true)
  }

  public static let remoteFolderPath = "$HOME/.graphcode/hooks/antigravity"

  /// `PreInvocation` fires before every model call, so a loop woken by the daemon reads
  /// busy without a user prompt. `Stop` fires whenever an execution loop ends, a
  /// sub-agent's included; the script reports idle only once the whole session is.
  static var hooksJSON: String {
    func handler(_ event: String, timeout: Int = 10) -> [String: Any] {
      ["type": "command", "command": "/bin/sh ./\(scriptName) \(event)", "timeout": timeout]
    }
    let hooks: [String: Any] = [
      "graphcode-presence": [
        "SessionStart": [handler("start")],
        "PreInvocation": [handler("busy")],
        "PreToolUse": [["matcher": "*", "hooks": [handler("tool")]]],
        "Stop": [handler("stop", timeout: 30)],
      ]
    ]
    let data = try? JSONSerialization.data(
      withJSONObject: hooks, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return data.flatMap { String(bytes: $0, encoding: .utf8) } ?? "{}"
  }

  /// One script for every event, and it cannot fail or block: agy parses a hook's stdout
  /// as its decision, so `{}` is printed before anything else can go wrong, and every path
  /// exits 0. A `PreToolUse` hook answering `{}` leaves agy's own permission checks alone.
  ///
  /// The conversation ID is banked on `SessionStart` for `--conversation` after a reboot,
  /// in the same files `PresenceHooks.captureSessionID` writes for Claude Code. A resumed
  /// conversation fires no `SessionStart`, and keeps the ID it was resumed with.
  ///
  /// Usage is summed from the transcript at turn end. Each model step is one line carrying
  /// its own counts, with cached input apart from `input_tokens`; sub-agents keep their
  /// own transcripts, which this does not count.
  static func reportScript(zmxPath: String, sessionsDirectory: String) -> String {
    """
    # Written by graphcode. Reports what this Antigravity session is doing, for its card.
    event=$1
    payload=$(head -c 262144 | tr '\\n' ' ')
    printf '{}\\n'
    [ -n "$ZMX_SESSION" ] || exit 0
    zmx=\(PresenceHooks.singleQuoted(zmxPath))
    field() {
      printf '%s' "$payload" |
        sed -n "s/.*\\"$1\\"[[:space:]]*:[[:space:]]*\\"\\([^\\"]*\\)\\".*/\\1/p"
    }
    flag() {
      printf '%s' "$payload" | grep -q "\\"$1\\"[[:space:]]*:[[:space:]]*true"
    }
    case "$event" in
      start)
        id=$(field rootConversationId)
        [ -n "$id" ] || id=$(field conversationId)
        node_id="${ZMX_SESSION#\(SurfaceRef.zmxSessionPrefix)}"
        if [ -n "$id" ] && [ "$node_id" != "$ZMX_SESSION" ]; then
          d=\(sessionsDirectory)
          mkdir -p "$d"
          printf '%s %s %s\\n' "$(date +%s)" "$id" "$(field cwd)" >> "$d/$node_id.history" 2>/dev/null
          printf '%s' "$id" > "$d/$node_id.id" 2>/dev/null
        fi
        "$zmx" set "$ZMX_SESSION" presence=busy activity= >/dev/null 2>&1
        ;;
      busy)
        "$zmx" set "$ZMX_SESSION" presence=busy >/dev/null 2>&1
        ;;
      tool)
        \(toolPhrase)
        encoded=$(printf '%s' "$phrase" | sed 's/\\\\u[0-9a-fA-F]\\{4\\}/ /g' | cut -c1-64 |
          sed 's/_/_5F/g' | tr -c 'A-Za-z0-9._-' ' ' | tr -s ' ' |
          sed 's/^ *//; s/ *$//; s/ /_20/g')
        "$zmx" set "$ZMX_SESSION" presence=busy "activity=$encoded" >/dev/null 2>&1
        ;;
      stop)
        flag fullyIdle || exit 0
        flag continuationActive && exit 0
        "$zmx" set "$ZMX_SESSION" presence=idle activity= >/dev/null 2>&1
        transcript=$(field transcriptPath)
        [ -r "$transcript" ] || exit 0
        \(usageLabel)
        [ -n "$label" ] && "$zmx" set "$ZMX_SESSION" "usage=$label" >/dev/null 2>&1
        ;;
    esac
    exit 0
    """
  }

  /// What a `PreToolUse` payload says the session is doing, by agy's own tool names.
  private static let toolPhrase = """
    payload=$(printf '%s' "$payload" | sed 's/\\\\"/ /g')
    tool=$(field name)
    case "$tool" in
      edit_file|write_file|*replace_file_content) target=$(field Path); phrase="editing ${target##*/}" ;;
      read_file|view_file) target=$(field Path); phrase="reading ${target##*/}" ;;
      run_command) phrase="running $(field CommandLine)" ;;
      grep_search|find_by_name|codesearch) phrase="searching the code" ;;
      list_dir) phrase="listing files" ;;
      search_web) phrase="searching the web" ;;
      read_url_content|browser_*) phrase="reading the web" ;;
      invoke_subagent|send_message) phrase="delegating" ;;
      "") phrase="" ;;
      *) phrase="using $tool" ;;
    esac
    """

  /// This turn's token spend, summed over the transcript's model steps.
  private static let usageLabel = """
    label=$(awk '
      function grab(key,    s, t, n) {
        n = 0
        s = $0
        while (match(s, "\\"" key "\\"[ ]*:[ ]*[0-9]+")) {
          t = substr(s, RSTART, RLENGTH)
          sub(/^.*:[ ]*/, "", t)
          n += t
          s = substr(s, RSTART + RLENGTH)
        }
        return n
      }
      {
        input += grab("input_tokens") + grab("cache_read_tokens")
        output += grab("output_tokens")
      }
      END { if (input + output > 0) printf "input.%d_output.%d", input, output }
    ' "$transcript" 2>/dev/null)
    """

  /// Writes the folder and returns it, or `nil` when it could not be written — a session
  /// launched without it reports at the heuristic, which beats no session at all. The
  /// script goes first, so the hooks file never names one that is not there yet.
  static func write() -> URL? {
    let agents = folder.appendingPathComponent(".agents", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
      try reportScript(
        zmxPath: ZmxLocator.binaryURL.path,
        sessionsDirectory: PresenceHooks.singleQuoted(SessionIDStore.directory.path)
      ).write(to: agents.appendingPathComponent(scriptName), atomically: true, encoding: .utf8)
      try hooksJSON.write(
        to: agents.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
      return folder
    } catch {
      return nil
    }
  }

  /// The remote twin of `write`, for a remote ensure to run before it launches.
  static var remoteWriteFragment: String {
    let agents = "\"\(remoteFolderPath)/.agents\""
    let script = reportScript(
      zmxPath: "zmx", sessionsDirectory: PresenceHooks.remoteSessionsExpression)
    return "{ mkdir -p \(agents)"
      + " && printf '%s' \(PresenceHooks.singleQuoted(script))"
      + " > \"\(remoteFolderPath)/.agents/\(scriptName)\""
      + " && printf '%s' \(PresenceHooks.singleQuoted(hooksJSON))"
      + " > \"\(remoteFolderPath)/.agents/hooks.json\"; } 2>/dev/null || true"
  }
}
