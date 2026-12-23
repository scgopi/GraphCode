import Foundation

/// Claude Code's narration, read out of the transcript it already writes.
///
/// Claude Code is the one backend that reports its activity *itself*, through the
/// `PreToolUse` hook `PresenceHooks` installs — which is why it never needed a log reader
/// the way Copilot and Codex did. That hook reports one phrase at a time into a label
/// store, though, and a summary rail needs the sentence *around* the phrase: what the
/// session said it was about to do, before it did it.
///
/// So this is the third reader in the shape of the other two. Every session appends
/// `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`, one record per message, and the
/// assistant's own text blocks are the narration. The session id is the one graphcode
/// already banks for `--resume` (`SessionIDStore`), so the file is found without guessing.
///
/// This is the "scanned" tier of docs/04-cli-backends.md#presence, same as the others: a
/// reading taken from outside, carrying no claim that the agent reported it.
public enum ClaudeSessionLog {
  /// Where Claude Code keeps one directory per project. A `var` only so tests can point it
  /// at a fixture; nothing in the app writes it.
  public static var projectsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/projects", isDirectory: true)

  /// The transcript for a session id, found by name across the project directories.
  ///
  /// Searched rather than derived. The directory name is the working directory with its
  /// separators flattened, and reproducing that encoding here would be a second copy of a
  /// rule Claude Code owns and can change — while the file name is exactly the session id,
  /// which graphcode banked itself. One shallow pass over a directory of directories is
  /// cheaper than being wrong.
  public static func transcript(forSessionID sessionID: String) -> URL? {
    let manager = FileManager.default
    guard
      let projects = try? manager.contentsOfDirectory(
        at: projectsDirectory, includingPropertiesForKeys: nil)
    else { return nil }
    let name = "\(sessionID).jsonl"
    for project in projects {
      let candidate = project.appendingPathComponent(name)
      if manager.fileExists(atPath: candidate.path) { return candidate }
    }
    return nil
  }

  /// What one `tool_use` block is doing, in the same voice as the other two readers.
  ///
  /// Deliberately a second copy of `PresenceHooks.activityScript`'s `case` rather than a
  /// shared table: that one is a `sed` pipeline that has to run inside a hook on a machine
  /// graphcode may not be on, and this one runs in-process over a parsed record. Sharing
  /// them would mean generating shell from Swift or parsing JSON in `sh`. They are checked
  /// against each other in `SummaryRailTests`.
  public static func phrase(forTool name: String, input: [String: Any]) -> String? {
    func text(_ key: String) -> String? {
      guard let raw = input[key] as? String else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    func leaf(_ key: String) -> String? {
      text(key).map { String($0.split(separator: "/").last ?? Substring($0)) }
    }
    let specific: String?
    switch name {
    case "Edit", "Write", "MultiEdit", "NotebookEdit":
      specific = leaf("file_path").map { "editing \($0)" }
    case "Read":
      specific = leaf("file_path").map { "reading \($0)" }
    case "Bash", "BashOutput":
      specific = (text("description") ?? text("command")).map { "running \($0)" }
    case "Grep":
      specific = text("pattern").map { "searching for \($0)" }
    case "Glob":
      specific = text("pattern").map { "looking for \($0)" }
    case "WebSearch":
      specific = text("query").map { "searching the web for \($0)" }
    case "WebFetch":
      specific = text("url").map { url in
        let host = url.split(separator: "/").dropFirst(2).first.map(String.init) ?? url
        return "reading \(host)"
      }
    case "Task", "Agent":
      specific = text("description").map { "delegating \($0)" }
    case "Skill":
      specific = text("skill").map { "running the \($0) skill" }
    case "TodoWrite", "TaskCreate", "TaskUpdate":
      specific = "planning"
    default:
      specific =
        name.hasPrefix("mcp__")
        ? "using \(name.split(separator: "_").last.map(String.init) ?? name)" : nil
    }
    // A recognised tool whose input isn't the shape expected names itself rather than
    // going quiet — the same fallback the other two readers make.
    return specific ?? "using \(name)"
  }

  /// Every beat in a transcript's tail, oldest first.
  ///
  /// **Sidechains are skipped.** A `Task`/`Agent` sub-agent writes its whole conversation
  /// into the same file marked `isSidechain`, and folding that in would narrate the
  /// sub-agent's work as if it were the loop's — five beats deep in a file the human never
  /// asked about, while the loop's own beat says "delegating".
  public static func beats(inTranscriptAt url: URL) -> [SummaryBeat] {
    var builder = builder(inTranscriptAt: url)
    return builder.beats()
  }

  /// The same read, as the reading the store merges — beats, the turns that bound them,
  /// and where the metric got to.
  static func reading(inTranscriptAt url: URL, metricSamples: [MetricSample]) -> SummaryReading {
    var builder = builder(inTranscriptAt: url)
    return SummaryBeatBuilder.reading(
      from: builder.beats(), turns: builder.userTurns(), metricSamples: metricSamples,
      closing: builder.closingAnswer())
  }

  private static func builder(inTranscriptAt url: URL) -> SummaryBeatBuilder {
    builder(forLines: SummaryBeatBuilder.tailLines(of: url))
  }

  /// The same read over lines from anywhere — a local tail, or a remote one an ssh probe
  /// brought back (`RemoteTranscriptProbe`). Nothing below this line knows which.
  static func builder(forLines lines: [Data]) -> SummaryBeatBuilder {
    var builder = SummaryBeatBuilder()
    for line in lines {
      guard let object = try? JSONSerialization.jsonObject(with: line),
        let record = object as? [String: Any],
        record["isSidechain"] as? Bool != true,
        let type = record["type"] as? String
      else { continue }
      let at = SummaryBeatBuilder.date(fromTimestamp: record["timestamp"]) ?? Date()
      let message = record["message"] as? [String: Any] ?? [:]
      switch type {
      case "user":
        guard isUserTurn(message) else { continue }
        builder.noteUserTurn(at: at)
      case "assistant":
        // `end_turn` is the model saying it has finished and is handing back; `tool_use`
        // is it pausing for a call it is about to make. Read after the blocks, so it lands
        // on the beat this record opened.
        defer {
          if message["stop_reason"] as? String == "end_turn" { builder.noteTurnEnd() }
        }
        for block in message["content"] as? [[String: Any]] ?? [] {
          switch block["type"] as? String {
          case "text":
            builder.noteNarration(block["text"] as? String ?? "", at: at)
          case "tool_use":
            guard let name = block["name"] as? String,
              let phrase = phrase(
                forTool: name, input: block["input"] as? [String: Any] ?? [:])
            else { continue }
            builder.noteTool(phrase, at: at)
          default:
            continue
          }
        }
      default:
        continue
      }
    }
    return builder
  }

  /// Whether a `user` record is a turn or a tool result wearing the user role.
  ///
  /// Every tool result comes back as a `user` message whose content is an array of
  /// `tool_result` blocks, so counting those as passes would make a pass out of every
  /// `grep`. A turn is a plain string, or an array carrying real text.
  static func isUserTurn(_ message: [String: Any]) -> Bool {
    if let text = message["content"] as? String {
      return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard let blocks = message["content"] as? [[String: Any]] else { return false }
    return blocks.contains { block in
      guard block["type"] as? String == "text" else { return false }
      let text = block["text"] as? String ?? ""
      return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  /// The remote script's half: find the transcript the way this reader does locally, but
  /// on the other machine.
  ///
  /// The session id is read from the file the remote host banks itself — the same one
  /// `--resume` uses, written by the hooks graphcode installs there — so the lookup is the
  /// local one expressed in `sh`, not a second rule about where transcripts live.
  ///
  /// The filter drops tool *results*, keyed on `toolUseResult` rather than on the string
  /// `tool_result`: the second appears in prose the moment an agent talks about its own
  /// transcript, and dropping that line would drop a beat. Results are most of a
  /// transcript's bytes and are read by nothing here.
  static func remoteSummaryInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation, since stamp: String?
  ) -> [String] {
    let idFile = PresenceHooks.remoteSessionIDExpression(forNodeID: node.id)
    let find =
      "S=$(cat \(idFile) 2>/dev/null); F=''; "
      + "[ -n \"$S\" ] && F=$(ls -t \"$HOME\"/.claude/projects/*/\"$S\".jsonl 2>/dev/null | head -1)"
    let script = RemoteTranscriptProbe.script(
      findingFileWith: find, filter: "grep -av toolUseResult", since: stamp)
    return location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(script))
  }

  static func remoteSummary(
    of node: LoopNode, at location: RemoteProjectLocation, metricSamples: [MetricSample]
  ) async -> SummaryReading? {
    let stamp = await TranscriptFreshness.shared.remoteStamp(forNode: node.id)
    let reply = await RemoteTranscriptProbe.run(
      remoteSummaryInvocation(forNode: node, at: location, since: stamp), at: location)
    guard case .lines(let newStamp, let lines) = reply else { return nil }
    await TranscriptFreshness.shared.recordRemoteStamp(newStamp, forNode: node.id)
    var builder = builder(forLines: lines)
    let reading = SummaryBeatBuilder.reading(
      from: builder.beats(), turns: builder.userTurns(), metricSamples: metricSamples,
      closing: builder.closingAnswer())
    return reading.isEmpty ? nil : reading
  }

  /// What this node's Claude Code session has been doing, or `nil` when nothing says.
  ///
  /// A remote loop's transcript is on the other machine, so the tail is fetched over the
  /// same multiplexed ssh connection every other reading uses — see
  /// `RemoteTranscriptProbe` for what that costs and why it is usually nothing.
  public static func summary(of node: LoopNode, projectPath: String? = nil) async
    -> SummaryReading?
  {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await remoteSummary(of: node, at: remote, metricSamples: node.metricHistory)
    }
    guard let sessionID = SessionIDStore.load(forNodeID: node.id),
      let transcript = transcript(forSessionID: sessionID),
      await TranscriptFreshness.shared.hasChanged(transcript, forNode: node.id)
    else { return nil }
    let reading = reading(inTranscriptAt: transcript, metricSamples: node.metricHistory)
    return reading.isEmpty ? nil : reading
  }

  /// Last non-blank `custom-title` record in `lines`, ignoring CLI-generated `agent-name`.
  static func customTitle(inLines lines: [Data]) -> String? {
    var latest: String?
    for line in lines {
      guard let object = try? JSONSerialization.jsonObject(with: line),
        let record = object as? [String: Any],
        record["type"] as? String == "custom-title",
        let title = record["customTitle"] as? String
      else { continue }
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      latest = trimmed
    }
    return latest
  }

  /// Current `custom-title` of a local Claude session when its transcript has changed since
  /// the last poll. Remote loops return `nil` rather than paying an ssh probe per poll.
  public static func sessionTitle(of node: LoopNode, projectPath: String? = nil) async -> String? {
    guard projectPath.flatMap(RemoteProjectLocation.parse(projectPath:)) == nil,
      let sessionID = SessionIDStore.load(forNodeID: node.id),
      let transcript = await TranscriptFreshness.titles.cachedTranscript(
        forSessionID: sessionID, resolve: { transcript(forSessionID: sessionID) }),
      await TranscriptFreshness.titles.hasChanged(transcript, forNode: node.id)
    else { return nil }
    return customTitle(inLines: SummaryBeatBuilder.tailLines(of: transcript))
  }

  /// Uncached single-node read of a local Claude session's `custom-title`, used on an
  /// explicit sidebar rename so a recent `/rename` does not overwrite it on the next poll.
  public static func currentSessionTitle(of node: LoopNode, projectPath: String? = nil) -> String? {
    guard projectPath.flatMap(RemoteProjectLocation.parse(projectPath:)) == nil,
      let sessionID = SessionIDStore.load(forNodeID: node.id),
      let transcript = transcript(forSessionID: sessionID)
    else { return nil }
    return customTitle(inLines: SummaryBeatBuilder.tailLines(of: transcript))
  }
}
