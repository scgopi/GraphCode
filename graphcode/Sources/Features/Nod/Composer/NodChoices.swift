import ComposableArchitecture
import GraphcodeKit
import SwiftUI

/// Under the message: what Nod may do, the model, and how long it thinks.
struct NodChoices: View {
  let store: StoreOf<NodChatFeature>
  /// Model and effort share one button.
  let isCompact: Bool

  @State private var open: Menu?

  private enum Menu: Hashable { case mode, model, effort, plan }

  var body: some View {
    let model = NodChatPresentation.modelLabel(store.model, engine: store.engine)
    let effort = store.transcript.options?.effort
    let hasEffort = !store.state.efforts.isEmpty
    HStack(spacing: 2) {
      if isCompact, hasEffort, let effort {
        choice(.model, "\(model), \(effort.rawValue)", "Model and effort")
      } else {
        choice(.model, model, "Model")
        if hasEffort {
          choice(.effort, effort.map { "\($0.title) effort" } ?? "Effort", "How long it thinks")
        }
      }
      choice(.mode, store.state.mode.rawValue, "What Nod may do (⌥⌘P)")
      if store.engine == .codex, !isCompact {
        choice(.plan, "Using ChatGPT plan", "Whose plan Codex uses")
      }
    }
  }

  private func choice(_ menu: Menu, _ title: String, _ help: String) -> some View {
    Button {
      open = open == menu ? nil : menu
    } label: {
      NodChoiceLabel(title)
    }
    .buttonStyle(.plain)
    .fixedSize()
    .help(help)
    .accessibilityLabel("\(help): \(title)")
    .popover(
      isPresented: Binding(get: { open == menu }, set: { if !$0, open == menu { open = nil } }),
      arrowEdge: .top
    ) {
      switch menu {
      case .mode: NodModeMenu(store: store, onDone: close)
      case .model: NodModelMenu(store: store, showsEffort: isCompact, onDone: close)
      case .effort: NodEffortMenu(store: store, onDone: close)
      case .plan: NodPlanMenu(store: store, onDone: close)
      }
    }
  }

  private func close() { open = nil }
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
    .padding(.horizontal, 7)
    .frame(minHeight: 26)
    .contentShape(Rectangle())
  }
}

struct NodModeMenu: View {
  let store: StoreOf<NodChatFeature>
  let onDone: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(store.state.modes) { mode in
        NodChoiceRow(title: mode.rawValue, detail: mode.detail, isOn: mode == store.state.mode) {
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

/// Every model Nod can use, in one group per engine. The chat's own group is open.
struct NodModelMenu: View {
  let store: StoreOf<NodChatFeature>
  var showsEffort = false
  let onDone: () -> Void

  @State private var opened: NodEngine?
  @State private var listHeight: CGFloat = 0

  init(
    store: StoreOf<NodChatFeature>, showsEffort: Bool = false, opened: NodEngine? = nil,
    onDone: @escaping () -> Void
  ) {
    self.store = store
    self.showsEffort = showsEffort
    self.onDone = onDone
    _opened = State(initialValue: opened)
  }

  var body: some View {
    let cost = NodChatPresentation.costLabel(for: store.transcript)
    let planLeft = NodChatPresentation.planLeft(for: store.transcript)
    VStack(alignment: .leading, spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          NodMenuHeader(title: title(of: store.engine))
          ownModels
          leftOut(store.engine)
          if store.state.canChangeEngine {
            ForEach(store.state.otherEngines) { offer in
              NodMenuLine()
              group(offer)
            }
          }
        }
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          listHeight = $0
        }
      }
      .frame(height: min(listHeight, 420))
      .scrollBounceBehavior(.basedOnSize)
      newChats
      if showsEffort, !store.state.efforts.isEmpty {
        NodMenuLine()
        NodMenuHeader(title: "How long it thinks")
        NodEffortRows(store: store, onDone: onDone)
      }
      if store.engine == .codex {
        NodMenuLine()
        NodPlanRows(store: store, onDone: onDone)
      }
      if cost != nil || !planLeft.isEmpty {
        NodMenuLine()
        VStack(alignment: .leading, spacing: 4) {
          if let cost { Text("This chat has used \(cost)") }
          ForEach(planLeft, id: \.self) { Text($0) }
        }
        .font(.nod(size: 12.5))
        .foregroundStyle(NodStyle.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
      }
    }
    .padding(6)
    .frame(width: 320)
    .background(NodTokens.Palette.surfaceMenu)
    .onAppear { store.send(.message(.enginesWanted)) }
  }

  @ViewBuilder private var newChats: some View {
    let kind = store.loopType.displayName.lowercased()
    if let choice = store.state.newChatChoice {
      NodMenuLine()
      NodChoiceRow(
        title: String(localized: "Use for new chats"),
        detail: Self.newChatsDetail(choice, kind, now: store.defaults?.engine),
        detailLines: 4,
        isOn: false
      ) { store.send(.message(.useForNewChatsTapped)) }
    } else if store.state.isOnDefaultModel {
      NodMenuLine()
      Text("New \(kind) loops start with this model")
        .font(.nod(size: 12.5))
        .foregroundStyle(NodStyle.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
    }
  }

  static func newChatsDetail(_ choice: NodStart, _ kind: String, now: NodEngine?) -> String {
    let model = choice.model.displayName
    guard choice.engine != now, !choice.engine.isOnlyForChats else {
      return String(localized: "New \(kind) loops will start with \(model).")
    }
    let provider = choice.engine.title
    return String(
      localized:
        "New \(kind) loops will start with \(model). Other new loops will use \(provider) too.")
  }

  private func title(of engine: NodEngine) -> String {
    switch engine {
    case .claudeAgentSDK: return "Claude, with your API key"
    case .copilotSDK: return "GitHub Copilot"
    case .codex: return "Codex, using ChatGPT plan"
    case .openCode: return "OpenCode, with your own sign-in"
    case .antigravity: return "Antigravity, with your own sign-in"
    }
  }

  private var ownModels: some View {
    let chosen = NodChatPresentation.modelLabel(store.model, engine: store.engine)
    return ForEach(NodModelCatalog.models(for: store.engine)) { model in
      NodChoiceRow(title: model.displayName, isOn: model.displayName == chosen) {
        store.send(.modelChosen(model.id))
        onDone()
      }
    }
  }

  @ViewBuilder
  private func leftOut(_ engine: NodEngine) -> some View {
    let models = store.engineOffers.first { $0.engine == engine }?.leftOut ?? []
    ForEach(models, id: \.id) { model in
      Text("Not here: \(model.name). \(model.leftOut)")
        .font(.nod(size: 12.5))
        .foregroundStyle(NodStyle.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(EdgeInsets(top: 4, leading: NodMenuMetrics.textInset, bottom: 6, trailing: 9))
    }
  }

  @ViewBuilder
  private func group(_ offer: NodEngineOffer) -> some View {
    let isOpen = opened == offer.engine
    NodMenuRow(
      symbol: isOpen ? "chevron.down" : "chevron.right",
      title: Text(offer.title).font(NodMenuMetrics.choiceFont),
      hint: offer.statusWords
    ) { opened = isOpen ? nil : offer.engine }
    .accessibilityValue(isOpen ? "Open" : "Closed")
    if isOpen {
      if let help = offer.help {
        Text(help)
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(EdgeInsets(top: 4, leading: NodMenuMetrics.textInset, bottom: 6, trailing: 9))
      }
      switch offer.status {
      case .signedIn:
        ForEach(offer.models) { model in
          NodChoiceRow(title: model.displayName, isOn: false) { choose(offer.engine, model.id) }
        }
        leftOut(offer.engine)
      case .notSignedIn, .notInstalled:
        NodChoiceRow(title: "Set up \(offer.title)", isOn: false) { choose(offer.engine, nil) }
      case .unusable, .unknown: EmptyView()
      }
    }
  }

  private func choose(_ engine: NodEngine, _ model: String?) {
    store.send(.message(.engineChosen(engine, model: model)))
    onDone()
  }
}

/// Whose ChatGPT plan is in use, and where its usage is.
struct NodPlanRows: View {
  let store: StoreOf<NodChatFeature>
  let onDone: () -> Void

  @Environment(\.openURL) private var openURL

  var body: some View {
    NodMenuRow(
      symbol: "chart.bar", title: Text("Manage usage").font(NodMenuMetrics.choiceFont)
    ) {
      openURL(NodPlan.usagePage)
      onDone()
    }
    NodMenuRow(
      symbol: "person", title: Text("Change the account").font(NodMenuMetrics.choiceFont)
    ) {
      store.send(.settingsTapped)
      onDone()
    }
  }
}

struct NodPlanMenu: View {
  let store: StoreOf<NodChatFeature>
  var readAccount: @Sendable () async -> ChatGPTAccount? = {
    try? await ChatGPTClient.live.account()
  }
  let onDone: () -> Void

  @State private var account: ChatGPTAccount?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodMenuHeader(title: "Using ChatGPT plan")
      if let email = account?.email {
        Text(email)
          .font(.nod(size: 12.5))
          .foregroundStyle(NodStyle.secondary)
          .padding(.horizontal, 9)
          .padding(.bottom, 6)
      }
      NodPlanRows(store: store, onDone: onDone)
    }
    .padding(6)
    .frame(width: 280)
    .background(NodTokens.Palette.surfaceMenu)
    .task { account = await readAccount() }
  }
}

struct NodEffortMenu: View {
  let store: StoreOf<NodChatFeature>
  let onDone: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodMenuHeader(title: "How long it thinks")
      NodEffortRows(store: store, onDone: onDone)
    }
    .padding(6)
    .frame(width: 300)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

private struct NodEffortRows: View {
  let store: StoreOf<NodChatFeature>
  let onDone: () -> Void

  var body: some View {
    ForEach(store.state.efforts, id: \.self) { effort in
      NodChoiceRow(
        title: effort.title, detail: effort.detail,
        isOn: effort == store.transcript.options?.effort
      ) {
        store.send(.card(.effortChosen(effort)))
        onDone()
      }
    }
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
            .font(.nod(size: 13.5, weight: detail.isEmpty ? .regular : .semibold))
            .foregroundStyle(NodStyle.ink)
            .lineLimit(1)
          if !detail.isEmpty {
            Text(detail).font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary)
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

extension NodEffort {
  var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

  var detail: String {
    switch self {
    case .low: return "Quick answers"
    case .medium: return "Everyday work"
    case .high: return "Hard problems"
    }
  }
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
        .font(.nod(size: 14))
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
