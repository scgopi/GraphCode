import ComposableArchitecture
import Foundation
import GraphcodeKit

enum NodModelMenuAction: Equatable {
  case opened
  case offersRead([NodEngineOffer])
  case picked(NodModelChoice)
  case levelPicked(NodModelChoice, NodEffort)
  case favoritesChanged([NodModelChoice])
  case useForNewLoops(NodModelChoice, NodEffort?)
  case defaultsRead(NodSettings)
  case lookForUpdate
  case closed
}

private enum OffersID { case offers }

extension NodChatFeature {
  func modelMenuAction(_ state: inout State, _ action: NodModelMenuAction) -> Effect<Action> {
    switch action {
    case .opened:
      state.defaults = nodSettings.current()
      state.favorites = nodSettings.favorites()
      guard state.hosted == nil else { return .none }
      return .run { send in
        for await offers in nodSettings.engineOffers() {
          await send(.modelMenu(.offersRead(offers)))
        }
      }
      .cancellable(id: OffersID.offers, cancelInFlight: true)

    case .offersRead(let offers):
      guard state.hosted == nil else { return .none }
      state.engineOffers = offers
      return .none

    case .picked(let choice):
      guard choice.engine != state.engine else {
        state.pendingPick = nil
        return choice == state.ownChoice
          ? .none : command(.setModel(.init(model: choice.model)), state)
      }
      guard state.canChangeEngine else { return .none }
      state.pendingPick = NodPick(
        engine: choice.engine, model: choice.model, level: state.wantedLevel)
      return .none

    case .levelPicked(let choice, let level):
      guard choice.engine != state.engine else {
        state.pendingPick = nil
        let effort = command(.setEffort(.init(effort: level)), state)
        guard choice != state.ownChoice else { return effort }
        return .concatenate(command(.setModel(.init(model: choice.model)), state), effort)
      }
      guard state.canChangeEngine else { return .none }
      state.pendingPick = NodPick(engine: choice.engine, model: choice.model, level: level)
      return .none

    case .favoritesChanged(let favorites):
      state.favorites = favorites
      return .run { _ in await nodSettings.setFavorites(favorites) }

    case .useForNewLoops(let choice, let level):
      guard state.hosted == nil else { return .none }
      return .run { [loopType = state.loopType] send in
        await nodSettings.setDefault(choice.engine, choice.model, level, loopType)
        await send(.modelMenu(.defaultsRead(nodSettings.current())))
      }

    case .defaultsRead(let settings):
      state.defaults = settings
      return .none

    case .lookForUpdate:
      return .run { _ in await nodSettings.lookForUpdate() }

    case .closed:
      return .merge(.cancel(id: OffersID.offers), applyPendingPick(&state))
    }
  }

  /// Another provider starts the runtime again, so it waits until the level is picked too.
  private func applyPendingPick(_ state: inout State) -> Effect<Action> {
    guard let pick = state.pendingPick else { return .none }
    state.pendingPick = nil
    guard state.canChangeEngine else {
      state.sendError =
        "Nod began to work, so it stays with \(state.engine.title). Change it when Nod stops."
      return .none
    }
    return .send(.message(.engineChosen(pick.engine, model: pick.model, level: pick.level)))
  }
}

extension NodChatFeature.State {
  /// Another provider takes over between turns, and only in the chat that is the loop's own.
  var canChangeEngine: Bool { !transcript.isRunning && side == nil && hosted == nil }

  /// What the running chat uses, under the catalogue's name for it.
  var ownChoice: NodModelChoice {
    // Copilot has a name of its own for its pick.
    if engine == .copilotSDK, transcript.options?.pickedModel != nil, model == "default" {
      return NodModelChoice(engine: engine, model: "auto")
    }
    let shown = NodChatPresentation.modelLabel(model, engine: engine)
    let model =
      NodModelCatalog.models(for: engine).first { $0.id == self.model }
      ?? NodModelCatalog.models(for: engine).first { $0.displayName == shown }
    return NodModelChoice(engine: engine, model: model?.id ?? self.model ?? "")
  }

  /// A pick that waits for the menu to close counts as in use.
  var shownChoice: NodModelChoice {
    pendingPick.map { NodModelChoice(engine: $0.engine, model: $0.model ?? "") } ?? ownChoice
  }

  /// The button's name: what really answers, where Nod says so.
  var shownModel: NodChatPresentation.Model {
    if let pendingPick {
      return pendingPick.model == "default"
        ? .init(name: "Auto") : .init(name: shownModelName)
    }
    guard let options = transcript.options, let picked = options.pickedModel else {
      return .init(name: shownModelName)
    }
    let isAnswered = chosenModel == nil || chosenModel == picked
    return NodChatPresentation.model(
      picked: model, answering: isAnswered ? options.answeringModel : nil, engine: engine)
  }

  /// The pick's name, as the menu has it.
  var shownModelName: String {
    pendingModel?.displayName
      ?? NodChatPresentation.modelLabel(pendingPick?.model ?? model, engine: shownChoice.engine)
  }

  /// A level a person picked, which goes along to the next model.
  var wantedLevel: NodEffort? { pendingPick?.level ?? pickedLevel }

  var shownLevel: NodEffort? {
    guard let pendingPick else { return efforts.isEmpty ? nil : level }
    return pendingModel?.level(for: pendingPick.level)
  }

  private var pendingModel: NodModel? {
    guard let pendingPick, let id = pendingPick.model else { return nil }
    return engineOffers.first { $0.engine == pendingPick.engine }?.models.first { $0.id == id }
      ?? NodModelCatalog.model(id: id, engine: pendingPick.engine)
  }

  /// Providers whose plan has nothing left, with the time when it goes on.
  func usedUp(now: Date = Date()) -> [NodEngine: Date?] {
    var found: [NodEngine: Date?] = [:]
    for offer in engineOffers {
      if let window = offer.plan.first(where: { $0.isUsedUp == true }),
        window.resetsAt.map({ $0 > now }) ?? true
      {
        found[offer.engine] = .some(window.resetsAt)
      }
    }
    if let failure = transcript.failure, failure.usedUp == true,
      failure.until.map({ $0 > now }) ?? true
    {
      found[engine] = .some(failure.until)
    }
    return found
  }

  /// Some providers tell what is left of the plan only in a chat that runs on them.
  private var offersWithPlan: [NodEngineOffer] {
    guard let left = transcript.usage?.planLeft else { return engineOffers }
    return engineOffers.map { offer in
      guard offer.engine == engine, offer.plan.isEmpty else { return offer }
      var offer = offer
      offer.plan = left.map {
        NodPlanLeft(window: $0.window, left: $0.left, resetsAt: $0.resetsAt)
      }
      return offer
    }
  }

  var pickerFacts: NodPickerFacts {
    var facts = NodPickerFacts(
      offers: hosted == nil ? offersWithPlan : [.onHost],
      engine: shownChoice.engine, model: shownChoice.model,
      modelName: shownModelName, picked: wantedLevel)
    if pendingPick == nil {
      facts.level = shownLevel
      facts.levels = transcript.options == nil || shownLevel == nil ? nil : efforts
      facts.used = NodChatPresentation.costLabel(for: transcript).map {
        $0.hasSuffix("premium") ? "\($0) requests" : $0
      }
    }
    facts.shownName = shownModel.name
    facts.favorites = favorites
    facts.defaults = defaults ?? NodSettings()
    facts.loopType = loopType
    facts.isSideChat = side != nil
    facts.isOnHost = hosted != nil
    facts.isWorking = transcript.isRunning
    facts.hasTurns = transcript.hasTurns
    facts.usedUp = usedUp()
    return facts
  }
}
