import Foundation
import GraphcodeKit

/// What the pane draws for one turn: its cards in order, with all steps between two
/// pieces of text gathered into one line.
enum NodTurnBlock: Equatable, Identifiable {
  case item(NodTranscript.Item)
  case activity(NodActivity)
  /// Edits to one file that wait for a yes.
  case review([NodTranscript.HunkCard])

  var id: String {
    switch self {
    case .item(let item): return item.id
    case .activity(let activity): return activity.id
    case .review(let hunks): return "review:\(hunks.first?.staged.file ?? "")"
    }
  }
}

/// The steps between two pieces of text, in one line: what happens now, and what was done once
/// it is over.
struct NodActivity: Equatable, Identifiable {
  /// What the line says while Nod works.
  struct Now: Equatable {
    var text: String
    /// Without the waiting for the person, which is taken off the start. `nil` while they are asked.
    var since: Date?
    /// The command that can be stopped.
    var call: NodTranscript.ToolCard?
  }

  struct Part: Equatable {
    var text: String
    var isFailure = false
  }

  var id: String
  var steps: [NodStep]
  var startedAt: Date?
  var now: Now?
  var isTurnOver = false

  var finished: [NodStep] { steps.filter { !$0.isRunning } }

  /// A thought that left no text has nothing to show.
  var canOpen: Bool {
    steps.contains { step in
      if case .thought(let thought) = step.kind { return !thought.isSilent } else { return true }
    }
  }

  var line: String { now?.text ?? parts.map(\.text).joined(separator: ", ") }

  /// `Read 3 files, ran 2 commands, 1 failed, 18s`, in the order the kinds first appeared.
  var parts: [Part] {
    var parts = done.map { Part(text: $0) }
    if finished.contains(where: \.isAnsweredInChat) {
      parts.append(Part(text: "answered in your message"))
    }
    let failed = finished.count { $0.isFailed }
    if failed > 0 { parts.append(Part(text: "\(failed) failed", isFailure: true)) }
    let instead = finished.count { $0.isClosedByMessage }
    if instead > 0 {
      parts.append(Part(text: "\(instead) not done, you sent a message instead"))
    }
    let outcomes = finished.filter { !$0.isClosedByMessage }
      .compactMap { $0.isRefused ? .refused : $0.editsOutcome }
    for (outcome, word) in [
      (NodStep.EditsOutcome.refused, "refused"), (.undone, "undone"), (.undecided, "not decided"),
    ] {
      let count = outcomes.count { $0 == outcome }
      if count > 0 { parts.append(Part(text: "\(count) \(word)")) }
    }
    if parts.isEmpty { return [Part(text: alone)] }
    if let seconds, seconds >= 1 {
      parts.append(Part(text: NodChatPresentation.elapsed(seconds: Int(seconds.rounded()))))
    }
    parts[0].text = parts[0].text.prefix(1).uppercased() + parts[0].text.dropFirst()
    return parts
  }

  private var done: [String] {
    var kinds: [NodToolVerb] = []
    var counts: [NodToolVerb: Int] = [:]
    var files: [NodToolVerb: Set<String>] = [:]
    for step in finished
    where !step.isRefused && !step.isClosedByMessage && step.editsOutcome == nil {
      let verb: NodToolVerb
      var file: String?
      switch step.kind {
      case .thought, .permission: continue
      case .sent: verb = .send
      case .answered: verb = .ask
      case .edit:
        verb = .edit
        file = step.edits.first.map { ($0.staged.file as NSString).lastPathComponent }
      case .tool(let card):
        verb = NodToolVerb(card.call)
        file = NodStepText(card.call).subject
      }
      if !kinds.contains(verb) { kinds.append(verb) }
      counts[verb, default: 0] += 1
      if let file { files[verb, default: []].insert(file) }
    }
    let commands = finished.filter { step in
      if case .thought = step.kind { return false } else { return true }
    }
    if commands.count == 1, !kinds.isEmpty, let purpose = commands[0].tool?.call.purpose {
      return [purpose]
    }
    return kinds.map { verb in
      verb.counted(
        verb == .read || verb == .edit
          ? files[verb]?.count ?? counts[verb] ?? 0 : counts[verb] ?? 0)
    }
  }

  /// What the line says when nothing was done.
  private var alone: String {
    if steps.contains(where: \.isRunning) {
      return isTurnOver ? "Stopped before it was done" : "Still running"
    }
    let thoughts = steps.compactMap { step -> TimeInterval? in
      if case .thought(let thought) = step.kind { return thought.seconds } else { return nil }
    }
    if !thoughts.isEmpty { return NodTranscript.Thought.words(thoughts.reduce(0, +)) }
    guard let permission = steps.first?.permissions.first else { return "Nothing done" }
    let words = permission.words(nil)
    return words.prefix(1).uppercased() + words.dropFirst()
  }

  /// From the first step's start to the last one's end, so steps that ran side by side are
  /// not counted twice, and without the time in which only the person was awaited.
  var seconds: TimeInterval? {
    let spans = finished.compactMap(\.span)
    guard let start = spans.map(\.from).min(), let end = spans.map(\.to).max() else { return nil }
    let whole = NodSpan(from: start, to: end)
    let longest = Double(finished.compactMap(\.milliseconds).max() ?? 0) / 1000
    return max(whole.length - idle(within: whole), longest)
  }

  /// When the time would have begun, had nobody been asked.
  var since: Date? {
    guard let startedAt else { return nil }
    return startedAt.addingTimeInterval(
      idle(within: NodSpan(from: startedAt, to: .distantFuture)))
  }

  private func idle(within whole: NodSpan) -> TimeInterval {
    let work = steps.filter { !$0.isWaiting }.flatMap { step in
      NodSpan.subtract(step.waits, from: [step.span].compactMap(\.self))
    }
    return NodSpan.subtract(work, from: steps.flatMap(\.waits))
      .compactMap { NodSpan(from: max($0.from, whole.from), to: Optional(min($0.to, whole.to))) }
      .map(\.length).reduce(0, +)
  }
}

enum NodToolVerb: Hashable {
  case read, search, find, web, fetch, edit, shell, delegate, plan, loops, send, ask, other

  init(_ call: NodEvent.ToolCall) {
    switch call.tool.lowercased() {
    case "read", "view", "ls", "notebookread": self = .read
    case "grep", "rg", "search": self = .search
    case "glob": self = .find
    case "websearch", "web_search": self = .web
    case "webfetch", "web_fetch": self = .fetch
    case "edit", "write", "create", "multiedit", "notebookedit", "apply_patch",
      "str_replace_editor":
      self = .edit
    case "bash", "shell", "run", "bashoutput": self = .shell
    case "task", "agent": self = .delegate
    case "todowrite", "update_todo": self = .plan
    default: self = call.title.hasSuffix("siblings") ? .loops : .other
    }
  }

  func counted(_ count: Int) -> String {
    let times = count == 1 ? "" : count == 2 ? " twice" : " \(count) times"
    switch self {
    case .read: return "read \(count) file\(count == 1 ? "" : "s")"
    case .edit: return "edited \(count) file\(count == 1 ? "" : "s")"
    case .shell: return "ran \(count) command\(count == 1 ? "" : "s")"
    case .fetch: return "opened \(count) web page\(count == 1 ? "" : "s")"
    case .search, .find: return "searched\(count == 1 ? " once" : times)"
    case .web: return "searched the web\(times)"
    case .delegate: return "used \(count) helper\(count == 1 ? "" : "s")"
    case .plan: return "updated the to-do list"
    case .loops: return "listed loops"
    case .send: return "sent \(count) message\(count == 1 ? "" : "s")"
    case .ask: return "asked \(count) question\(count == 1 ? "" : "s")"
    case .other: return "used \(count) tool\(count == 1 ? "" : "s")"
    }
  }
}

/// A step in words: `Ran` `git status --short`, or `Running` while it does.
struct NodStepText: Equatable {
  var done: String
  var running: String
  var subject: String
  var isCode = false

  init(_ call: NodEvent.ToolCall) {
    let title = call.title
    func after(_ words: String...) -> String {
      for word in words where title.hasPrefix(word + " ") {
        return String(title.dropFirst(word.count + 1))
      }
      return title
    }
    switch NodToolVerb(call) {
    case .read: self.init("Read", "Reading", after("Read"), isCode: true)
    case .edit: self.init("Edited", "Editing", after("Edit"), isCode: true)
    case .shell: self.init("Ran", "Running", title, isCode: true)
    case .search: self.init("Searched for", "Searching for", after("Search"))
    case .find: self.init("Looked for", "Looking for", after("Find"))
    case .web:
      self.init("Searched the web for", "Searching the web for", after("Search the web for"))
    case .fetch: self.init("Opened", "Opening", after("Fetch"))
    case .delegate: self.init("Helper:", "Helper:", after("Delegate"))
    case .plan: self.init("Updated the to-do list", "Updating the to-do list", "")
    case .loops: self.init("Listed loops", "Listing loops", "")
    case .send, .ask, .other: self.init("Used", "Using", after("Use"), isCode: true)
    }
  }

  private init(_ done: String, _ running: String, _ subject: String, isCode: Bool = false) {
    self.done = done
    self.running = running
    self.subject = subject
    self.isCode = isCode
  }
}

/// A command's output as a step shows it: a few lines, with the rest one click away.
struct NodStepOutput: Equatable {
  static let lineLimit = 12
  static let failedLineLimit = 6
  static let characterLimit = 200_000
  static let shortText = 4_000

  var text: String
  var hiddenLines = 0
  /// A failure says what went wrong at its end, so there the start is what is left out.
  var keepsEnd = false

  init?(_ output: String?, isFailed: Bool, showsAll: Bool) {
    guard let output else { return nil }
    let clean = Self.withoutEscapes(output).trimmingCharacters(in: .newlines)
    guard !clean.allSatisfy(\.isWhitespace) else { return nil }
    keepsEnd = isFailed
    let lines = clean.split(separator: "\n", omittingEmptySubsequences: false)
    let limit = isFailed ? Self.failedLineLimit : Self.lineLimit
    if showsAll || lines.count <= limit {
      text = clean
    } else {
      hiddenLines = lines.count - limit
      text = (isFailed ? lines.suffix(limit) : lines.prefix(limit)).joined(separator: "\n")
    }
    let most = showsAll ? Self.characterLimit : Self.shortText
    if text.utf8.count > most {
      text = String(isFailed ? text.suffix(most) : text.prefix(most))
      hiddenLines = max(hiddenLines, 1)
    }
  }

  private static func withoutEscapes(_ text: String) -> String {
    guard text.contains("\u{1B}") else { return text }
    return text.replacingOccurrences(
      of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }
}
