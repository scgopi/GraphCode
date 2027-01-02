import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// The types as one line of buttons under the message box. ⌘1 to ⌘5, in the order of the enum.
struct LoopTypeChips: View {
  let types: [LoopType]
  let chosen: LoopType
  let choose: (LoopType) -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { chips(types[...]) }
      VStack(spacing: 8) {
        HStack(spacing: 8) { chips(types.prefix(3)) }
        HStack(spacing: 8) { chips(types.dropFirst(3)) }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Type")
  }

  private func chips(_ types: ArraySlice<LoopType>) -> some View {
    ForEach(types, id: \.self) { type in
      let isChosen = type == chosen
      Button {
        choose(type)
      } label: {
        HStack(spacing: 8) {
          LoopTypeSquare(type: type)
          Text(type.displayName).font(.nod(size: 13, weight: isChosen ? .semibold : .regular))
        }
        .foregroundStyle(isChosen ? NodStyle.ink : NodStyle.body)
        .padding(EdgeInsets(top: 0, leading: 11, bottom: 0, trailing: 14))
        .frame(height: 32)
        .background(
          Capsule().fill(isChosen ? Self.chosenFill : Self.fill).padding(1)
            .background(
              Capsule().fill(
                isChosen ? NodTokens.Palette.lineBoxTyping : NodTokens.Palette.lineQuiet))
        )
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .fixedSize()
      .keyboardShortcut(Self.key(type), modifiers: .command)
      .help("\(LoopTypeChooser.whatItDoes(type)) (⌘\(Self.key(type).character))")
      .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
  }

  private static let fill = NodTokens.LoopTypes.chip
  private static let chosenFill = NodTokens.LoopTypes.chipChosen

  static func key(_ type: LoopType) -> KeyEquivalent {
    let place = LoopType.allCases.firstIndex(of: type) ?? 0
    return KeyEquivalent(Character("\(place + 1)"))
  }

  static func sentence(_ type: LoopType) -> String {
    switch type {
    case .sketch: "Just start. It works with you until you close it."
    case .goalBased: "Works until it is done, and checks that by itself."
    case .timeBased: "Runs again on a schedule."
    case .turnBased: "Stops after each step, for you to look."
    case .composite: "A group of loops. Nothing runs until you have tried it once and armed it."
    }
  }
}

/// A name and its field, in the message box under what was written.
struct NewLoopLine<Content: View>: View {
  let label: String
  var isFromTemplate = false
  var help: String?
  @ViewBuilder let content: Content

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      HStack(spacing: 6) {
        if isFromTemplate {
          Circle().fill(Theme.paneFocusTint).frame(width: 5, height: 5)
            .help("From the template")
            .accessibilityLabel("From the template")
        }
        Text(label).font(.nod(size: 13)).foregroundStyle(NodStyle.secondary)
      }
      .frame(width: 112, height: 28, alignment: .leading)
      VStack(alignment: .leading, spacing: 4) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.vertical, 3)
    .help(help ?? "")
    .accessibilityElement(children: .contain)
    .accessibilityLabel(label)
  }
}

struct NewLoopNote: View {
  let text: String

  var body: some View {
    Text(text).font(.nod(size: 12)).foregroundStyle(NodStyle.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct NewLoopField: View {
  let label: String
  var placeholder = ""
  @Binding var text: String
  var isMono = false
  var takesFocusRequest: Binding<Bool>?
  var onTokenJump: () -> Bool = { false }
  let submit: () -> Void

  @FocusState private var isFocused: Bool

  var body: some View {
    TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(NodStyle.secondary))
      .textFieldStyle(.plain)
      .font(isMono ? .system(size: 12.5, design: .monospaced) : .nod(size: 13))
      .foregroundStyle(NodStyle.ink)
      .focused($isFocused)
      .onSubmit(submit)
      .onKeyPress(.tab) { onTokenJump() ? .handled : .ignored }
      .claimingFocus(when: takesFocusRequest, focus: $isFocused)
      .padding(.horizontal, 10)
      .frame(height: 28)
      .background(RoundedRectangle(cornerRadius: 7).fill(NodTokens.Palette.surfaceControl))
      .overlay {
        if isFocused {
          RoundedRectangle(cornerRadius: 7)
            .strokeBorder(NodTokens.Palette.lineTyping, lineWidth: 1)
        }
      }
      .accessibilityLabel(label)
  }
}

struct NewLoopMenu<Choice: Hashable>: View {
  let label: String
  let choices: [(Choice, String)]
  @Binding var chosen: Choice

  private var words: String { choices.first { $0.0 == chosen }?.1 ?? "" }

  var body: some View {
    Menu {
      Picker(label, selection: $chosen) {
        ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
      }
      .pickerStyle(.inline)
      .labelsHidden()
    } label: {
      HStack(spacing: 8) {
        Text(words).font(.nod(size: 13)).foregroundStyle(NodStyle.ink).lineLimit(1)
        Spacer(minLength: 4)
        Image(systemName: "chevron.down").font(.nod(size: 9, weight: .medium))
          .foregroundStyle(NodStyle.muted)
      }
      .padding(.horizontal, 10)
      .frame(height: 28)
      .frame(maxWidth: .infinity)
      .contentShape(Rectangle())
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(NodPickerFill(normal: NodTokens.Palette.surfaceControl, radius: 7))
    .accessibilityLabel("\(label): \(words)")
  }
}

/// What each type asks for beyond the task itself.
struct NewLoopLines: View {
  @Bindable var store: StoreOf<ProjectFeature>
  @Binding var showsMore: Bool
  let submit: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Rectangle().fill(NodTokens.Palette.lineQuiet).frame(height: 1).padding(.bottom, 8)
      switch store.draftLoopType {
      case .sketch: EmptyView()
      case .goalBased: goal
      case .timeBased: timed
      case .turnBased: turn
      case .composite: composite
      }
      if store.draftLoopType != .composite, store.draftLoopType != .sketch {
        if isMore { name }
        Button(isMore ? "Less" : moreTitle) { toggleMore() }
          .buttonStyle(.plain)
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
          .frame(height: 26)
          .contentShape(Rectangle())
          .accessibilityLabel(isMore ? "Less" : moreTitle)
      }
    }
    .padding(.top, 12)
  }

  private var isMore: Bool { showsMore || store.isMetricExpanded || store.isBudgetExpanded }

  private var moreTitle: String {
    store.draftLoopType == .goalBased ? "More: measured by, token budget, name" : "More: name"
  }

  private func toggleMore() {
    let opens = !isMore
    showsMore = opens
    store.isMetricExpanded = false
    store.isBudgetExpanded = false
  }

  private func isSet(_ key: ProjectFeature.TemplateFieldKey) -> Bool {
    store.templateSetFields.contains(key)
  }

  private func field(
    _ label: String, _ placeholder: String, _ text: Binding<String>, isMono: Bool = false,
    token: ProjectFeature.TemplateTokenField? = nil
  ) -> some View {
    NewLoopField(
      label: label, placeholder: placeholder, text: text, isMono: isMono,
      takesFocusRequest: token.map(store.templateFocus), onTokenJump: store.tokenJump,
      submit: submit)
  }

  private var name: some View {
    NewLoopLine(label: "Name") {
      field("Name", "It names itself once it starts", $store.draftTitle)
    }
  }

  // MARK: Goal

  @ViewBuilder private var goal: some View {
    NewLoopLine(label: "Done when") {
      field("Done when", "What you want to see when it is done", $store.draftDoneWhen)
    }
    NewLoopLine(
      label: "Check", isFromTemplate: isSet(.doneCheck),
      help:
        "Runs now and then while the loop works. It is done when the command ends without error."
    ) {
      HStack(spacing: 8) {
        field(
          "Check", "A command that succeeds when it is done", $store.draftPredicate, isMono: true,
          token: .doneCheck)
        if !store.draftPredicate.trimmingCharacters(in: .whitespaces).isEmpty {
          Button {
            store.send(.doneCheckTestTapped)
          } label: {
            Text(store.isTestingDoneCheck ? "Testing…" : "Test")
              .font(.nod(size: 12.5)).foregroundStyle(NodStyle.ink)
              .padding(.horizontal, 12)
              .frame(height: 28)
              .contentShape(Rectangle())
          }
          .buttonStyle(NodPickerFill(normal: NodTokens.Palette.surfaceControl, radius: 7))
          .fixedSize()
          .disabled(store.isTestingDoneCheck)
          .help("Runs it once, in the same place as the loop will")
        }
      }
      if let outcome = store.doneCheckOutcome {
        Text(outcome.summary).font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(outcome.passed ? NodStyle.ink : NodStyle.attentionInk)
          .textSelection(.enabled)
      }
    }
    if isMore {
      NewLoopLine(
        label: "Measured by", isFromTemplate: isSet(.metric),
        help: "A command that prints one number. It runs once for each pass."
      ) {
        HStack(spacing: 8) {
          field(
            "Measured by", "A command that prints a number", $store.draftMetric, isMono: true,
            token: .metric)
          if !store.draftMetric.isEmpty {
            NewLoopMenu(
              label: "Better is",
              choices: [
                (MetricDirection.maximize, "Higher is better"),
                (.minimize, "Lower is better"),
              ], chosen: $store.draftMetricDirection
            )
            .frame(width: 150)
          }
        }
      }
      NewLoopLine(
        label: "Token budget",
        help: "It stops once its agent reports this many tokens, cached ones included. An agent "
          + "that reports nothing is never stopped."
      ) {
        field("Token budget", "No limit", $store.draftBudget, isMono: true)
      }
    }
  }

  // MARK: Timed

  @ViewBuilder private var timed: some View {
    NewLoopLine(label: "Repeat", isFromTemplate: isSet(.cadence)) {
      NewLoopMenu(
        label: "Repeat",
        choices: ProjectFeature.IntervalChoice.allCases.map { ($0, Self.words($0)) },
        chosen: $store.draftInterval)
      if store.draftInterval == .custom {
        field("Every", "30m, 2h or 3d", $store.draftCustomInterval, isMono: true)
      }
    }
    if !store.effectiveDraftUsesHeartbeat {
      NewLoopLine(label: "Stop after") {
        field("Stop after", "Never. Or: 20 runs, 3 days", $store.draftStopAfter)
      }
    }
    if store.draftRequiresDaemonHeartbeat {
      NewLoopLine(label: "Started by") {
        NewLoopNote(text: "GraphCode, as this agent keeps no schedule of its own")
          .frame(minHeight: 28)
      }
    } else if SettingsModel.shared.settings.daemonHeartbeatEnabled {
      NewLoopLine(label: "Started by") {
        NewLoopMenu(
          label: "Started by",
          choices: [(false, "The agent itself, with /loop"), (true, "GraphCode")],
          chosen: $store.draftUsesHeartbeat)
      }
    }
    if isMore, !store.triggerPreview.isEmpty {
      NewLoopLine(label: "It is sent") {
        Text(store.triggerPreview).font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(NodStyle.secondary).lineLimit(3).textSelection(.enabled)
          .frame(minHeight: 28)
      }
    }
  }

  static func words(_ choice: ProjectFeature.IntervalChoice) -> String {
    switch choice {
    case .quarterHour: "Every 15 minutes"
    case .hourly: "Every hour"
    case .sixHourly: "Every 6 hours"
    case .daily: "Every day"
    case .custom: "Another time…"
    }
  }

  // MARK: Turn and composite

  @ViewBuilder private var turn: some View {
    NewLoopLine(label: "Pause", isFromTemplate: isSet(.pausesBeforeWritesOnly)) {
      NewLoopMenu(
        label: "Pause",
        choices: [(false, "After every step"), (true, "Only before it writes files")],
        chosen: $store.draftPausesBeforeWritesOnly)
    }
    NewLoopLine(
      label: "You check for", help: "Shown to you at each pause, and told to the loop."
    ) {
      field("You check for", "Tests pass and the change stays small", $store.draftCheck)
    }
  }

  @ViewBuilder private var composite: some View {
    if let carried = store.draftSubGraph, !carried.nodes.isEmpty {
      NewLoopLine(label: "Its loops", isFromTemplate: true) {
        ForEach(carried.nodes.prefix(4)) { node in
          HStack(spacing: 9) {
            LoopTypeSquare(type: node.loopType)
            Text(node.title).font(.nod(size: 13)).foregroundStyle(NodStyle.body).lineLimit(1)
          }
          .frame(height: 22)
        }
        if carried.nodes.count > 4 { NewLoopNote(text: "and \(carried.nodes.count - 4) more") }
      }
    }
    NewLoopLine(
      label: "Schedule", help: "Local time. Nothing is scheduled until you arm the group."
    ) {
      HStack(spacing: 8) {
        NewLoopMenu(
          label: "Schedule",
          choices: ProjectFeature.CompositeSchedule.allCases.map { ($0, $0.displayName) },
          chosen: $store.draftSchedule)
        if store.draftSchedule != .onATrigger {
          field("Time", "09:00", $store.draftScheduleTime, isMono: true).frame(width: 90)
        }
      }
    }
  }
}
