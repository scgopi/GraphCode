import Foundation

/// Copilot CLI's presence, read out of the event log it already writes.
///
/// Copilot is the one spiked backend with no hook mechanism at all — nothing in
/// `copilot --help` installs a lifecycle handler, which is why
/// `BackendCapabilities.supportsHooks` is false for it and stays false. So its presence
/// comes from the other end: every session writes
/// `~/.copilot/session-state/<id>/events.jsonl` as it runs, and that file marks turn
/// boundaries explicitly — `assistant.turn_start`, `assistant.turn_end`,
/// `permission.requested` — where Claude Code's transcript only implies them through a
/// `stop_reason`. Nothing has to be inferred here; the events say it.
///
/// This is the "OSC scanning" tier of docs/04-cli-backends.md#presence in everything but
/// mechanism: a reading the backend didn't volunteer, taken from outside, and reported at
/// `.scanned` confidence so a human deciding whether to intervene can tell it from a fact
/// the agent reported about itself.
public enum CopilotSessionLog {
  /// Where Copilot keeps one directory per session. A `var` only so tests can point it at
  /// a fixture; nothing in the app writes it.
  public static var stateDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".copilot/session-state", isDirectory: true)

  /// How much of the tail is enough to find the last state-changing event.
  ///
  /// The log grows with the conversation — a long session's is megabytes — and the answer
  /// is always within the last few records. Read from the end rather than parsed whole,
  /// because this runs for every Copilot node on every usage poll.
  static let tailBytes = 64 * 1024

  /// Which events mean what. Events not listed (`assistant.message`, the `session.*`
  /// bookkeeping, `system.*`) are deliberately absent rather than mapped to something
  /// plausible: they can land after a turn ends, and treating a usage checkpoint as work
  /// would put a card back to claiming activity that isn't happening.
  ///
  /// **`session.start` is not on the list, and that was measured rather than reasoned.** A
  /// Copilot session parked at its trust-this-folder dialog — the failure
  /// `BackendCommand.permissionArguments` describes, and one this reading ought to make
  /// visible — has written exactly `session.start` and nothing since. Calling that busy
  /// reports a session sitting at a prompt nobody is watching as a loop hard at work,
  /// which is the original lie with a new source. Unlisted, it falls through to idle at
  /// `.heuristic`: "a live session with nothing happening", which is what it is.
  /// The events that begin a session's life. Everything above one of these in the log
  /// belongs to a *previous* run of the same session and says nothing about this one.
  ///
  /// `--resume <id>` reopens the session's own state directory and appends to the same
  /// `events.jsonl`, so a resumed session's log reads `session.shutdown` then
  /// `session.resume` — and a scan that only knows how to skip unmapped events walks
  /// straight past the resume and reports the shutdown behind it. A live session then
  /// reads `.absent`, which `LoopNode.displayState` shows as FAILED for a running
  /// unattended loop. Measured on a real log: shutdown at 17:30:23, resume at 17:30:26,
  /// nothing mapped since, reported absent.
  static let lifecycleBoundaries: Set<String> = ["session.start", "session.resume"]

  static func presence(forEvent event: String) -> Presence? {
    switch event {
    case "user.message", "assistant.turn_start",
      "tool.execution_start", "tool.execution_complete", "permission.completed":
      return .busy
    case "permission.requested", "assistant.turn_end":
      return .awaitingInput
    case "session.shutdown":
      return .absent
    default:
      return nil
    }
  }

  /// The session directory Copilot wrote for this node, found by the name graphcode gave
  /// it at launch (`--name`, see `CLISessionBackendKind.presenceArguments`) — the bare
  /// session name, or the loop's title ending in the node's short id.
  ///
  /// Newest first, and the first match wins: relaunching a node's session inside its
  /// still-live `zmx` window makes a *second* directory with the same name, and the one
  /// that matters is the one being written to now.
  static func directory(forSessionNamed name: String, in root: URL = stateDirectory) -> URL? {
    let manager = FileManager.default
    guard
      let entries = try? manager.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return nil }
    return newestFirst(entries).first { directory in
      names(directory).map { CLISessionBackendKind.isCopilotSessionName($0, for: name) } ?? false
    }
  }

  static func lookup(_ name: String) async -> CopilotSessionIndex.Lookup {
    await CopilotSessionIndex.shared(for: stateDirectory).lookup(name)
  }

  static func settledDirectory(forSessionNamed name: String) async -> URL? {
    await CopilotSessionIndex.shared(for: stateDirectory).settled(name)
  }

  static func newestFirst(_ entries: [URL], modifiedAt: (URL) -> Date = modificationDate) -> [URL] {
    entries.map { ($0, modifiedAt($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
  }

  static func modificationDate(_ url: URL) -> Date {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      ?? .distantPast
  }

  /// The `name:` line out of a session's `workspace.yaml`. Matched on the whole key rather
  /// than a suffix, because `client_name:` sits two lines above it and ends the same way.
  static func names(_ directory: URL) -> String? {
    guard
      let contents = try? String(
        contentsOf: directory.appendingPathComponent("workspace.yaml"), encoding: .utf8)
    else { return nil }
    return name(inWorkspace: contents)
  }

  static func name(inWorkspace contents: String) -> String? {
    for line in contents.split(separator: "\n") where line.hasPrefix("name: ") {
      return String(line.dropFirst("name: ".count)).trimmingCharacters(in: .whitespaces)
    }
    return nil
  }

  /// What one `tool.execution_start` record is doing, in the same voice as Claude Code's
  /// hook script — `editing Foo.swift`, `running make check`.
  ///
  /// Copilot's own `description` argument is preferred where it exists, because it is a
  /// sentence a model wrote to explain the call rather than one assembled here from a
  /// tool name. An unknown tool falls through to its own name rather than being dropped:
  /// "using fetch" is worth more than silence, and the tool vocabulary is the backend's
  /// to change without notice.
  static func phrase(forTool name: String, arguments: [String: Any]) -> String? {
    func text(_ key: String) -> String? {
      guard let raw = arguments[key] as? String else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    func leaf(_ key: String) -> String? {
      text(key).map { String($0.split(separator: "/").last ?? Substring($0)) }
    }
    let specific: String?
    switch name {
    case "bash", "shell":
      specific = (text("description") ?? text("command")).map { "running \($0)" }
    case "view", "read":
      specific = leaf("path").map { "reading \($0)" }
    case "create", "edit", "str_replace_editor", "write":
      specific = leaf("path").map { "editing \($0)" }
    case "grep", "search":
      specific = text("pattern").map { "searching for \($0)" }
    case "glob":
      specific = text("pattern").map { "looking for \($0)" }
    case "fetch":
      specific = text("url").map { "reading \($0)" }
    default:
      specific = nil
    }
    // A recognised tool whose arguments aren't the shape expected falls back rather than
    // vanishing: the backend can rename an argument without warning, and "using view" is
    // worth more than a card that goes quiet mid-call.
    return specific ?? text("description") ?? "using \(name)"
  }

  /// The tool call this session is inside right now, or `nil` when it is between calls.
  ///
  /// Started-but-not-completed rather than simply "the last start": every call writes both
  /// a `tool.execution_start` and a `tool.execution_complete` carrying the same
  /// `toolCallId`, so the completions seen while walking backwards are what say which
  /// starts are already over. Reporting the last start regardless would leave a finished
  /// command on the card for the whole of the model's next think, which is the stale label
  /// this feature exists to remove.
  static func lastActivity(inLogAt url: URL) -> String? {
    var completed = Set<String>()
    for line in tailLines(ofLogAt: url).reversed() {
      guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
        let event = object as? [String: Any],
        let type = event["type"] as? String
      else { continue }
      let data = event["data"] as? [String: Any] ?? [:]
      let callID = data["toolCallId"] as? String
      switch type {
      case "tool.execution_complete":
        if let callID { completed.insert(callID) }
      case "tool.execution_start":
        guard let name = data["toolName"] as? String else { continue }
        if let callID, completed.contains(callID) { continue }
        let phrase = phrase(forTool: name, arguments: data["arguments"] as? [String: Any] ?? [:])
        return phrase.flatMap(ZmxSessionLauncher.condensedActivity)
      // A turn that has ended is not inside a tool call, whatever started before it.
      case "assistant.turn_end", "session.shutdown":
        return nil
      default:
        continue
      }
    }
    return nil
  }

  /// The tail of a log, as whole lines.
  ///
  /// The first line of a mid-file read is a fragment. It is dropped rather than repaired:
  /// one event's worth of tail is nowhere near the window this reads.
  static func tailLines(ofLogAt url: URL, bytes tailBytes: Int = tailBytes) -> [Substring] {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? handle.close() }
    guard let end = try? handle.seekToEnd() else { return [] }
    let start = end > UInt64(tailBytes) ? end - UInt64(tailBytes) : 0
    try? handle.seek(toOffset: start)
    guard let data = try? handle.readToEnd() else { return [] }
    var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    if start > 0, !lines.isEmpty { lines.removeFirst() }
    return lines
  }

  /// Whether the session named `name` has recorded a user message containing `text` —
  /// how a typed-in first pass proves it actually landed (`ZmxSessionLauncher`). Copilot
  /// writes a `user.message` event the moment a message is submitted, so absence after a
  /// sensible wait means the keystrokes went somewhere else: a trust dialog, a composer
  /// that was not up yet.
  static func hasUserMessage(containing text: String, inSessionNamed name: String) async -> Bool {
    guard let directory = await settledDirectory(forSessionNamed: name) else { return false }
    return lines(
      tailLines(ofLogAt: directory.appendingPathComponent("events.jsonl")),
      containUserMessage: text)
  }

  /// The match itself, on lines already read — split out so a test can hand it fixture
  /// records. The needle is matched in its *JSON-escaped* form as well as raw: the log
  /// stores the message inside a JSON string, so a task containing quotes or a backslash
  /// never appears verbatim, and a verifier matching only the raw text re-sent a pass
  /// that had landed — the duplicate the verification exists to prevent.
  static func lines(_ lines: [Substring], containUserMessage text: String) -> Bool {
    var needles = [String(text.prefix(80))]
    if let data = try? JSONSerialization.data(withJSONObject: [text]),
      let encoded = String(data: data, encoding: .utf8), encoded.count > 4
    {
      needles.append(String(encoded.dropFirst(2).dropLast(2).prefix(80)))
    }
    return lines.contains { line in
      line.contains("\"user.message\"") && needles.contains { line.contains($0) }
    }
  }

  /// Whether typing into this session now could answer a question instead of reaching
  /// the composer: Enter on a permission dialog approves the tool, and an open `ask_user`
  /// takes the text as its answer. A session still opening counts too: it can sit at a
  /// prompt for minutes, measured at two under `ask`, before its log says anything. Yes
  /// when the log can't be read, because a keystroke nobody asked for can wait and a wrong
  /// answer can't be taken back. A session that isn't live is a no: the send's own gate
  /// skips it.
  static func awaitingDecision(of node: LoopNode, projectPath: String?) async -> Bool {
    if let projectPath, let location = RemoteProjectLocation.parse(projectPath: projectPath) {
      let (succeeded, output) = await ZmxSessionLauncher.collectRemoteOutput(
        remoteDecisionInvocation(forNode: node, at: location), location: location)
      return remoteDecisionPending(
        succeeded: succeeded, output: output, expectingOpening: node.sessionPrompt != nil)
    }
    guard await ZmxSessionLauncher.sendGate(node) else { return false }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    guard case .found(let directory) = await lookup(name) else { return true }
    return holdsADecision(
      tailLines(ofLogAt: directory.appendingPathComponent("events.jsonl")),
      expectingOpening: node.sessionPrompt != nil)
  }

  /// Newest first, stopping where the running session began: an older run's unanswered
  /// dialog is gone. Lines may be cut short, so ids are read as text rather than as JSON.
  static func holdsADecision<Line: StringProtocol>(
    _ lines: [Line], expectingOpening: Bool = false
  ) -> Bool {
    var sawUserMessage = false
    var permissionSettled = false
    var finishedCalls: Set<String> = []
    for line in lines.reversed() {
      if line.contains(#""type":"session.start""#) { return expectingOpening && !sawUserMessage }
      if line.contains(#""type":"session.resume""#) { return false }
      if line.contains(#""type":"user.message""#) {
        sawUserMessage = true
      } else if line.contains(#""type":"permission.completed""#) {
        permissionSettled = true
      } else if line.contains(#""type":"permission.requested""#) {
        if !permissionSettled { return true }
      } else if line.contains(#""type":"tool.execution_complete""#) {
        id("toolCallId", in: line).map { _ = finishedCalls.insert($0) }
      } else if line.contains(#""type":"tool.execution_start""#),
        line.contains(#""toolName":"ask_user""#),
        let call = id("toolCallId", in: line), !finishedCalls.contains(call)
      {
        return true
      }
    }
    return false
  }

  /// Whether a live local session is at its prompt with nothing open, so ending it loses no
  /// question. A prompt can be older than the tail `presence` reads, so this goes back to
  /// where the run began. No whenever the log can't be found or read.
  static func restsAtPrompt(
    _ node: LoopNode, projectPath: String?,
    lookup: (String) async -> CopilotSessionIndex.Lookup = CopilotSessionLog.lookup,
    sessionStart: (LoopNode) async -> String? = { await ZmxSessionLauncher.sessionStart($0) }
  ) async -> Bool {
    if let projectPath, RemoteProjectLocation.parse(projectPath: projectPath) != nil {
      return false
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    guard case .found(let directory) = await lookup(name) else { return false }
    return restsAtPrompt(
      tailLines(ofLogAt: directory.appendingPathComponent("events.jsonl"), bytes: .max),
      since: await sessionStart(node))
  }

  /// Newest first, back to where the running session began. Every prompt sits inside a tool
  /// call that has not completed, and both are matched by id because several can be open.
  /// Background agents share the log, so each agent's own newest turn has to have ended.
  static func restsAtPrompt<Line: StringProtocol>(
    _ lines: [Line], since start: String? = nil
  ) -> Bool {
    var closed: Set<String> = []
    var agentsAtRest: Set<String> = []
    for line in lines.reversed() {
      func opens(_ event: String) -> Bool { line.hasPrefix("{\"type\":\"\(event)\"") }
      if opens("session.resume") || isFromEarlierRun(line, since: start) { return true }
      if opens("session.start") { return !agentsAtRest.isEmpty }
      if opens("assistant.turn_end") {
        agentsAtRest.insert(id("agentId", in: line) ?? "")
      } else if opens("user.message") || opens("assistant.turn_start") {
        guard agentsAtRest.contains(id("agentId", in: line) ?? "") else {
          return false
        }
      } else if opens("tool.execution_complete") {
        id("toolCallId", in: line).map { _ = closed.insert($0) }
      } else if opens("permission.completed") {
        id("requestId", in: line).map { _ = closed.insert($0) }
      } else if opens("tool.execution_start") {
        guard let call = id("toolCallId", in: line), closed.contains(call) else { return false }
      } else if opens("permission.requested") {
        guard let request = id("requestId", in: line), closed.contains(request)
        else { return false }
      }
    }
    return false
  }

  /// Whether a line is older than the running session. A resumed Copilot may write nothing,
  /// not even `session.resume`, until its first turn (#1161), so the boundary events alone
  /// can't tell. `start` is a UTC stamp in whole seconds, rounded down, which compares as text
  /// and is never later than a line of this run.
  static func isFromEarlierRun<Line: StringProtocol>(_ line: Line, since start: String?) -> Bool {
    let key = "\"timestamp\":\""
    guard let start, let from = line.range(of: key, options: .backwards)?.upperBound,
      let end = line.index(from, offsetBy: start.count, limitedBy: line.endIndex)
    else { return false }
    return line[from..<end] < start
  }

  /// A Copilot that is being closed can write its shutdown after the session that replaces it
  /// was created; measured at 0.7 s when a message arrives as the session ends. One that shuts
  /// down this soon after its own start leaves no live session to ask about.
  private static func endsEarlierRun(_ event: String, at written: Any?, since start: String?)
    -> Bool
  {
    guard event == "session.shutdown", let start,
      let written = SummaryBeatBuilder.date(fromTimestamp: written),
      let created = SummaryBeatBuilder.date(fromTimestamp: start + "Z")
    else { return false }
    return written.timeIntervalSince(created) < 3
  }

  private static func id<Line: StringProtocol>(_ name: String, in line: Line) -> String? {
    let key = "\"\(name)\":\""
    guard let start = line.range(of: key)?.upperBound,
      let end = line[start...].firstIndex(of: "\"")
    else { return nil }
    return String(line[start..<end])
  }

  /// The remote half of `awaitingDecision`. The marker line is the proof the walk ran to
  /// the end; its word says what it found.
  static func remoteDecisionInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation
  ) -> [String] {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let check = ZmxSessionLauncher.quotedCommand(["zmx", "get", name])
    let marker = ZmxSessionLauncher.remoteProbeMarker
    let script =
      "if \(check) >/dev/null 2>&1; then "
      + "D=''; for d in $(ls -t \"$HOME/.copilot/session-state/\" 2>/dev/null); do "
      + "if \(CLISessionBackendKind.copilotNameMatcher(for: name)) "
      + "\"$HOME/.copilot/session-state/$d/workspace.yaml\" 2>/dev/null; then "
      + "D=\"$HOME/.copilot/session-state/$d\"; break; fi; done; "
      + "if [ -n \"$D\" ]; then "
      + "tail -c 65536 \"$D/events.jsonl\" 2>/dev/null | grep -aE "
      + "'\"type\":\"(session\\.start|session\\.resume|user\\.message|permission\\.requested"
      + "|permission\\.completed|tool\\.execution_complete)\"|\"toolName\":\"ask_user\"'"
      + " | cut -c1-300; echo '\(marker) read'; else echo '\(marker) booting'; fi; "
      + "else echo '\(marker) absent'; fi"
    return location.sshInvocation(remoteCommand: location.remoteLoginShellCommand(script))
  }

  static func remoteDecisionPending(
    succeeded: Bool, output: String, expectingOpening: Bool = false
  ) -> Bool {
    let marker = ZmxSessionLauncher.remoteProbeMarker
    let lines = output.split(whereSeparator: \.isNewline)
    guard succeeded, let verdict = lines.last(where: { $0.hasPrefix(marker) }) else { return true }
    switch verdict.dropFirst(marker.count).trimmingCharacters(in: .whitespaces) {
    case "absent": return false
    case "read": return holdsADecision(lines, expectingOpening: expectingOpening)
    default: return true
    }
  }

  /// What this node's Copilot session is doing, or `nil` when nothing says.
  ///
  /// Local only, deliberately. The remote twin of this would have to carry a JSON record
  /// back through a shell pipeline, where `remotePresence` needs only an event name; that
  /// is a bigger change than this one and remote Copilot activity stays `nil` — which is
  /// what every Copilot node reported before this, so no reading gets worse.
  public static func activity(of node: LoopNode, projectPath: String? = nil) async -> String? {
    if let projectPath, RemoteProjectLocation.parse(projectPath: projectPath) != nil {
      return nil
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    guard ZmxLocator.isInstalled, await ZmxSessionLauncher.sessionExists(node),
      case .found(let directory) = await lookup(name)
    else { return nil }
    return lastActivity(inLogAt: directory.appendingPathComponent("events.jsonl"))
  }

  /// Every beat in an event log's tail, oldest first.
  ///
  /// Copilot's `assistant.message` is the narration — the sentence it writes alongside the
  /// `toolRequests` it is about to make — and `user.message` is the pass boundary. Tool
  /// calls come through `phrase(forTool:arguments:)` unchanged, which means a beat's
  /// evidence prefers Copilot's own `description` exactly as the card's live line does.
  public static func beats(inLogAt url: URL) -> [SummaryBeat] {
    var builder = builder(inLogAt: url)
    return builder.beats()
  }

  /// The same read, as the reading the store merges — see `ClaudeSessionLog.reading`.
  static func reading(inLogAt url: URL, metricSamples: [MetricSample]) -> SummaryReading {
    var builder = builder(inLogAt: url)
    return SummaryBeatBuilder.reading(
      from: builder.beats(), turns: builder.userTurns(), metricSamples: metricSamples,
      closing: builder.closingAnswer())
  }

  private static func builder(inLogAt url: URL) -> SummaryBeatBuilder {
    builder(forLines: SummaryBeatBuilder.tailLines(of: url))
  }

  /// The same read over lines from anywhere — see `ClaudeSessionLog.builder(forLines:)`.
  static func builder(forLines lines: [Data]) -> SummaryBeatBuilder {
    var builder = SummaryBeatBuilder()
    for line in lines {
      guard let object = try? JSONSerialization.jsonObject(with: line),
        let event = object as? [String: Any],
        let type = event["type"] as? String
      else { continue }
      let data = event["data"] as? [String: Any] ?? [:]
      let at =
        SummaryBeatBuilder.date(fromTimestamp: event["timestamp"] ?? data["timestamp"]) ?? Date()
      switch type {
      case "user.message":
        builder.noteUserTurn(at: at)
      case "assistant.message":
        builder.noteNarration(data["content"] as? String ?? "", at: at)
      case "tool.execution_start":
        guard let name = data["toolName"] as? String,
          let phrase = phrase(
            forTool: name, arguments: data["arguments"] as? [String: Any] ?? [:])
        else { continue }
        builder.noteTool(phrase, at: at)
      // Copilot marks its turn boundaries outright, which is why its presence reader was
      // the one that never had to infer them.
      case "assistant.turn_end":
        builder.noteTurnEnd()
      default:
        continue
      }
    }
    return builder
  }

  /// The remote script's half: the same directory walk `remotePresenceInvocation` does —
  /// Copilot's session-state directories are named by uuid and identified by the `--name`
  /// graphcode launched them with — then the event log inside it.
  ///
  /// The filter is a keep-list rather than a drop-list, because Copilot's event log is the
  /// one that carries whole tool *outputs* in a record type of its own: four event types
  /// make beats and the rest is bytes over a network for nothing.
  static func remoteSummaryInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation, since stamp: String?
  ) -> [String] {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let find =
      "F=''; for d in $(ls -t \"$HOME/.copilot/session-state/\" 2>/dev/null); do "
      + "if \(CLISessionBackendKind.copilotNameMatcher(for: name)) "
      + "\"$HOME/.copilot/session-state/$d/workspace.yaml\" 2>/dev/null; "
      + "then F=\"$HOME/.copilot/session-state/$d/events.jsonl\"; break; fi; done"
    let keep =
      "grep -aE '\"type\":\"(user\\.message|assistant\\.message|tool\\.execution_start"
      + "|assistant\\.turn_end)\"'"
    let script = RemoteTranscriptProbe.script(
      findingFileWith: find, filter: keep, since: stamp)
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

  /// What this node's Copilot session has been doing, or `nil` when nothing says. A remote
  /// loop's log is fetched over the same multiplexed ssh connection its presence is —
  /// see `RemoteTranscriptProbe`.
  public static func summary(of node: LoopNode, projectPath: String? = nil) async
    -> SummaryReading?
  {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await remoteSummary(of: node, at: remote, metricSamples: node.metricHistory)
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    guard case .found(let directory) = await lookup(name) else { return nil }
    let log = directory.appendingPathComponent("events.jsonl")
    guard await TranscriptFreshness.shared.hasChanged(log, forNode: node.id) else { return nil }
    let reading = reading(inLogAt: log, metricSamples: node.metricHistory)
    return reading.isEmpty ? nil : reading
  }

  /// The last event in a log that says anything about what the session is doing, or
  /// `nil` when nothing since the session last started or resumed does.
  ///
  /// The scan stops at a `lifecycleBoundaries` event rather than reading past it: a
  /// record written before this run began describes a process that no longer exists.
  static func lastStateChange(inLogAt url: URL, since start: String? = nil) -> Presence? {
    for line in tailLines(ofLogAt: url).reversed() {
      if isFromEarlierRun(line, since: start) { return nil }
      guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
        let event = (object as? [String: Any])?["type"] as? String
      else { continue }
      if lifecycleBoundaries.contains(event)
        || endsEarlierRun(event, at: (object as? [String: Any])?["timestamp"], since: start)
      {
        return nil
      }
      if let presence = presence(forEvent: event) { return presence }
    }
    return nil
  }

  /// What this node's Copilot session is doing, or `.absent` when there is no live session
  /// or no log to read.
  ///
  /// The liveness check comes first and is not redundant with the log. A session killed
  /// outright leaves its log ending at whatever it was doing — usually `assistant.turn_end`
  /// — and reporting that as idle would describe a session that no longer exists as one
  /// quietly waiting for work.
  ///
  /// A remote Copilot's log lives on the remote host, so the probe SSHs in and reads it
  /// there — same event types, same mapping, expressed as grep/tail because it runs inside
  /// a remote shell. The earlier fallback to `ZmxSessionLauncher.presence` read zmx labels
  /// Copilot never writes, so remote Copilot nodes were permanently stuck at heuristic idle.
  public static func presence(of node: LoopNode, projectPath: String? = nil) async
    -> PresenceReading
  {
    if let projectPath, let remote = RemoteProjectLocation.parse(projectPath: projectPath) {
      return await remotePresence(of: node, at: remote)
    }
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    guard ZmxLocator.isInstalled else { return .absent }
    switch await ZmxSessionLauncher.sessionTaskState(node) {
    // `zmx` could not be asked, so nothing was observed — the same answer the remote
    // probe gives when ssh fails, and not the `.absent` that reads as FAILED.
    case .unknown: return .unknown
    case .absent, .exited: return .absent
    case .alive: break
    }
    return presence(
      ofLiveSession: await lookup(name), since: await ZmxSessionLauncher.sessionStart(node))
  }

  static func presence(
    ofLiveSession session: CopilotSessionIndex.Lookup, since start: String? = nil
  ) -> PresenceReading {
    if session == .notReady { return .unknown }
    guard case .found(let directory) = session,
      let presence = lastStateChange(
        inLogAt: directory.appendingPathComponent("events.jsonl"), since: start)
    else {
      // A live session graphcode can see but whose log it can't — a Copilot too old to
      // take `--name`, a session started before this shipped. Same answer the zmx path
      // gives when a label is missing, and flagged the same way.
      return PresenceReading(presence: .idle, confidence: .heuristic)
    }
    return PresenceReading(presence: presence, confidence: .scanned)
  }

  // MARK: - Remote

  /// Banks a live remote Copilot session's resume ID into
  /// `~/.graphcode/sessions/<node>.id` — the file every restorer already reads — from
  /// the outside, because Copilot has no hooks to bank it itself the way Claude's
  /// `SessionStart` does. Without this, a remote host reboot found nothing banked and
  /// every Copilot loop restarted its goal from scratch (observed 2026-08-13, the
  /// first dial-logged incident).
  ///
  /// The ID is the session-state directory's basename, found by the `--name` graphcode
  /// launched the session with — the same directory walk `remotePresenceInvocation`
  /// does, done here in the ensure's *alive* branch. The `[ -s ]` guard keeps the walk
  /// off the healthy tick once banked: it runs once per session lifetime. History line
  /// before pointer, same order and format as `PresenceHooks.captureSessionID`, and
  /// the whole fragment is silenced and `|| true`d so a banking failure can never turn
  /// an alive tick into the create branch.
  public static func remoteIDBankFragment(forNodeID nodeID: UUID) -> String {
    let name = SurfaceRef(id: nodeID, launchesClaudeCode: true).zmxSessionName
    let sessions = PresenceHooks.remoteSessionsExpression
    let idFile = PresenceHooks.remoteSessionIDExpression(forNodeID: nodeID)
    let historyFile = "\(sessions)/\"\(nodeID.uuidString).history\""
    let logged = DialLog.fragment(session: name, dial: "bank", event: "copilot-id")
    return "{ [ -s \(idFile) ] || { gc_sid=''; "
      + "for gc_d in $(ls -t \"$HOME/.copilot/session-state/\" 2>/dev/null); do "
      + "if \(CLISessionBackendKind.copilotNameMatcher(for: name)) "
      + "\"$HOME/.copilot/session-state/$gc_d/workspace.yaml\" 2>/dev/null; then "
      + "gc_sid=\"$gc_d\"; break; fi; done; "
      + "if [ -n \"$gc_sid\" ]; then mkdir -p \(sessions); "
      + "printf '%s %s %s\\n' \"$(date +%s)\" \"$gc_sid\" \"$PWD\" >> \(historyFile); "
      + "printf '%s' \"$gc_sid\" > \(idFile); \(logged); fi; }; } 2>/dev/null || true"
  }

  static func remotePresenceInvocation(
    forNode node: LoopNode, at location: RemoteProjectLocation
  ) -> [String] {
    let name = SurfaceRef(id: node.id, launchesClaudeCode: true).zmxSessionName
    let check = ZmxSessionLauncher.quotedCommand(["zmx", "get", name])
    let marker = ZmxSessionLauncher.remoteProbeMarker

    let findDir =
      "D=''; for d in $(ls -t \"$HOME/.copilot/session-state/\" 2>/dev/null); do "
      + "if \(CLISessionBackendKind.copilotNameMatcher(for: name)) "
      + "\"$HOME/.copilot/session-state/$d/workspace.yaml\" 2>/dev/null; then "
      + "D=\"$HOME/.copilot/session-state/$d\"; break; fi; done"

    // The keep-list carries `lifecycleBoundaries` as well as the mapped events, so
    // `tail -1` can *see* a resume standing between the shutdown and now; the `case`
    // then blanks it, which is how the local scan's "stop, report nothing" reaches a
    // shell. An empty `copilot=` is heuristic idle in `parseRemotePresence`, exactly
    // what `lastStateChange` returning nil gives locally.
    let events =
      "user\\.message|assistant\\.turn_start|tool\\.execution_start|tool\\.execution_complete"
      + "|permission\\.completed|permission\\.requested|assistant\\.turn_end"
      + "|session\\.shutdown|session\\.start|session\\.resume"
    let readEvent =
      "L=$(tail -c 65536 \"$D/events.jsonl\" 2>/dev/null"
      + " | grep -aE '\"type\":\"(\(events))\"' | tail -1); "
      + "E=$(printf '%s\\n' \"$L\" | grep -ao '\"type\":\"[^\"]*\"' | grep -E '\(events)'"
      + " | tail -1 | sed 's/.*\"type\":\"//;s/\"//'); "
      + "case \"$E\" in session.start|session.resume) E='';; esac; "
      + "T=$(printf '%s\\n' \"$L\" | LC_ALL=C sed -n 's/.*\"timestamp\":\"\\([^\"]*\\)\".*/\\1/p'); "
      + "C=$(zmx ls 2>/dev/null | grep \"name=\(name)$(printf '\\t')\""
      + " | grep -v -e \"$(printf '\\t')ended=\" -e \"$(printf '\\t')err=\""
      + " | sed -n 's/.*created=\\([0-9]*\\).*/\\1/p' | tail -1)"

    let script =
      "if \(check) >/dev/null 2>&1; then "
      + "\(findDir); "
      + "if [ -n \"$D\" ]; then \(readEvent); "
      + "echo \"\(marker) live copilot=$E at=$T created=$C\"; "
      + "else echo \"\(marker) live\"; fi; "
      + "else echo '\(marker) absent'; fi"

    return location.sshInvocation(
      remoteCommand: location.remoteLoginShellCommand(script))
  }

  static func remotePresence(
    of node: LoopNode, at location: RemoteProjectLocation
  ) async -> PresenceReading {
    let (succeeded, output) = await ZmxSessionLauncher.collectRemoteOutput(
      remotePresenceInvocation(forNode: node, at: location), location: location)
    return parseRemotePresence(succeeded: succeeded, output: output)
  }

  static func parseRemotePresence(succeeded: Bool, output: String) -> PresenceReading {
    let status = ZmxSessionLauncher.parseRemoteStatus(
      succeeded: succeeded, output: output)
    switch status {
    case .unreachable: return .unknown
    case .absent: return .absent
    case .exited(let code):
      return PresenceReading(presence: .idle, confidence: .scanned, exitCode: code)
    case .live(let label):
      guard let label, let event = parseCopilotEventLabel(label),
        let p = presence(forEvent: event), !isFromEarlierRun(event, remoteLabel: label)
      else {
        return PresenceReading(presence: .idle, confidence: .heuristic)
      }
      return PresenceReading(presence: p, confidence: .scanned)
    }
  }

  static func parseCopilotEventLabel(_ label: String) -> String? {
    let trimmed = label.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("copilot=") else { return nil }
    let event = String(trimmed.dropFirst("copilot=".count).prefix { $0 != " " })
    return event.isEmpty ? nil : event
  }

  private static func isFromEarlierRun(_ event: String, remoteLabel label: String) -> Bool {
    let fields = label.split(separator: " ")
    guard let written = fields.first(where: { $0.hasPrefix("at=") })?.dropFirst("at=".count),
      let created = fields.first(where: { $0.hasPrefix("created=") })?.dropFirst("created=".count),
      !written.isEmpty, let start = ZmxSessionLauncher.stamp(fromCreated: created)
    else { return false }
    return written.prefix(start.count) < start
      || endsEarlierRun(event, at: String(written), since: start)
  }
}
