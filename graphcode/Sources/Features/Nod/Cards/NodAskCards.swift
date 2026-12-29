import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// A step Nod may not take by itself. Return does nothing here, so nobody approves one
/// while typing.
struct NodPermissionCard: View {
  let ask: NodEvent.PermissionAsked
  let store: StoreOf<NodChatFeature>
  let isActive: Bool
  var projectName = "this project"

  private var draft: NodCardDraft { store.state.cardDraft(ask.askID) }

  var body: some View {
    NodAskCard(label: "Needs you", isActive: isActive) {
      if let rule = draft.rule {
        always(rule)
      } else {
        question
      }
    }
  }

  @ViewBuilder
  private var question: some View {
    NodNeedsYou(text: store.state.isBesideMainChat ? "Side chat needs you" : "Needs you")
    NodCardTitle(text: Self.title(ask))
    subject.padding(.top, 12)
    if !ask.reason.isEmpty { NodCardWords(reason).padding(.top, 10) }
    if draft.showsReason { why.padding(.top, 10) }
    NodCardFooter {
      NodCardButton(title: "Allow once", key: "1", weight: .primary) {
        store.send(.permissionDecided(askID: ask.askID, .allowOnce))
      }
      NodCardButton(title: always, key: "2") { store.send(.card(.alwaysTapped)) }
      NodCardButton(title: "Deny", key: "3", weight: .plain) {
        store.send(.permissionDecided(askID: ask.askID, .deny))
      }
    } end: {
      NodCardLink(title: draft.showsReason ? "Hide" : "Why am I asked?") {
        store.send(.card(.reasonToggled))
      }
    }
    .padding(.top, 14)
  }

  private static let untilRestart = "Allow until Nod restarts"

  private var always: String {
    if NodAlwaysRule.rules(for: ask).isEmpty { return Self.untilRestart }
    return store.projectPath == nil ? "Always allow" : "Always in \(projectName)"
  }

  private var subject: some View {
    Text(ask.subject)
      .font(.nod(size: 13, design: .monospaced))
      .lineSpacing(4)
      .foregroundStyle(NodStyle.ink)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .fill(NodTokens.Palette.surfaceGround))
  }

  private var reason: String {
    store.editPolicy == .auto ? "Auto asks: \(ask.reason)" : ask.reason
  }

  private var why: some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      NodCardWords(
        store.editPolicy == .auto
          ? "In Auto, Nod works on its own and asks before a step that changes something "
            + "outside this folder, sends something, reads a private place, or is hard to undo."
          : "In Ask, Nod shows every edit and every command that is not on your list.")
      NodCardLink(title: "Commands that never ask") { store.send(.settingsTapped) }
    }
  }

  @ViewBuilder
  private func always(_ chosen: Int) -> some View {
    let rules = NodAlwaysRule.rules(for: ask)
    NodNeedsYou(text: rules.isEmpty ? Self.untilRestart : "Always allow")
    NodCardTitle(text: "What may run without asking?")
    if rules.isEmpty {
      subject.padding(.top, 12)
      NodCardWords("Nod will ask again after a restart.").padding(.top, 10)
    } else {
      VStack(alignment: .leading, spacing: 8) {
        ForEach(Array(rules.enumerated()), id: \.offset) { index, rule in
          NodRadioRow(isOn: index == chosen, title: rule.title, code: rule.command) {
            store.send(.card(.ruleChosen(index)))
          }
        }
      }
      .padding(.top, 12)
      NodCardWords(
        store.projectPath == nil
          ? "For every Nod loop on this Mac. You can undo it in Settings."
          : "For every Nod loop in \(projectName). You can undo it in Settings."
      )
      .padding(.top, 10)
    }
    HStack(spacing: 8) {
      NodCardButton(title: rules.isEmpty ? "Allow" : "Allow and remember", weight: .primary) {
        store.send(.card(.ruleAccepted))
      }
      NodCardButton(title: "Back", weight: .plain) { store.send(.card(.ruleCancelled)) }
    }
    .padding(.top, 14)
  }

  static func title(_ ask: NodEvent.PermissionAsked) -> String {
    switch ask.kind {
    case .shell: return "Run this command?"
    case .network where ask.subject.hasPrefix("git push"): return "Push this branch?"
    case .network where ask.subject.hasPrefix("http"): return "Open this address?"
    case .network: return "Run this command? It uses the network."
    case .editOutsideWorktree: return "Change this file?"
    case .messageLoop: return "Send this message?"
    case .mcpTool: return "Use this tool?"
    }
  }
}

struct NodRadioRow: View {
  let isOn: Bool
  let title: String
  let code: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        ZStack {
          Circle().stroke(isOn ? NodStyle.action : NodTokens.Palette.textQuiet, lineWidth: 1.5)
          if isOn { Circle().fill(NodStyle.action).padding(3) }
        }
        .frame(width: 13, height: 13)
        Text(title).font(.nod(size: 15)).foregroundStyle(NodStyle.body).fixedSize()
        Text(code)
          .font(.nod(size: 13, design: .monospaced))
          .foregroundStyle(NodStyle.ink)
          .lineLimit(1)
          .truncationMode(.middle)
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(
            RoundedRectangle(cornerRadius: NodTokens.Radius.chip)
              .fill(NodTokens.Palette.surfaceMenu)
          )
          .help(code)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }
}

/// A file another chat of this folder is still changing.
struct NodConflictCardView: View {
  let ask: NodEvent.ConflictAsked
  let store: StoreOf<NodChatFeature>
  let isActive: Bool

  var body: some View {
    NodAskCard(label: "Needs you", isActive: isActive) {
      NodNeedsYou(text: store.state.isBesideMainChat ? "Side chat needs you" : "Needs you")
      NodCardTitle(text: "\(Self.other(ask, starts: true)) is editing \(file). Change it here too?")
      if let lines = Self.lines(ask, isSide: store.state.isBesideMainChat) {
        NodCardWords(lines).padding(.top, 6)
      }
      HStack(spacing: 8) {
        NodCardButton(
          title: "Wait for \(ask.other == .loop ? "it" : "\(ask.other.rawValue) chat")", key: "1",
          weight: .primary
        ) { store.send(.card(.conflictDecided(.wait))) }
        NodCardButton(title: "Change it now", key: "2") {
          store.send(.card(.conflictDecided(.change)))
        }
        NodCardButton(title: "Cancel", key: "3", weight: .plain) {
          store.send(.card(.conflictDecided(.cancel)))
        }
      }
      .padding(.top, 14)
    }
  }

  private var file: String { (ask.file as NSString).lastPathComponent }

  static func other(_ ask: NodEvent.ConflictAsked, starts: Bool = false) -> String {
    switch ask.other {
    case .main: return starts ? "The main chat" : "the main chat"
    case .side: return starts ? "A side chat" : "the side chat"
    case .loop: return starts ? "Another loop" : "the other loop"
    }
  }

  static func lines(_ ask: NodEvent.ConflictAsked, isSide: Bool) -> String? {
    guard let others = ask.otherLines, let own = ask.ownLines else { return nil }
    func words(_ lines: NodLines) -> String {
      lines.first == lines.last ? "line \(lines.first)" : "lines \(lines.first) to \(lines.last)"
    }
    let other = ask.other == .main ? "Main chat" : ask.other == .side ? "Side chat" : "Other loop"
    let overlaps = others.first <= own.last && own.first <= others.last
    return "\(other): \(words(others)). \(isSide ? "Side chat" : "This chat"): \(words(own)). "
      + (overlaps ? "These overlap." : "These do not overlap.")
  }
}

/// One question of Nod's at a time. A letter chooses, Return sends.
struct NodQuestionCardView: View {
  let asked: NodEvent.QuestionAsked
  @Bindable var store: StoreOf<NodChatFeature>
  let isActive: Bool

  @FocusState private var isWriting: Bool

  private var draft: NodCardDraft { store.state.cardDraft(asked.askID) }
  private var question: NodQuestion {
    asked.questions[min(draft.question, asked.questions.count - 1)]
  }
  private var isLast: Bool { draft.question >= asked.questions.count - 1 }

  var body: some View {
    NodAskCard(label: "Needs you", isActive: isActive) {
      NodNeedsYou(text: heading)
      NodCardTitle(text: question.text)
      if question.multiple { boxes } else { choices }
      NodCardFooter {
        NodCardButton(title: sendTitle, weight: .primary) { store.send(.card(.answerSent)) }
          .disabled(answer == nil)
        NodCardButton(title: "Let Nod decide", weight: .plain) { store.send(.card(.leftToNod)) }
      } end: {
        if isActive {
          NodCardHint(
            text: "A to \(Self.letter(question.options.count)) chooses, Return sends"
          )
          .padding(.horizontal, 6)
        }
      }
      .padding(.top, 16)
    }
    .onChange(of: draft.fieldRequests) { isWriting = true }
  }

  private var heading: String {
    let who = store.state.isBesideMainChat ? "Side chat has a question" : "Nod has a question"
    return asked.questions.count > 1
      ? "\(who), \(draft.question + 1) of \(asked.questions.count)" : who
  }

  private var answer: NodQuestionAnswer? { draft.answer(to: question) }

  private var sendTitle: String {
    if !isLast { return "Next" }
    let count = answer?.choices.count ?? 0
    return question.multiple && count > 1 ? "Send \(count) answers" : "Send answer"
  }

  static func letter(_ index: Int) -> String {
    String(UnicodeScalar(UInt8(65 + min(index, 25))))
  }

  // MARK: One

  private var choices: some View {
    VStack(spacing: 2) {
      ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
        choice(index, option)
      }
      HStack(spacing: 12) {
        tile(question.options.count)
        ownAnswer
      }
      .padding(EdgeInsets(top: 8, leading: 12, bottom: 0, trailing: 12))
    }
    .padding(.top, 10)
    .padding(.horizontal, -6)
  }

  private func choice(_ index: Int, _ option: NodQuestion.Option) -> some View {
    let isOn = draft.picks.contains(index)
    return Button {
      store.send(.card(.optionChosen(index)))
    } label: {
      HStack(alignment: .top, spacing: 12) {
        tile(index)
        VStack(alignment: .leading, spacing: 0) {
          Text(option.label)
            .font(.nod(size: 15, weight: isOn ? .semibold : .medium))
            .foregroundStyle(NodStyle.ink)
            .frame(minHeight: 22)
          if let detail = option.detail, !detail.isEmpty {
            Text(detail)
              .font(.nod(size: 13))
              .lineSpacing(3)
              .foregroundStyle(isOn ? NodStyle.body : NodStyle.secondary)
          }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if isOn {
          Image(systemName: "checkmark").font(.nod(size: 12, weight: .semibold))
            .foregroundStyle(NodStyle.ink)
            .padding(.top, 4)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(isOn ? NodTokens.Palette.surfaceSelected.opacity(0.75) : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }

  private func tile(_ index: Int) -> some View {
    let isOn = draft.picks.contains(index)
    return Text(Self.letter(index))
      .font(.nod(size: 12, weight: .semibold))
      .foregroundStyle(isOn ? NodTokens.Palette.actionOnFill : NodStyle.body)
      .frame(width: 22, height: 22)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isOn ? NodStyle.action : NodTokens.Palette.surfaceControl))
  }

  private var ownAnswer: some View {
    TextField(
      "Something else",
      text: Binding(get: { draft.other }, set: { store.send(.card(.otherChanged($0))) })
    )
    .textFieldStyle(.plain)
    .font(.nod(size: 15))
    .foregroundStyle(NodStyle.ink)
    .focused($isWriting)
    .onSubmit { store.send(.card(.answerSent)) }
    .padding(.bottom, 4)
    .overlay(alignment: .bottom) {
      Rectangle().fill(NodTokens.Palette.lineStrong).frame(height: 1)
    }
    .accessibilityLabel("Your own answer")
  }

  // MARK: Several

  private var boxes: some View {
    VStack(alignment: .leading, spacing: 9) {
      ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
        let isOn = draft.picks.contains(index)
        Button {
          store.send(.card(.optionChosen(index)))
        } label: {
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            box(isOn)
            Text(option.label).font(.nod(size: 15)).foregroundStyle(NodStyle.body)
            if let detail = option.detail, !detail.isEmpty {
              Text(detail).font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
            }
            Spacer(minLength: 0)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
      }
      HStack(spacing: 10) {
        box(draft.picks.contains(question.options.count))
        ownAnswer
      }
    }
    .padding(.top, 12)
  }

  private func box(_ isOn: Bool) -> some View {
    RoundedRectangle(cornerRadius: 3.5)
      .fill(isOn ? NodStyle.action : NodTokens.Palette.surfaceControl)
      .overlay {
        if isOn {
          Image(systemName: "checkmark").font(.nod(size: 9, weight: .bold))
            .foregroundStyle(NodTokens.Palette.actionOnFill)
        } else {
          RoundedRectangle(cornerRadius: 3.5).stroke(NodStyle.muted, lineWidth: 1)
        }
      }
      .frame(width: 15, height: 15)
      .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
  }
}

/// What a person answered, where the card was.
struct NodAnsweredLines: View {
  let item: NodTranscript.Item

  var body: some View {
    switch item {
    case .permission(let card): NodSettledLine(symbol(card), words(card))
    case .question(let card):
      if card.isDropped || card.resolved?.stopped == true {
        NodSettledLine("clock", Text("No answer needed, the turn was stopped"))
      } else {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(card.asked.questions, id: \.id) { question in
            let answer = card.resolved?.answers.first { $0.questionID == question.id }
            NodSettledLine(
              "checkmark",
              Text(question.text + " ")
                + Text(answer?.choices.joined(separator: ", ") ?? "Nod decides")
                .fontWeight(.semibold).foregroundStyle(NodStyle.ink))
          }
        }
      }
    case .conflict(let card): conflict(card)
    default: EmptyView()
    }
  }

  private func symbol(_ card: NodTranscript.PermissionCard) -> String {
    card.isDropped ? "clock" : card.decision == .deny ? "xmark" : "checkmark"
  }

  private func words(_ card: NodTranscript.PermissionCard) -> Text {
    if card.isDropped { return Text("No answer needed, the turn was stopped") }
    let subject = Text.nodCode(NSAttributedString.shortened(card.ask.subject, limit: 60))
    let time = card.decidedAt.map { ", " + NodMoment.time($0) } ?? ""
    switch card.decision {
    case .deny: return Text("You denied \(subject)\(time)")
    case .alwaysAllow where NodAlwaysRule.rules(for: card.ask).isEmpty:
      return Text("You allow \(subject) until Nod restarts\(time)")
    case .alwaysAllow: return Text("You always allow \(subject)\(time)")
    default: return Text("You allowed \(subject) once\(time)")
    }
  }

  private func conflict(_ card: NodTranscript.ConflictCard) -> NodSettledLine {
    let file = Text.nodCode((card.asked.file as NSString).lastPathComponent)
    let other = NodConflictCardView.other(card.asked)
    switch card.decision {
    case .wait: return NodSettledLine("clock", Text("Waited for \(other) to finish with \(file)"))
    case .change: return NodSettledLine("checkmark", Text("Changed \(file) beside \(other)"))
    case .cancel: return NodSettledLine("xmark", Text("Cancelled, \(file) was not changed here"))
    case nil: return NodSettledLine("clock", Text("No answer needed, the turn was stopped"))
    }
  }
}
