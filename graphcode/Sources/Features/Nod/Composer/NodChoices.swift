import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Under the message: the model with how long it thinks, and what Nod may do.
struct NodChoices: View {
  let store: StoreOf<NodChatFeature>
  let paneWidth: CGFloat
  let panel: NodPickerPanel

  @Environment(\.openURL) private var openURL
  @State private var isModeOpen = false
  /// The message box takes the keyboard back.
  var onDone: () -> Void = {}

  var body: some View {
    let state = store.state
    let shown = state.shownModel
    HStack(spacing: 2) {
      NodModelButton(
        choice: state.shownChoice, name: shown.name, picked: shown.picked, level: state.shownLevel,
        context: state.shownContext,
        problem: state.usedUp()[state.shownChoice.engine].map { NodPickerWords.usedUp(until: $0) },
        isCompact: paneWidth < NodTokens.Width.compactPaneBelow, isOpen: panel.isOpen,
        action: toggle
      )
      .onChange(of: panel.isOpen ? state.pickerFacts : nil) { _, facts in
        if let facts { panel.model?.update(facts) }
      }
      .onDisappear { panel.close(byKey: false) }
      mode
    }
  }

  private var mode: some View {
    Button {
      isModeOpen.toggle()
    } label: {
      NodChoiceLabel(store.state.mode.rawValue)
    }
    .buttonStyle(NodPickerFill(radius: 6))
    .fixedSize()
    .help("What Nod may do (⌥⌘P)")
    .accessibilityLabel("What Nod may do: \(store.state.mode.rawValue)")
    .popover(isPresented: $isModeOpen, arrowEdge: .top) {
      NodModeMenu(store: store) { isModeOpen = false }
    }
  }

  private func toggle() {
    if panel.isOpen { return panel.close() }
    if panel.isClosingClick(NSApp.currentEvent) { return }
    store.send(.modelMenu(.opened))
    let model = NodPickerModel(facts: store.state.pickerFacts, actions: actions)
    let scale = max(NodTextSize.shared.scale, 1)
    panel.open(model, side: .above, isNarrow: paneWidth < 512 * scale) { byKey in
      store.send(.modelMenu(.closed))
      if byKey { onDone() }
    }
  }

  private var actions: NodPickerActions {
    NodPickerActions(
      pick: { store.send(.modelMenu(.picked($0))) },
      pickLevel: { store.send(.modelMenu(.levelPicked($0, $1))) },
      pickContext: { store.send(.modelMenu(.contextPicked($0, $1))) },
      setFavorites: { store.send(.modelMenu(.favoritesChanged($0))) },
      useForNewLoops: { store.send(.modelMenu(.useForNewLoops($0, $1, $2))) },
      signIn: { store.send(.message(.engineChosen($0))) },
      changeAccount: { _ in store.send(.settingsTapped) },
      openPage: { openURL($0) },
      checkAgain: { store.send(.modelMenu(.opened)) },
      lookForUpdate: { store.send(.modelMenu(.lookForUpdate)) },
      close: { panel.close() })
  }
}

/// A choice under the message: its value and a small arrow, no box.
struct NodChoiceLabel: View {
  let title: String

  init(_ title: String) { self.title = title }

  var body: some View {
    HStack(spacing: 6) {
      Text(title).lineLimit(1)
      Image(systemName: "chevron.down").font(.nod(size: 8, weight: .medium))
        .foregroundStyle(NodStyle.muted)
    }
    .font(.nod(size: 12.5))
    .foregroundStyle(NodStyle.secondary)
    .padding(.horizontal, 8)
    .frame(minHeight: 28)
    .contentShape(Rectangle())
  }
}

struct NodModeMenu: View {
  let store: StoreOf<NodChatFeature>
  var settings = SettingsModel.shared.settings
  let onDone: () -> Void

  var body: some View {
    let holdsOwnFolder =
      store.hosted == nil && store.directory.map { NodOwnFolders.lie(in: $0) } == true
    VStack(alignment: .leading, spacing: 0) {
      ForEach(store.state.modes) { mode in
        NodChoiceRow(
          title: mode.rawValue,
          detail: mode.detail(
            on: store.state.engine,
            asksNothing: settings.asksNothingInNod(on: store.state.engine),
            holdsOwnFolder: holdsOwnFolder),
          detailLines: 3,
          isOn: mode == store.state.mode
        ) {
          store.send(.card(.modeChosen(mode)))
          onDone()
        }
      }
      NodMenuLine()
      NodMenuRow(
        symbol: "lock", title: Text("Commands that never ask").font(NodMenuMetrics.choiceFont)
      ) {
        store.send(.settingsTapped)
        onDone()
      }
    }
    .padding(6)
    .frame(width: 360)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

/// One of a few: its name, what it means, and a tick at the one in use.
struct NodChoiceRow: View {
  let title: String
  var detail = ""
  var detailLines = 1
  let isOn: Bool
  let action: () -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: "checkmark")
          .font(.nod(size: 11, weight: .semibold))
          .foregroundStyle(NodStyle.ink)
          .opacity(isOn ? 1 : 0)
          .frame(width: NodMenuMetrics.iconWidth)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.nod(size: 13, weight: detail.isEmpty ? .regular : .semibold))
            .foregroundStyle(NodStyle.ink)
            .lineLimit(1)
          if !detail.isEmpty {
            Text(detail).font(.nod(size: 12.5))
              .foregroundStyle(isHovering ? NodStyle.body : NodStyle.secondary)
              .lineLimit(detailLines)
              .fixedSize(horizontal: false, vertical: detailLines > 1)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, detail.isEmpty ? 6 : 8)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isHovering ? NodTokens.Palette.surfaceSelected : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isHovering = $0 }
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }
}

extension NodEngine {
  /// What a rejected Claude key or Copilot sign-in can be swapped for.
  var other: NodEngine { self == .claudeAgentSDK ? .copilotSDK : .claudeAgentSDK }
}

/// What waits for the running turn to end, on top of the message box.
struct NodQueueStrip: View {
  let messages: [NodEvent.UserMessage]
  let store: StoreOf<NodChatFeature>

  var body: some View {
    VStack(spacing: 0) {
      ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
        row(message, index)
          .overlay(alignment: .bottom) {
            if index < messages.count - 1 {
              Rectangle().fill(NodStyle.hairline).frame(height: 1)
            }
          }
          .help(message.text)
      }
    }
    .padding(.bottom, NodTokens.Radius.messageBox)
    .background(strip.fill(NodTokens.Palette.surfaceSidebar))
    .overlay(strip.stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
    .padding(.bottom, -NodTokens.Radius.messageBox)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Queued messages")
  }

  private func row(_ message: NodEvent.UserMessage, _ index: Int) -> some View {
    let isEditing = store.editingQueued?.message.id == message.id
    let words = message.text.split(separator: "\n").first.map(String.init) ?? "Attachments"
    return HStack(spacing: 2) {
      Text(isEditing ? "Editing" : index == 0 ? "Next" : "Then")
        .font(.nod(size: 12.5))
        .foregroundStyle(isEditing ? NodStyle.actionInk : NodStyle.muted)
        .frame(width: 54, alignment: .leading)
      Text(words)
        .font(.nod(size: 13))
        .foregroundStyle(isEditing ? NodStyle.secondary : NodStyle.body)
        .lineLimit(1)
      Spacer(minLength: 8)
      if !isEditing {
        if store.transcript.isRunning, store.state.offers("sendQueuedNow") {
          NodCardLink(title: "Send now") { store.send(.card(.queuedSendNow(message.id))) }
            .fixedSize()
        }
        if store.state.offers("editQueued") {
          tool("pencil", "Edit") { store.send(.card(.queuedEdit(message.id))) }
        }
      }
      if store.state.offers("removeQueued") {
        tool("xmark", "Remove") { store.send(.card(.queuedRemoved(message.id))) }
      }
    }
    .padding(.leading, 16)
    .padding(.trailing, 6)
    .frame(minHeight: 36)
  }

  private func tool(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View
  {
    Button(action: action) {
      Image(systemName: symbol).font(.nod(size: 11)).foregroundStyle(NodStyle.secondary)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(label)
    .accessibilityLabel(label)
  }

  private var strip: UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: NodTokens.Radius.messageBox, topTrailingRadius: NodTokens.Radius.messageBox)
  }
}
