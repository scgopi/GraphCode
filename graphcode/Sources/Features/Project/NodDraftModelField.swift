import GraphcodeKit
import SwiftUI

/// The new-loop form's model: the same menu as in a chat, for this loop alone.
struct NodDraftModelField: View {
  @Binding var pick: NodPick?
  let start: NodStart
  let settings: NodSettings
  let loopType: LoopType
  /// A host runs GitHub Copilot only.
  var isOnHost = false

  @Environment(\.openURL) private var openURL
  @State private var panel = NodPickerPanel()
  @State private var offers: [NodEngineOffer] = []
  @State private var favorites: [NodModelChoice] = []
  @State private var refresh = 0

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 8) {
        NodProviderLogo(engine: start.engine, size: 16)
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
    .buttonStyle(.plain)
    .background(NodPickerAnchor(panel: panel))
    .accessibilityLabel("Model: \(words), from \(start.engine.title)")
    .task(id: refresh) {
      guard refresh > 0 else { return }
      for await found in NodEngineOffers.all() { offers = Self.offered(found, isOnHost: isOnHost) }
    }
    .onChange(of: panel.isOpen ? facts : nil) { _, facts in
      if let facts { panel.model?.update(facts) }
    }
    .onDisappear { panel.close(byKey: false) }
  }

  static func offered(_ offers: [NodEngineOffer], isOnHost: Bool) -> [NodEngineOffer] {
    isOnHost ? offers.filter { $0.engine == .copilotSDK } : offers
  }

  private var words: String {
    [start.model.displayName, start.model.level(for: start.level)?.title].compactMap(\.self)
      .joined(separator: ", ")
  }

  private var facts: NodPickerFacts {
    var facts = NodPickerFacts(
      offers: offers, engine: start.engine, model: start.model.id,
      modelName: start.model.displayName, picked: start.level)
    facts.favorites = favorites
    facts.defaults = settings
    facts.loopType = loopType
    facts.isForm = true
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
      pick: { pick = NodPick(engine: $0.engine, model: $0.model, level: start.level) },
      pickLevel: { pick = NodPick(engine: $0.engine, model: $0.model, level: $1) },
      setFavorites: {
        favorites = $0
        NodFavorites.save($0)
      },
      useForNewLoops: {
        SettingsModel.shared.settings.nod.setDefault(
          $0.model, level: $1, on: $0.engine, for: loopType)
      },
      signIn: { _ in showSettings() },
      changeAccount: { _ in showSettings() },
      openPage: { openURL($0) },
      checkAgain: { refresh += 1 },
      lookForUpdate: { GraphcodeApp.store.send(.checkForUpdatesTapped) },
      close: { panel.close() })
  }

  private func showSettings() { SettingsModel.shared.requestedPane = .agent(.nod) }
}
