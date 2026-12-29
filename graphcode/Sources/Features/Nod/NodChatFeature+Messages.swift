import ComposableArchitecture
import Foundation
import GraphcodeKit

/// A sent message that is open to be changed and sent again.
struct NodMessageEdit: Equatable {
  var turn: Int
  var text: String
  var attachments: [NodAttachment]
  var isSending = false

  var canSend: Bool {
    !isSending && !(text.allSatisfy(\.isWhitespace) && attachments.isEmpty)
  }
}

enum NodMessageAction: Equatable {
  case editTapped(turn: Int)
  case editChanged(String)
  case editSent
  case editCancelled
  case versionStepped(turn: Int, by: Int)
  case undoEditsTapped(turn: Int)
  case stopCommandTapped(callID: String)
  case startFreshTapped
  /// This chat goes on with the other service. The others keep theirs.
  case engineChosen(NodEngine, model: String? = nil)
  case engineChecked(NodEngine, isSignedIn: Bool)
  /// The model menu opened.
  case enginesWanted
  case enginesRead([NodEngineOffer])
  case useForNewChatsTapped
  case defaultsRead(NodSettings)
  case pullRequestsRead([String: String])
}

private enum EngineOffersID { case offers }

extension NodChatFeature {
  func messageAction(_ state: inout State, _ action: NodMessageAction) -> Effect<Action> {
    switch action {
    case .editTapped(let number):
      guard state.canEdit(number),
        let turn = state.transcript.turns.last(where: { $0.number == number }),
        let prompt = turn.prompt
      else { return .none }
      state.editingMessage = NodMessageEdit(
        turn: number, text: prompt.text, attachments: prompt.attachments)

    case .editChanged(let text):
      state.editingMessage?.text = text

    case .editSent:
      guard let edit = state.editingMessage, edit.canSend else { return .none }
      guard state.canEdit(edit.turn) else {
        state.sendError = "Nod is busy. Send this again when it is done."
        return .none
      }
      state.editingMessage?.isSending = true
      state.expectMessage()
      return command(
        .editMessage(
          .init(
            turn: edit.turn, text: edit.text.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: edit.attachments)), state)

    case .editCancelled:
      if state.editingMessage?.isSending == false { state.editingMessage = nil }

    case .versionStepped(let turn, let step):
      let chain = state.transcript.versions(of: turn)
      guard let here = chain.firstIndex(of: turn), chain.indices.contains(here + step) else {
        return .none
      }
      let isNewest = here + step == chain.count - 1
      state.shownVersions[chain[0]] = isNewest ? nil : chain[here + step]
      state.editingMessage = nil

    case .undoEditsTapped(let turn):
      return command(.undoEdits(.init(turn: turn)), state)

    case .stopCommandTapped(let callID):
      return command(.stopCommand(.init(callID: callID)), state)

    case .startFreshTapped:
      state.dismissedFailure = state.transcript.failure
      state.isContextNoticeDismissed = true
      return command(.startFresh, state)

    case .engineChosen, .engineChecked, .enginesWanted, .enginesRead, .useForNewChatsTapped,
      .defaultsRead:
      guard state.hosted == nil else { return .none }
      return engineAction(&state, action)

    case .pullRequestsRead(let states):
      state.pullRequests.merge(states) { $1 }
    }
    return .none
  }

  private func engineAction(_ state: inout State, _ action: NodMessageAction) -> Effect<Action> {
    switch action {
    case .enginesWanted:
      state.defaults = nodSettings.current()
      return .run { send in
        for await offers in nodSettings.engineOffers() {
          await send(.message(.enginesRead(offers)))
        }
      }
      .cancellable(id: EngineOffersID.offers, cancelInFlight: true)
    case .enginesRead(let offers):
      state.engineOffers = offers
      return .none
    case .useForNewChatsTapped:
      guard let choice = state.newChatChoice else { return .none }
      return .run { [loopType = state.loopType] send in
        await nodSettings.setDefault(choice.engine, choice.model.id, loopType)
        await send(.message(.defaultsRead(nodSettings.current())))
      }
    case .defaultsRead(let settings):
      state.defaults = settings
      return .none
    case .engineChosen(let engine, let model):
      guard state.allows(engine) else { return .none }
      state.signInModel = model
      return .run { send in
        let isSignedIn = await nodSettings.isSignedIn(engine)
        await send(.message(.engineChecked(engine, isSignedIn: isSignedIn)))
      }
    case .engineChecked(let engine, let isSignedIn):
      state.signInEngine = engine
      guard isSignedIn else {
        state.isSigningIn = true
        return .none
      }
      return .send(.signedIn)
    default:
      return .none
    }
  }

  /// The chat was signed in, to the service it had or to another one.
  func signedIn(_ state: inout State) -> Effect<Action> {
    state.isSignedIn = true
    state.isSigningIn = false
    state.dismissedFailure = state.transcript.failure
    guard let engine = state.signInEngine, engine != state.engine else {
      state.signInEngine = nil
      return .send(.delegate(.restartNeeded))
    }
    state.signInEngine = nil
    state.defaultEngine = engine
    let model = state.signInModel
    state.signInModel = nil
    state.defaultModel = model
    state.chosenModel = nil
    let directory = state.stateDirectory
    return .run { send in
      try await nodSettings.chooseEngine(engine, model, directory)
      await nodSettings.rememberPick(engine, model)
      await send(.delegate(.restartNeeded))
    } catch: { error, send in
      await send(.startFailed(error.localizedDescription))
    }
  }

  func modelPicked(_ command: NodCommand, _ state: inout State) -> Effect<Action> {
    guard case .setModel(let picked) = command else { return .none }
    state.chosenModel = picked.model
    // Another machine's loops start on what this Mac sends it, not on a pick.
    guard state.side == nil, state.hosted == nil else { return .none }
    return .run { [engine = state.engine] _ in
      await nodSettings.rememberPick(engine, picked.model)
    }
  }

  func planCommand(_ state: inout State, _ words: String) -> Effect<Action> {
    guard state.offers("setMode") else {
      state.sendError = "Planning starts once Nod is running. Try again in a moment."
      return .none
    }
    let plan = command(.setMode(.init(mode: .plan)), state)
    state.draft = ""
    guard !words.isEmpty else { return plan }
    let whole = (state.quotes.map(\.markdown) + [words]).joined(separator: "\n\n")
    let send = NodCommand.Send(text: whole, delivery: .queue, attachments: state.attachments)
    state.attachments = []
    state.quotes = []
    state.shownVersions = [:]
    state.expectMessage()
    return .concatenate(plan, command(.send(send), state))
  }

  /// Which of the pull requests that answers name are open, merged or closed. Asked of `gh`
  /// alone, after an answer, never of the page itself.
  func readPullRequests(_ state: State) -> Effect<Action> {
    guard state.hosted == nil else { return .none }
    let settled: Set<String> = ["Merged", "Closed"]
    let wanted = NodPullRequests.named(in: state.transcript)
      .filter { !settled.contains(state.pullRequests[$0] ?? "") }
    guard !wanted.isEmpty else { return .none }
    return .run { send in
      let found = await nodPullRequests.read(wanted)
      if !found.isEmpty { await send(.message(.pullRequestsRead(found))) }
    }
  }
}

extension NodChatFeature.State {
  var menu: NodComposerMenu? {
    guard let trigger else { return nil }
    var menu = NodComposerMenu.make(
      trigger, candidates: mentionCandidates, files: files, recentFiles: recentFiles)
    menu?.index = menuIndex
    return menu
  }

  /// The files Nod changed last, offered before anything is typed after `@`.
  private var recentFiles: [String] {
    var found: [String] = []
    for turn in transcript.turns.reversed() {
      for case .hunk(let card) in turn.items.reversed()
      where !found.contains(card.staged.file) {
        found.append(card.staged.file)
        if found.count == 4 { return found }
      }
    }
    return found
  }

  /// Another engine takes over between turns, and only in the chat that is the loop's own.
  var canChangeEngine: Bool {
    transcript.session != nil && !transcript.isRunning && side == nil && hosted == nil
  }

  /// What "Use for new chats" would make the default. Not in a side chat, and only for a
  /// provider that is on and signed in.
  var newChatChoice: NodStart? {
    guard side == nil, hosted == nil, let defaults,
      engineOffers.contains(where: { $0.engine == engine && $0.status == .signedIn }),
      let shown = NodModelCatalog.models(for: engine).first(where: {
        $0.displayName == NodChatPresentation.modelLabel(model, engine: engine)
      }),
      !defaults.isDefault(shown.id, on: engine, for: loopType)
    else { return nil }
    return NodStart(engine: engine, model: shown, reason: .chosen)
  }

  /// The model shown is the one a person made the default for this type.
  var isOnDefaultModel: Bool {
    guard side == nil, let defaults, defaults.engine == engine,
      let stored = defaults.model(for: loopType)
    else { return false }
    return NodModelCatalog.model(id: stored, engine: engine)?.displayName
      == NodChatPresentation.modelLabel(model, engine: engine)
  }

  /// An engine that needs a person present is only for a Main chat.
  func allows(_ engine: NodEngine) -> Bool { loopType == .sketch || !engine.isOnlyForChats }

  var otherEngines: [NodEngineOffer] {
    engineOffers.filter { $0.engine != engine && allows($0.engine) }
  }

  /// Only a message the engine can go back to, while nothing else is under way.
  func canEdit(_ number: Int) -> Bool {
    guard offers("editMessage"), !transcript.isRunning, transcript.queued.isEmpty, !isSending,
      let turn = transcript.turns.last(where: { $0.number == number })
    else { return false }
    return turn.ended?.mark != nil && !turn.isCompacted && turn.prompt != nil
      && turn.prompt?.fromNodeID == nil && (turn.origin == .user || turn.origin == .queue)
  }

  /// The box closes once the message is in the log again.
  mutating func followEdit() {
    guard let edit = editingMessage else { return }
    if edit.isSending ? !isSending : !transcript.turns.contains(where: { $0.number == edit.turn }) {
      editingMessage = nil
      shownVersions = [:]
    }
  }

  /// The chat as it is shown, which can be an older version of it.
  var shownTranscript: NodTranscript { transcript.showing(shownVersions) }
}
