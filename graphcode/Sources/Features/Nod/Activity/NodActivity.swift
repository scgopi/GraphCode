import Foundation
import GraphcodeKit

/// What the pane draws for one turn: its cards in order, with each run of steps between
/// two pieces of text gathered into one line.
enum NodTurnBlock: Equatable, Identifiable {
  case item(NodTranscript.Item)
  case activity(NodActivity)
  case thinking(NodThinking)
  /// Edits to one file that wait for a yes.
  case review([NodTranscript.HunkCard])

  var id: String {
    switch self {
    case .item(let item): return item.id
    case .activity(let activity): return activity.id
    case .thinking(let thinking): return thinking.id
    case .review(let hunks): return "review:\(hunks.first?.staged.file ?? "")"
    }
  }
}

/// One thing Nod did: a tool call, with the edits it made, or a step Auto let through.
struct NodStep: Equatable, Identifiable {
  enum Kind: Equatable {
    case tool(NodTranscript.ToolCard)
    case edit
    case allowed(NodEvent.PermissionDecided)
  }

  var id: String
  var kind: Kind
  var edits: [NodTranscript.HunkCard] = []

  var tool: NodTranscript.ToolCard? {
    if case .tool(let card) = kind { return card } else { return nil }
  }

  var isFailed: Bool { tool?.status == .error }
  var isRunning: Bool { tool?.status == .running }
}

/// A run of steps, folded to one line once the text after it starts.
struct NodActivity: Equatable, Identifiable {
  var id: String
  var steps: [NodStep]
  /// The turn is still running and nothing came after these steps.
  var isLatest = false

  var finished: [NodStep] { steps.filter { !$0.isRunning } }

  /// `Read 3 files, ran 2 commands, 1 failed, 18s`, in the order the kinds first appeared.
  var line: String {
    var kinds: [NodToolVerb] = []
    var counts: [NodToolVerb: Int] = [:]
    var files: [NodToolVerb: Set<String>] = [:]
    var failed = 0
    for step in finished {
      let verb: NodToolVerb
      var file: String?
      switch step.kind {
      case .allowed: continue
      case .edit:
        verb = .edit
        file = step.edits.first.map { ($0.staged.file as NSString).lastPathComponent }
      case .tool(let card):
        verb = NodToolVerb(card.call)
        file = NodStepText(card.call).subject
        if card.status == .error { failed += 1 }
      }
      if !kinds.contains(verb) { kinds.append(verb) }
      counts[verb, default: 0] += 1
      if let file { files[verb, default: []].insert(file) }
    }
    var parts = kinds.map { verb in
      verb.counted(
        verb == .read || verb == .edit
          ? files[verb]?.count ?? counts[verb] ?? 0 : counts[verb] ?? 0)
    }
    if parts.isEmpty {
      parts = [
        steps.contains(where: \.isRunning) ? "stopped before it was done" : "allowed by Auto"
      ]
    }
    if failed > 0 { parts.append("\(failed) failed") }
    if let seconds, seconds >= 1 {
      parts.append(NodChatPresentation.elapsed(seconds: Int(seconds.rounded())))
    }
    let line = parts.joined(separator: ", ")
    return line.prefix(1).uppercased() + line.dropFirst()
  }

  /// From the first step's start to the last one's end, so steps that ran side by side are
  /// not counted twice.
  var seconds: TimeInterval? {
    let cards = finished.compactMap(\.tool)
    guard !cards.isEmpty else { return nil }
    let summed = Double(cards.compactMap(\.result?.durationMs).reduce(0, +)) / 1000
    let start = cards.compactMap(\.startedAt).min()
    let end = cards.compactMap(\.endedAt).max()
    guard let start, let end else { return summed }
    let longest = Double(cards.compactMap(\.result?.durationMs).max() ?? 0) / 1000
    return max(end.timeIntervalSince(start), longest)
  }
}

enum NodToolVerb: Hashable {
  case read, search, find, web, fetch, edit, shell, delegate, plan, loops, other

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
    case .other: self.init("Used", "Using", after("Use"), isCode: true)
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
    let most = showsAll ? Self.characterLimit : 4_000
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

extension NodChatPresentation {
  static func blocks(for turn: NodTranscript.Turn) -> [NodTurnBlock] {
    var blocks: [NodTurnBlock] = []
    var steps: [NodStep] = []
    var thoughts: [NodTranscript.Thought] = []
    var reviewed: Set<String> = []

    func close(isLatest: Bool = false) {
      if let thinking = NodThinking(thoughts) { blocks.append(.thinking(thinking)) }
      thoughts = []
      guard let first = steps.first else { return }
      blocks.append(.activity(NodActivity(id: "act:\(first.id)", steps: steps, isLatest: isLatest)))
      steps = []
    }

    for item in turn.items {
      if let step = step(item) {
        add(step, to: &steps)
        continue
      }
      if case .thought(let thought) = item {
        thoughts.append(thought)
        continue
      }
      if case .text(let message) = item, message.text.allSatisfy(\.isWhitespace) { continue }
      if case .hunk(let card) = item, card.decision == nil, turn.isRunning {
        guard reviewed.insert(card.staged.file).inserted else { continue }
        close()
        blocks.append(.review(turn.openHunks(from: card)))
        continue
      }
      close()
      blocks.append(.item(item))
    }
    close(isLatest: turn.isRunning)
    return blocks
  }

  private static func step(_ item: NodTranscript.Item) -> NodStep? {
    switch item {
    case .tool(let card):
      return NodStep(id: item.id, kind: .tool(card))
    case .hunk(let card) where card.staged.autoAccepted && card.resolution == nil:
      return NodStep(id: item.id, kind: .edit, edits: [card])
    case .autoDecision(let decision) where decision.decided.decision == .allow:
      return NodStep(id: item.id, kind: .allowed(decision.decided))
    default:
      return nil
    }
  }

  /// An edit and the tool call that made it are one step, whichever was written first.
  private static func add(_ step: NodStep, to steps: inout [NodStep]) {
    func isSameFile(_ tool: NodStep, _ hunk: NodTranscript.HunkCard) -> Bool {
      guard let call = tool.tool?.call, NodToolVerb(call) == .edit else { return false }
      return NodStepText(call).subject == (hunk.staged.file as NSString).lastPathComponent
    }
    if step.kind == .edit, let hunk = step.edits.first,
      let index = steps.lastIndex(where: { isSameFile($0, hunk) || $0.edits.isSame(file: hunk) })
    {
      steps[index].edits.append(hunk)
      return
    }
    if step.tool != nil, let last = steps.last, last.kind == .edit,
      last.edits.allSatisfy({ isSameFile(step, $0) })
    {
      steps[steps.count - 1] = NodStep(id: step.id, kind: step.kind, edits: last.edits)
      return
    }
    steps.append(step)
  }
}

extension [NodTranscript.HunkCard] {
  fileprivate func isSame(file hunk: NodTranscript.HunkCard) -> Bool {
    first?.staged.file == hunk.staged.file
  }
}
