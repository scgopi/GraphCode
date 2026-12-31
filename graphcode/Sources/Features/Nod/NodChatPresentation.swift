import Foundation
import GraphcodeKit

enum NodChatPresentation {
  /// What sits beside the model chip: dollars on the Claude engine, premium requests on
  /// Copilot, which bills those instead, and tokens where an engine reports neither.
  static func costLabel(for transcript: NodTranscript) -> String? {
    if transcript.session?.engine == .copilotSDK || transcript.totalPremiumRequests > 0 {
      let count = transcript.totalPremiumRequests
      return count == 0 ? nil : "\(count) premium"
    }
    if transcript.session?.engine.isInstalledProgram == true {
      let count = transcript.totalTokens
      return count == 0
        ? nil : "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) tokens"
    }
    guard transcript.totalCostUSD > 0 else { return nil }
    return String(format: "$%.2f", transcript.totalCostUSD)
  }

  /// The catalog's name for a model this engine offers, else the family read off the id.
  static func modelLabel(_ model: String?, engine: NodEngine) -> String {
    guard let model else { return "Model" }
    return NodModelCatalog.model(id: model, engine: engine)?.displayName ?? modelLabel(model)
  }

  /// What a chat runs on, for the person: what answered last where that is known, else the pick.
  struct Model: Equatable {
    var name: String
    /// The pick, when another model answers.
    var picked: String?
  }

  static func model(picked: String?, answering: String?, engine: NodEngine) -> Model {
    let isOpen = picked == "default" || picked == "auto"
    let pick = isOpen ? "Auto" : modelLabel(picked, engine: engine)
    guard let answering, !["default", "auto"].contains(answering) else { return Model(name: pick) }
    let model = NodModelCatalog.answering(answering, engine: engine)
    let name = engine == .claudeAgentSDK ? modelLabel(answering) : model.displayName
    if isOpen { return Model(name: "Auto (\(name))") }
    if name == pick || picked.map({ NodModelCatalog.answering($0, engine: engine).id }) == model.id
    {
      return Model(name: pick)
    }
    return Model(name: name, picked: pick)
  }

  /// `Sonnet`, from `claude-sonnet-4-5` or `sonnet`; anything unrecognised is shown as is.
  static func modelLabel(_ model: String) -> String {
    let lower = model.lowercased()
    for family in ["opus", "sonnet", "haiku", "fable"] where lower.contains(family) {
      return family.prefix(1).uppercased() + family.dropFirst()
    }
    if lower.hasPrefix("gpt-") { return "GPT-" + model.dropFirst(4) }
    return model
  }

  /// `9s`, `2m 05s`, `1h 12m`.
  static func elapsed(seconds: Int) -> String {
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return String(format: "%dm %02ds", seconds / 60, seconds % 60) }
    return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
  }

  /// `0.2s`, `16.8s`, `2m 05s`.
  static func stepDuration(ms: Int) -> String {
    ms < 60_000 ? String(format: "%.1fs", Double(ms) / 1000) : elapsed(seconds: ms / 1000)
  }
}

// MARK: - Composer menus

struct NodSlashCommand: Equatable, Identifiable {
  /// `/review this`, and not a path. The runtime has the same rule in `isCommand`.
  static func begins(_ text: String) -> Bool {
    text.prefixMatch(of: #/\s*\/[A-Za-z][A-Za-z0-9:_.\-]*(\s|$)/#) != nil
  }

  enum Group: String, Equatable {
    case thisLoop = "This loop"
    case graph = "The graph"
  }

  var name: String
  var detail: String
  var group: Group

  var id: String { name }

  /// Whether it waits for more words after it is picked.
  var takesArgument: Bool { ["side", "handoff", "ask", "promote"].contains(name) }

  /// Design 2b: the CLIs' verbs where they overlap, graph verbs grouped apart because they
  /// act on other loops.
  static let all: [NodSlashCommand] = [
    .init(name: "plan", detail: "Draft steps before touching anything", group: .thisLoop),
    .init(name: "goal", detail: "Set or edit the done condition", group: .thisLoop),
    .init(name: "fork", detail: "Branch the conversation from here", group: .thisLoop),
    .init(name: "compact", detail: "Summarise older turns, keep the goal", group: .thisLoop),
    .init(name: "side", detail: "Ask beside this chat while it works", group: .thisLoop),
    .init(name: "handoff", detail: "Pass a brief to a downstream loop", group: .graph),
    .init(name: "ask", detail: "Message a sibling loop", group: .graph),
    .init(name: "promote", detail: "Turn this Main loop into a type", group: .graph),
  ]

  static func matching(_ query: String) -> [NodSlashCommand] {
    let query = query.lowercased()
    guard !query.isEmpty else { return all }
    return all.filter { $0.name.hasPrefix(query) }
  }
}

/// Something `@` can name: a file or a loop. ⏎ adds it to the message, and ⇥ writes to the
/// loop instead.
struct NodMention: Equatable, Identifiable {
  enum Kind: Equatable {
    case loop(id: UUID, isRunning: Bool, detail: String)
    case file(path: String)
  }

  var title: String
  var kind: Kind

  var id: String {
    switch kind {
    case .loop(let id, _, _): return "loop:\(id)"
    case .file(let path): return "file:\(path)"
    }
  }

  static func matching(_ query: String, in candidates: [NodMention]) -> [NodMention] {
    let query = query.lowercased()
    guard !query.isEmpty else { return candidates }
    return candidates.filter { $0.title.lowercased().contains(query) }
  }
}

/// The trigger the caret sits in: `/com` at the start of the draft, or `@bi` anywhere
/// after whitespace.
enum NodComposerTrigger: Equatable {
  case slash(String)
  case mention(String)

  static func detect(in draft: String) -> NodComposerTrigger? {
    if draft.hasPrefix("/"), !draft.contains(" "), !draft.contains("\n") {
      return .slash(String(draft.dropFirst()))
    }
    guard let at = draft.lastIndex(of: "@") else { return nil }
    let before = draft[..<at]
    guard before.isEmpty || before.last?.isWhitespace == true else { return nil }
    let query = draft[draft.index(after: at)...]
    guard !query.contains(where: \.isWhitespace) else { return nil }
    return .mention(String(query))
  }
}
