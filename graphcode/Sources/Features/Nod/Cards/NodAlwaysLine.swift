import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// What an "Always" of this chat left behind, as far as this app has seen it happen.
struct NodKeptAlways: Equatable {
  enum Undo: Equatable {
    case possible, running
    /// Off the list, but the running Nod did not say that it forgot it too.
    case offList
    /// Somebody else allowed the same.
    case stays
  }

  /// `nil` when it lasts until Nod restarts.
  var rule: NodAlwaysRule?
  /// What this click added. Empty when the rule was on the list before.
  var receipts: [NodRuleReceipt] = []
  var undo = Undo.possible
}

extension NodAlwaysRule {
  var lineCount: Int { Self.lineCount(command) }

  static func lineCount(_ command: String) -> Int {
    command.trimmingCharacters(in: .whitespacesAndNewlines)
      .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
  }

  /// Several lines are never named by the first one: that reads as if every such script were meant.
  static func script(_ command: String) -> String? {
    let count = lineCount(command)
    return count > 1 ? "this exact script, \(count) lines" : nil
  }

  var name: String {
    switch reach {
    case .command: return Self.script(command) ?? "this exact command"
    case .address: return "this exact address"
    case .start: return "any command that starts with"
    }
  }

  var title: String {
    switch reach {
    case .command: return Self.script(command).map { "Only \($0)" } ?? "Only this command"
    case .address: return "Only this address"
    case .start: return "Any command that starts with"
    }
  }

  /// The command beside the name. A script has none.
  var code: String? { reach == .command && lineCount > 1 ? nil : command }

  /// An entry without the mark also counts for one part of a longer line.
  fileprivate var isPartOfOthers: Bool { patterns.contains { Self.line($0) == nil } }
}

enum NodAlwaysWords {
  static let untilRestart = "Allow until Nod restarts"

  /// The button, where Nod keeps the answer in memory only.
  static func title(_ ask: NodEvent.PermissionAsked) -> String {
    isForOneTool(ask) ? "Always this tool, in this chat" : untilRestart
  }

  private static func isForOneTool(_ ask: NodEvent.PermissionAsked) -> Bool {
    ask.kind == .mcpTool && ask.always == "chat"
  }

  /// What "Always" covers, said before anybody agrees. `nil` when there is something to choose.
  static func coverage(_ ask: NodEvent.PermissionAsked, project: String?) -> String? {
    guard ask.offersAlways else { return nil }
    let rules = NodAlwaysRule.rules(for: ask)
    guard rules.count < 2 else { return nil }
    guard let rule = rules.first else {
      return isForOneTool(ask)
        ? "Always covers \(unlisted(ask)), in this chat until Nod restarts."
        : "\(title(ask)) covers \(unlisted(ask)), in this chat only."
    }
    let joined =
      rule.isPartOfOthers ? ", alone or joined with other commands you allow," : ","
    let place = project.map { "of \($0)" } ?? "on this Mac"
    return "Always covers \(rule.name)\(joined) in every Nod loop \(place)."
  }

  static func unlisted(_ ask: NodEvent.PermissionAsked) -> String {
    switch ask.kind {
    case .editOutsideWorktree: return "every change to this file"
    case .mcpTool: return "every use of this tool, whatever Nod gives it"
    case .messageLoop: return "every message like this one"
    case .shell, .network: return "this exact command"
    }
  }

  private static func unlistedLine(_ ask: NodEvent.PermissionAsked) -> String {
    switch ask.kind {
    case .editOutsideWorktree: return "every change to"
    case .mcpTool: return "every use of"
    case .messageLoop: return "every message like"
    case .shell, .network: return "this exact command"
    }
  }

  struct Line: Equatable {
    var words: String
    var code: String?
    var after = ""

    var spoken: String { [words, code].compactMap(\.self).joined(separator: " ") + after }
  }

  static func line(_ card: NodTranscript.PermissionCard, _ kept: NodKeptAlways?) -> Line {
    let rules = NodAlwaysRule.rules(for: card.ask)
    let started =
      card.ask.kind == .shell || card.ask.kind == .network
      ? "The command had already started." : "Nod had already gone ahead this time."
    guard let rule = kept?.rule ?? (rules.count == 1 ? rules[0] : nil) else {
      if rules.isEmpty {
        let covers = unlistedLine(card.ask)
        if card.isForgotten {
          return Line(words: "Taken back: \(covers)", code: card.ask.subject, after: ". \(started)")
        }
        return Line(
          words: (card.isOver ? "Was allowed until Nod restarted" : "Allowed until Nod restarts")
            + ": \(covers)", code: card.ask.subject)
      }
      // Two rules were on offer, and this app did not see which one was chosen.
      let verb = card.isForgotten ? "You no longer always allow" : "You always allow"
      if let script = NodAlwaysRule.script(card.ask.subject) {
        return Line(words: "\(verb) \(script)")
      }
      return Line(words: verb, code: card.ask.subject)
    }
    if card.isForgotten {
      return Line(words: "Taken back: \(rule.name)", code: rule.code, after: ". \(started)")
    }
    switch kept?.undo {
    case .offList:
      return Line(
        words: "Off your list: \(rule.name)", code: rule.code,
        after: ". \(started) Nod did not answer, so this chat may allow it until Nod restarts.")
    case .stays:
      return Line(
        words: "Always allowed: \(rule.name)", code: rule.code,
        after: ". It stays, because it was allowed somewhere else too. Settings can remove it.")
    default:
      let wasListed = kept?.receipts.isEmpty == true
      return Line(
        words: "Always allowed: \(rule.name)", code: rule.code,
        after: wasListed ? ". It was on your list before." : "")
    }
  }
}

extension NodChatFeature.State {
  /// Only what can really be taken back: by a runtime that can forget, and what this click added.
  func canUndoAlways(_ card: NodTranscript.PermissionCard) -> Bool {
    guard offers("forgetPermission"), !card.isForgotten, let kept = keptAlways[card.key],
      kept.undo == .possible || kept.undo == .offList
    else { return false }
    return kept.rule == nil ? !card.isOver : !kept.receipts.isEmpty
  }
}

/// The folded card after "Always": what is allowed now, and the way back.
struct NodAlwaysLine: View {
  static let longest = 60

  let card: NodTranscript.PermissionCard
  let store: StoreOf<NodChatFeature>
  @Binding var isOpen: Bool
  /// The command stands above it already.
  var isInStep = false

  private var line: NodAlwaysWords.Line {
    NodAlwaysWords.line(card, store.keptAlways[card.key])
  }

  var body: some View {
    let line = line
    let command = card.ask.subject
    let isCut = !isInStep && (line.code.map { $0.count > Self.longest } ?? true)
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        NodSettledLine(card.isForgotten ? "arrow.uturn.backward" : "checkmark", words(line))
          .layoutPriority(1)
        if isCut {
          Button(isOpen ? "Hide" : "Show") { isOpen.toggle() }
            .buttonStyle(NodLinkButtonStyle())
            .fixedSize()
            .help("The whole text")
        }
        if store.state.canUndoAlways(card) {
          Button("Undo") { store.send(.card(.alwaysUndoTapped(card.key))) }
            .buttonStyle(NodLinkButtonStyle())
            .fixedSize()
            .help("Nod asks again next time. What has already started goes on.")
        }
      }
      if isCut, isOpen { NodCommandText(text: command).padding(.leading, 23) }
    }
  }

  private func words(_ line: NodAlwaysWords.Line) -> Text {
    var text = Text(line.words)
    if let code = line.code, !isInStep || code != card.ask.subject {
      let short = NSAttributedString.shortened(code, limit: Self.longest)
      text = Text("\(text) \(Text.nodCode(short))")
    }
    let time = card.decidedAt.map { NodMoment.time($0) }
    if line.after.isEmpty { return Text("\(text)\(time.map { ", " + $0 } ?? "")") }
    return Text("\(text)\(time.map { ", " + $0 } ?? "")\(line.after)")
  }
}

/// A command in full.
struct NodCommandText: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.nod(size: 12.5, design: .monospaced))
      .lineSpacing(3)
      .foregroundStyle(NodStyle.ink)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .fill(NodTokens.Palette.surfaceGround))
  }
}
