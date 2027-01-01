import Foundation
import GraphcodeKit

/// What the person has chosen in the open card and not sent yet.
struct NodCardDraft: Equatable {
  /// The card these choices belong to. Another card starts from nothing.
  var id = ""

  /// Questions come one at a time.
  var question = 0
  var picks: Set<Int> = []
  var other = ""
  var answers: [NodQuestionAnswer] = []
  /// Changes when the keyboard asks for the text field.
  var fieldRequests = 0

  /// The rule "Always allow" would keep, once that was pressed.
  var rule: Int?
  var showsReason = false
  /// The script a rule stands for is shown in full.
  var showsCommand = false

  /// Which of the edits that wait is shown.
  var change = 0
  /// The line a comment is about.
  var line: NodDiffLine?

  /// What a key has just answered, until the log says so. Pressed twice, it answers once.
  var answered: String?

  /// Words to send back about a plan.
  var changes: String?
}

/// The key that answered a permission. For a moment it means nothing to the card after it, which
/// may be there before the finger is up.
struct NodAnswerKey: Equatable {
  static let rest: TimeInterval = 0.6

  var key: NodCardKey
  var card: String
  var at: Date
}

/// A key pressed while the message box is empty.
enum NodCardKey: Equatable {
  case character(Character)
  case up, down, enter, commandEnter, escape
}

enum NodCardAction: Equatable {
  case key(NodCardKey)
  case optionChosen(Int)
  case otherChanged(String)
  case answerSent
  case leftToNod
  case alwaysTapped
  case ruleChosen(Int)
  case ruleAccepted
  case ruleCancelled
  case reasonToggled
  case commandToggled
  case alwaysKept(String, NodKeptAlways)
  case alwaysUndoTapped(String)
  case alwaysTakenBack(String, NodKeptAlways.Undo)
  case conflictDecided(NodConflictDecision)
  case changeMoved(Int)
  case allAccepted
  case lineChosen(hunkID: String, NodDiffLine)
  case undoTapped([String])
  case planEdited(NodEditablePlan)
  case planChangesTapped
  case planChangesChanged(String)
  case planChangesSent
  case planChangesCancelled
  case planRan(planID: String, nodeID: UUID, loops: Int)
  case planFailed(planID: String)
  case stopHelpersTapped
  case checkGoalTapped
  case queuedSendNow(String)
  case queuedEdit(String)
  case queuedRemoved(String)
  case modeChosen(NodChatMode)
  case modeStepped
  case effortChosen(NodEffort)
  case signInServer(id: String, NodCommand.SignInServer.Step)
}

/// What Nod may do in this chat, in the order ⌥⌘P steps through.
enum NodChatMode: String, CaseIterable, Identifiable {
  case ask = "Ask"
  case auto = "Auto"
  case plan = "Plan"

  var id: String { rawValue }

  func detail(
    on engine: NodEngine, asksNothing: Bool = false, holdsOwnFolder: Bool = false
  ) -> String {
    switch self {
    case .ask: return "Shows every edit and command first"
    case .auto
    where [.copilotSDK, .codex, .antigravity, .claudeAgentSDK].contains(engine)
      && holdsOwnFolder:
      return "Asks you in this folder, because GraphCode's own settings are in it"
    case .auto where asksNothing:
      if let backend = engine.settingsBackend {
        return "Runs everything without asking. Change that in Settings › Agents › "
          + "\(backend.displayName)."
      }
      return NodChatMode.auto.detail(on: engine, asksNothing: false, holdsOwnFolder: holdsOwnFolder)
    case .auto where [.copilotSDK, .codex, .antigravity].contains(engine):
      return "Works on its own, \(engine.shortName) decides when to ask"
    case .auto where engine == .claudeAgentSDK:
      return
        "Works on its own, Claude decides when to ask. Its checks can cost a little extra on your key."
    case .auto: return "Works on its own, asks only when a step is risky"
    case .plan: return "Reads only, and proposes steps to approve"
    }
  }
}

extension NodEngine {
  var settingsBackend: CLISessionBackendKind? {
    switch self {
    case .copilotSDK: return .copilotCLI
    case .antigravity: return .antigravity
    case .codex, .claudeAgentSDK, .openCode: return nil
    }
  }
}

extension GraphcodeSettings {
  /// The same rule as `asksNothing` in NodRuntime: without one of these, the provider looks at
  /// each step or the chat stays on Ask.
  func asksNothingInNod(on engine: NodEngine) -> Bool {
    guard nod.messagesOtherLoops == .send, nod.shell != .never, nod.network != .never else {
      return false
    }
    switch engine {
    case .copilotSDK: return [.allowEverything, .yoloAutopilot].contains(copilotPermissions)
    case .antigravity: return antigravityPermissions == .skipPermissions
    case .codex, .claudeAgentSDK, .openCode: return false
    }
  }
}

/// What "Always allow" would let run without asking.
struct NodAlwaysRule: Equatable {
  enum Reach: Equatable { case command, address, start }

  var reach = Reach.command
  var command: String
  var patterns: [String]

  /// Marks an entry of the list that stands for one line, letter by letter. In any other a
  /// star is a wildcard and `|` parts two commands, so such a line would allow more than itself.
  static let exactly = "= "

  /// The line such an entry stands for.
  static func line(_ pattern: String) -> String? {
    pattern.hasPrefix(exactly) ? String(pattern.dropFirst(exactly.count)) : nil
  }

  /// No rule means the runtime only remembers the answer until it starts again.
  static func rules(for ask: NodEvent.PermissionAsked) -> [NodAlwaysRule] {
    guard ask.always == nil, ask.kind == .shell || ask.kind == .network else { return [] }
    let command = ask.subject.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty else { return [] }
    if ask.kind == .network, command.hasPrefix("http") {
      return [
        NodAlwaysRule(reach: .address, command: command, patterns: [exactly + command])
      ]
    }
    let isWords = ["`", "$(", "<(", ">(", "*"].allSatisfy { !command.contains($0) }
    let parts = command.split { $0 == "\n" || $0 == ";" || $0 == "|" }
      .flatMap { String($0).components(separatedBy: "&&") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    let rule = NodAlwaysRule(
      command: command,
      patterns: isWords && !spacesMatter(in: command) && parts == [command]
        ? [command] : [exactly + command])
    return [rule] + (isWords ? [wider(than: parts)].compactMap(\.self) : [])
  }

  /// Any other entry is compared word by word, whatever stands between two words.
  private static func spacesMatter(in command: String) -> Bool {
    let bare = command.replacing(#/"[^"'\\\s]*"|'[^"'\\\s]*'/#, with: "x")
    return bare.contains { "'\"\\\t".contains($0) } || bare.contains("  ")
  }

  /// Any arguments for the one part that builds, tests or reads, beside a folder to go to and
  /// filters that stay as they are.
  private static func wider(than parts: [String]) -> NodAlwaysRule? {
    var open: String?
    var patterns: [String] = []
    for part in parts {
      let bare = harmlessOutput.reduce(part) { $0.replacingOccurrences(of: $1, with: "") }
      guard !bare.contains(where: { "<>&".contains($0) }),
        part.count(where: { $0 == "'" }).isMultiple(of: 2),
        part.count(where: { $0 == "\"" }).isMultiple(of: 2)
      else { return nil }
      let words = bare.split(separator: " ").map(String.init)
      if let start = harmless.first(where: { words.count > $0.count && words.starts(with: $0) }) {
        guard open == nil else { return nil }
        open = start.joined(separator: " ")
        patterns.append(start.joined(separator: " ") + " *")
      } else if let first = words.first, filters.contains(first) || first == "cd" {
        patterns.append(part)
      } else {
        return nil
      }
    }
    return open.map {
      NodAlwaysRule(reach: .start, command: $0, patterns: patterns)
    }
  }

  private static let harmlessOutput = ["2>&1", "2>/dev/null", ">/dev/null"]
  private static let filters: Set<String> = [
    "head", "tail", "grep", "wc", "sort", "uniq", "cut", "cat", "jq",
  ]

  /// Commands that build, test or read, whatever follows them. The runtime still stops at an
  /// option that writes or starts a program (`matchesAllowlist`).
  private static let harmless: [[String]] = [
    "swift build", "swift test", "swiftlint lint",
    "cargo build", "cargo test", "cargo check", "cargo clippy", "cargo fmt",
    "go build", "go test", "go vet", "go fmt",
    "npm test", "npm ls", "npm view", "npm outdated", "pnpm test", "yarn test", "bun test",
    "git status", "git diff", "git log", "git show", "git add", "git blame", "git rev-parse",
    "git ls-files",
    "gh pr view", "gh pr list", "gh pr checks", "gh pr diff", "gh pr status", "gh run view",
    "gh run list", "gh issue view", "gh issue list", "gh release view", "gh release list",
    "gh repo view",
    "brew list", "brew info", "brew outdated", "docker ps", "docker images", "docker logs",
    "diskutil list", "diskutil info", "log show", "launchctl list",
    "lsof", "mdfind", "mdls", "otool",
  ].map { $0.split(separator: " ").map(String.init) }
}

extension NodChatFeature.State {
  /// Nothing is typed, so single keys belong to the open card.
  var isBoxEmpty: Bool {
    draft.isEmpty && attachments.isEmpty && quotes.isEmpty && editingQueued == nil
  }

  func cardDraft(_ id: String) -> NodCardDraft {
    card.id == id ? card : NodCardDraft(id: id)
  }

  func offers(_ command: String) -> Bool {
    transcript.options?.commands.contains(command) == true
  }

  var mode: NodChatMode {
    if transcript.options?.mode == .plan { return .plan }
    return editPolicy == .auto ? .auto : .ask
  }

  var modes: [NodChatMode] { offers("setMode") ? NodChatMode.allCases : [.ask, .auto] }

  var efforts: [NodEffort] { offers("setEffort") ? transcript.options?.levels ?? [] : [] }

  func editablePlan(_ planID: String) -> NodEditablePlan? {
    planEdits[planID] ?? transcript.plan(id: planID).map(NodEditablePlan.init)
  }

  /// Whether the open card has a use for this key.
  func takes(_ key: NodCardKey) -> Bool {
    guard isBoxEmpty, let open = transcript.openCard else { return false }
    let draft = cardDraft(open.id)
    switch open {
    case .permission(let ask):
      let rules = NodAlwaysRule.rules(for: ask).count
      guard draft.rule != nil else {
        return key.number.map { (1...3).contains($0) && ($0 != 2 || ask.offersAlways) } == true
      }
      return key == .escape || key == .up || key == .down
        || key.number.map { $0 >= 1 && $0 <= rules } == true
    case .conflict:
      return key.number.map { (1...3).contains($0) } == true
    case .question(let asked):
      guard asked.questions.indices.contains(draft.question) else { return false }
      let question = asked.questions[draft.question]
      if key == .enter { return draft.answer(to: question) != nil }
      return (!question.multiple && (key == .up || key == .down))
        || key.letter.map { $0 <= question.options.count } == true
    case .review:
      return [.character("y"), .character("n"), .character("c")].contains(key)
    case .plan:
      return key == .commandEnter && draft.changes == nil
    }
  }
}

extension NodEvent.PermissionAsked {
  var offersAlways: Bool { always != "never" }
}

extension NodCardDraft {
  /// What would be sent for this question, once something is chosen.
  func answer(to question: NodQuestion) -> NodQuestionAnswer? {
    var choices = question.options.indices.filter(picks.contains).map { question.options[$0].label }
    let own = other.trimmingCharacters(in: .whitespacesAndNewlines)
    if picks.contains(question.options.count), !own.isEmpty { choices.append(own) }
    return choices.isEmpty ? nil : NodQuestionAnswer(questionID: question.id, choices: choices)
  }
}

extension NodCardKey {
  var number: Int? {
    if case .character(let character) = self, character.isASCII {
      return character.wholeNumberValue
    }
    return nil
  }

  /// 0 for A.
  var letter: Int? {
    guard case .character(let character) = self, let value = character.asciiValue,
      (97...122).contains(value)
    else { return nil }
    return Int(value) - 97
  }
}
