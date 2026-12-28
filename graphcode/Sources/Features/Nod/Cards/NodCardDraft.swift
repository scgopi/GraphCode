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

  /// Which of the edits that wait is shown.
  var change = 0
  /// The line a comment is about.
  var line: NodDiffLine?

  /// What a key has just answered, until the log says so. Pressed twice, it answers once.
  var answered: String?

  /// Words to send back about a plan.
  var changes: String?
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
}

/// What Nod may do in this chat, in the order ⌥⌘P steps through.
enum NodChatMode: String, CaseIterable, Identifiable {
  case ask = "Ask"
  case auto = "Auto"
  case plan = "Plan"

  var id: String { rawValue }

  var detail: String {
    switch self {
    case .ask: return "Shows every edit and command first"
    case .auto: return "Works on its own, asks only when a step is risky"
    case .plan: return "Reads only, and proposes steps to approve"
    }
  }
}

/// What "Always allow" would let run without asking.
struct NodAlwaysRule: Equatable {
  var title: String
  var command: String
  var patterns: [String]

  /// No rule means the runtime only remembers the answer until it starts again.
  static func rules(for ask: NodEvent.PermissionAsked) -> [NodAlwaysRule] {
    guard ask.kind == .shell || ask.kind == .network else { return [] }
    let command = ask.subject
    // A star is a wildcard in the list, so a command that has one would allow more than itself.
    guard ["`", "$(", "<(", ">(", "*"].allSatisfy({ !command.contains($0) }) else { return [] }
    let parts = command.split { $0 == "\n" || $0 == ";" || $0 == "|" }
      .flatMap { String($0).components(separatedBy: "&&") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard !parts.isEmpty else { return [] }
    var rules = [NodAlwaysRule(title: "Only this command", command: command, patterns: parts)]
    let words = command.split(separator: " ").map(String.init)
    if ask.kind == .shell, parts.count == 1, words.count > 2, let steps = harmless[words[0]],
      steps.contains(words[1])
    {
      let start = words[0] + " " + words[1]
      rules.append(
        NodAlwaysRule(
          title: "Any command that starts with", command: start, patterns: [start + " *"]))
    }
    return rules
  }

  /// Commands that build, test or read, whatever follows them.
  private static let harmless: [String: Set<String>] = [
    "swift": ["build", "test"], "cargo": ["build", "test", "check", "clippy", "fmt"],
    "go": ["build", "test", "vet", "fmt"], "npm": ["test"], "pnpm": ["test"], "yarn": ["test"],
    "bun": ["test"], "git": ["status", "diff", "log", "show", "add"],
  ]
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

  var efforts: [NodEffort] { offers("setEffort") ? transcript.options?.efforts ?? [] : [] }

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
      guard draft.rule != nil else { return key.number.map { (1...3).contains($0) } == true }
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
