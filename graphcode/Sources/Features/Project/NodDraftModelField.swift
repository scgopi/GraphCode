import GraphcodeKit
import SwiftUI

/// The new-loop form's model: the same menu as in a chat, for this loop alone.
struct NodDraftModelField: View {
  @Binding var pick: NodPick?
  let start: NodStart
  let settings: NodSettings
  let loopType: LoopType
  var isOnHost = false
  /// Only the words, for under a message box.
  var isQuiet = false

  @Environment(\.openURL) private var openURL
  @State private var panel = NodPickerPanel()
  @State private var offers: [NodEngineOffer] = []
  @State private var favorites: [NodModelChoice] = []
  @State private var refresh = 0

  var body: some View {
    Button(action: toggle) { label }
      .buttonStyle(.plain)
      .background(NodPickerAnchor(panel: panel))
      .accessibilityLabel("Model: \(words), from \(start.engine.title)")
      .task(id: refresh) {
        guard refresh > 0, !isOnHost else { return }
        for await found in NodEngineOffers.all() { offers = found }
      }
      .onChange(of: panel.isOpen ? facts : nil) { _, facts in
        if let facts { panel.model?.update(facts) }
      }
      .onDisappear { panel.close(byKey: false) }
  }

  @ViewBuilder private var label: some View {
    if isQuiet {
      Text(words).font(.nod(size: 12.5)).foregroundStyle(NodStyle.secondary).lineLimit(1)
        .frame(minHeight: 28).contentShape(Rectangle())
    } else {
      HStack(spacing: 8) {
        Text(words).lineLimit(1)
        Text(start.engine.title).foregroundStyle(NodStyle.secondary).lineLimit(1).layoutPriority(-1)
        Spacer(minLength: 4)
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
          .foregroundStyle(NodStyle.secondary)
          .rotationEffect(.degrees(panel.isOpen ? 180 : 0))
      }
      .font(.system(size: 13))
      .modifier(DraftFieldBox(minHeight: 28))
      .contentShape(Rectangle())
    }
  }

  private var words: String {
    let context = start.model.context(for: start.context, on: start.engine)
    return [
      start.model.displayName, start.model.level(for: start.level)?.title,
      context == start.model.usualContext(on: start.engine) ? nil : context?.title,
    ].compactMap(\.self).joined(separator: ", ")
  }

  var facts: NodPickerFacts {
    let offers = isOnHost ? [.onHost] : offers
    var facts = NodPickerFacts(
      offers: offers, engine: start.engine, model: start.model.id,
      modelName: start.model.displayName, picked: start.level)
    facts.pickedContext = start.context
    facts.favorites = favorites
    facts.defaults = settings
    facts.loopType = loopType
    facts.isForm = true
    facts.isOnHost = isOnHost
    for offer in offers {
      if let window = offer.plan.first(where: { $0.isUsedUp == true }) {
        facts.usedUp[offer.engine] = .some(window.resetsAt)
      }
    }
    return facts
  }

  private func toggle() {
    if panel.isOpen { return panel.close() }
    if panel.isClosingClick(NSApp.currentEvent) { return }
    favorites = NodFavorites.load()
    refresh += 1
    panel.open(
      NodPickerModel(facts: facts, actions: actions), side: .below, isNarrow: false,
      onClose: { _ in }
    )
  }

  private var actions: NodPickerActions {
    NodPickerActions(
      pick: { choose($0, start.level) },
      pickLevel: { choose($0, $1) },
      pickContext: {
        pick = NodPick(engine: $0.engine, model: $0.model, level: start.level, context: $1)
      },
      setFavorites: {
        favorites = $0
        NodFavorites.save($0)
      },
      useForNewLoops: {
        SettingsModel.shared.settings.nod.setDefault(
          $0.model, level: $1, context: $2, on: $0.engine, for: loopType)
      },
      signIn: { _ in showSettings() },
      changeAccount: { _ in showSettings() },
      openPage: { openURL($0) },
      checkAgain: { refresh += 1 },
      lookForUpdate: { GraphcodeApp.store.send(.checkForUpdatesTapped) },
      close: { panel.close() })
  }

  private func choose(_ choice: NodModelChoice, _ level: NodEffort?) {
    let model =
      offers.first { $0.engine == choice.engine }?.models.first { $0.id == choice.model }
      ?? NodModelCatalog.model(id: choice.model, engine: choice.engine)
    pick = Self.pick(choice, level, model: model, from: start)
  }

  static func pick(
    _ choice: NodModelChoice, _ level: NodEffort?, model: NodModel?, from start: NodStart
  ) -> NodPick {
    var context = choice.engine == start.engine ? start.context : nil
    if choice.model != start.model.id { context = model?.comesAlong(context) }
    return NodPick(engine: choice.engine, model: choice.model, level: level, context: context)
  }

  private func showSettings() { SettingsModel.shared.requestedPane = .agent(.nod) }
}
