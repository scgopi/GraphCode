import ComposableArchitecture
import Foundation
import GraphcodeKit

/// A queued message that is back in the box, and what was in the box before.
struct NodQueuedEdit: Equatable {
  var message: NodEvent.UserMessage
  var draft: String
  var attachments: [NodAttachment]
}

/// The cards that ask something, the queue, and the choices under the message box.
extension NodChatFeature {
  func cardAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    if let open = state.transcript.openCard, state.card.id != open.id {
      state.card = NodCardDraft(id: open.id)
    }
    switch action {
    case .key(let key):
      return cardKey(&state, key)
    case .optionChosen, .otherChanged, .answerSent, .leftToNod:
      return questionAction(&state, action)
    case .alwaysTapped, .ruleChosen, .ruleAccepted, .ruleCancelled, .reasonToggled,
      .commandToggled:
      return permissionAction(&state, action)
    case .alwaysKept, .alwaysUndoTapped, .alwaysTakenBack:
      return keptAction(&state, action)
    case .conflictDecided(let decision):
      guard case .conflict(let ask) = state.transcript.openCard else { return .none }
      return command(.resolveConflict(.init(askID: ask.askID, decision: decision)), state)
    case .changeMoved, .allAccepted, .lineChosen, .undoTapped:
      return reviewAction(&state, action)
    case .planEdited, .planChangesTapped, .planChangesChanged, .planChangesSent,
      .planChangesCancelled, .planRan, .planFailed:
      return planAction(&state, action)
    case .queuedSendNow, .queuedEdit, .queuedRemoved:
      return queueAction(&state, action)
    case .stopHelpersTapped:
      return command(.stopHelpers, state)
    case .checkGoalTapped:
      return command(.checkGoal, state)
    case .modeChosen(let mode):
      return setMode(state, mode)
    case .modeStepped:
      let modes = state.modes
      let index = modes.firstIndex(of: state.mode) ?? 0
      return setMode(state, modes[(index + 1) % modes.count])
    case .effortChosen(let effort):
      return command(.setEffort(.init(effort: effort)), state)
    case .signInServer(let id, let step):
      return command(.signInServer(.init(id: id, step: step)), state)
    }
  }

  private func setMode(_ state: State, _ mode: NodChatMode) -> Effect<Action> {
    guard mode != state.mode else { return .none }
    if mode == .plan { return command(.setMode(.init(mode: .plan)), state) }
    let policy = Effect<Action>.send(
      .delegate(.editPolicyChosen(mode == .auto ? .auto : .reviewHunks)))
    guard state.mode == .plan else { return policy }
    return .merge(policy, command(.setMode(.init(mode: .work)), state))
  }

  // MARK: Keys

  private func cardKey(_ state: inout State, _ key: NodCardKey) -> Effect<Action> {
    guard state.takes(key), let open = state.transcript.openCard else { return .none }
    if let last = state.answerKey, last.key == key, last.card != open.id,
      now.timeIntervalSince(last.at) < NodAnswerKey.rest
    {
      state.answerKey?.at = now
      return .none
    }
    switch open {
    case .permission(let ask):
      if let rule = state.card.rule {
        let count = NodAlwaysRule.rules(for: ask).count
        if key == .escape { return .send(.card(.ruleCancelled)) }
        if count == 0 { return .none }
        let step = key == .up ? count - 1 : 1
        state.card.rule = key.number.map { $0 - 1 } ?? (rule + step) % count
        return .none
      }
      guard state.card.answered == nil else { return .none }
      if key.number != 2 || NodAlwaysRule.rules(for: ask).count < 2 {
        state.answerKey = NodAnswerKey(key: key, card: open.id, at: now)
      }
      if key.number == 2 { return .send(.card(.alwaysTapped)) }
      state.card.answered = ask.askID
      switch key.number {
      case 1: return .send(.permissionDecided(askID: ask.askID, .allowOnce))
      default: return .send(.permissionDecided(askID: ask.askID, .deny))
      }
    case .conflict(let ask):
      guard state.card.answered == nil else { return .none }
      state.card.answered = ask.askID
      let decisions: [NodConflictDecision] = [.wait, .change, .cancel]
      return .send(.card(.conflictDecided(decisions[(key.number ?? 3) - 1])))
    case .question(let asked):
      return questionKey(&state, key, asked.questions[state.card.question])
    case .review(let hunks):
      let hunk = hunks[min(state.card.change, hunks.count - 1)].staged.hunkID
      if key == .character("c") { return .send(.hunkCommentStarted(hunkID: hunk)) }
      guard state.card.answered != hunk else { return .none }
      state.card.answered = hunk
      let decision: NodHunkDecision = key == .character("y") ? .accept : .reject
      return .send(.hunkDecided(hunkID: hunk, decision))
    case .plan(let plan):
      guard state.card.answered == nil else { return .none }
      state.card.answered = plan.planID
      return .send(.runPlanTapped(planID: plan.planID, mode: .here))
    }
  }

  private func questionKey(_ state: inout State, _ key: NodCardKey, _ question: NodQuestion)
    -> Effect<Action>
  {
    if key == .enter { return .send(.card(.answerSent)) }
    if let letter = key.letter { return .send(.card(.optionChosen(letter))) }
    let count = question.options.count
    guard count > 0, !question.multiple else { return .none }
    let here = state.card.picks.min()
    let next = here.map { ($0 + (key == .up ? count - 1 : 1)) % count } ?? 0
    state.card.picks = [next]
    return .none
  }

  // MARK: Questions

  private func questionAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    guard case .question(let asked) = state.transcript.openCard,
      asked.questions.indices.contains(state.card.question)
    else { return .none }
    let question = asked.questions[state.card.question]
    let own = question.options.count
    switch action {
    case .optionChosen(let index):
      if !question.multiple {
        state.card.picks = [index]
      } else if state.card.picks.remove(index) == nil {
        state.card.picks.insert(index)
      }
      if index == own, state.card.picks.contains(own) { state.card.fieldRequests += 1 }
      return .none
    case .otherChanged(let text):
      guard text != state.card.other else { return .none }
      state.card.other = text
      if question.multiple { state.card.picks.insert(own) } else { state.card.picks = [own] }
      return .none
    case .answerSent:
      guard let answer = state.card.answer(to: question) else { return .none }
      return goOn(&state, asked, state.card.answers + [answer])
    default:
      return goOn(&state, asked, state.card.answers)
    }
  }

  /// To the next question, or to Nod after the last one.
  private func goOn(
    _ state: inout State, _ asked: NodEvent.QuestionAsked, _ answers: [NodQuestionAnswer]
  ) -> Effect<Action> {
    let next = state.card.question + 1
    if next < asked.questions.count {
      state.card = NodCardDraft(id: state.card.id, question: next, answers: answers)
      return .none
    }
    return command(.answerQuestion(.init(askID: asked.askID, answers: answers)), state)
  }

  // MARK: Permissions

  private func permissionAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    guard case .permission(let ask) = state.transcript.openCard else { return .none }
    switch action {
    case .alwaysTapped:
      let rules = NodAlwaysRule.rules(for: ask)
      if rules.count > 1 {
        state.card.rule = 0
        return .none
      }
      return always(&state, ask, rules.first)
    case .ruleChosen(let index): state.card.rule = index
    case .ruleCancelled: state.card.rule = nil
    case .reasonToggled: state.card.showsReason.toggle()
    case .commandToggled: state.card.showsCommand.toggle()
    default:
      let rules = NodAlwaysRule.rules(for: ask)
      guard let index = state.card.rule, rules.indices.contains(index) else { return .none }
      return always(&state, ask, rules[index])
    }
    return .none
  }

  /// Said once, however often it is pressed before the log has the answer.
  private func always(
    _ state: inout State, _ ask: NodEvent.PermissionAsked, _ rule: NodAlwaysRule?
  ) -> Effect<Action> {
    guard state.card.answered == nil else { return .none }
    state.card.answered = ask.askID
    state.rulesToKeep[ask.askID] = rule?.patterns ?? []
    return .send(.permissionDecided(askID: ask.askID, .alwaysAllow))
  }

  private func keptAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    switch action {
    case .alwaysKept(let key, let kept):
      state.keptAlways[key] = kept
      guard let card = state.transcript.permission(where: { $0.key == key }) else { return .none }
      let words = NodAlwaysWords.line(card, kept).spoken
      return .run { _ in await nodAnnouncer.say(.init(words: words, isUrgent: false)) }
    case .alwaysUndoTapped(let key):
      guard let card = state.transcript.permission(where: { $0.key == key }),
        state.canUndoAlways(card), let kept = state.keptAlways[key]
      else { return .none }
      state.keptAlways[key]?.undo = .running
      return takeBack(kept, card, state)
    case .alwaysTakenBack(let key, let undo):
      state.keptAlways[key]?.undo = undo
      if undo == .possible { state.sendError = "Nod did not answer, so it still allows this." }
    default: break
    }
    return .none
  }

  /// The list first, then the running Nod, which remembers the answer by itself. The log says
  /// when it has forgotten. A Nod that is not running is not started for this.
  private func takeBack(
    _ kept: NodKeptAlways, _ card: NodTranscript.PermissionCard, _ state: State
  ) -> Effect<Action> {
    let directory = state.stateDirectory
    return .run { send in
      var isGone = true
      for receipt in kept.receipts {
        let isOff = await nodSettings.takeBackPattern(receipt)
        isGone = isGone && isOff
      }
      guard isGone else { return await send(.card(.alwaysTakenBack(card.key, .stays))) }
      do {
        let command = NodCommand.ForgetPermission(kind: card.ask.kind, subject: card.ask.subject)
        try await nodClient.send(directory, .forgetPermission(command))
      } catch {
        await send(.card(.alwaysTakenBack(card.key, kept.rule == nil ? .possible : .offList)))
      }
    }
  }

  // MARK: Edits

  private func reviewAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    if case .undoTapped(let ids) = action {
      // From the last to the first, so each one still finds the lines it wrote.
      return .concatenate(
        ids.reversed().map { command(.resolveHunk(.init(hunkID: $0, decision: .reject)), state) })
    }
    guard case .review(let hunks) = state.transcript.openCard else { return .none }
    switch action {
    case .changeMoved(let step):
      state.card.change = (state.card.change + step + hunks.count) % hunks.count
      state.commentingHunkID = nil
      state.card.line = nil
      return .none
    case .lineChosen(let hunkID, let line):
      state.commentingHunkID = hunkID
      state.card.line = line
      return .none
    default:
      return .merge(
        hunks.map {
          command(.resolveHunk(.init(hunkID: $0.staged.hunkID, decision: .accept)), state)
        })
    }
  }

  // MARK: Plans

  private func planAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    switch action {
    case .planEdited(let plan):
      state.planEdits[plan.planID] = plan
    case .planChangesTapped:
      state.card.changes = ""
    case .planChangesChanged(let text):
      state.card.changes = text
    case .planChangesCancelled:
      state.card.changes = nil
    case .planChangesSent:
      let text = (state.card.changes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return .none }
      state.card.changes = nil
      state.expectMessage()
      return command(.send(.init(text: text, delivery: .queue)), state)
    case .planRan(let planID, let nodeID, let loops):
      state.startingPlans.remove(planID)
      // An older runtime has no record for it, and would answer with an error.
      guard state.transcript.options != nil, let plan = state.editablePlan(planID) else {
        return .none
      }
      return command(
        .runPlan(
          .init(planID: planID, steps: plan.steps, mode: .composite, loops: loops, nodeID: nodeID)),
        state)
    case .planFailed(let planID):
      state.startingPlans.remove(planID)
    default:
      break
    }
    return .none
  }

  // MARK: The queue

  private func queueAction(_ state: inout State, _ action: NodCardAction) -> Effect<Action> {
    switch action {
    case .queuedSendNow(let id):
      return command(.sendQueuedNow(.init(id: id)), state)
    case .queuedRemoved(let id):
      if state.editingQueued?.message.id == id { state.endQueuedEdit() }
      return command(.removeQueued(.init(id: id)), state)
    case .queuedEdit(let id):
      guard state.editingQueued?.message.id != id,
        let message = state.transcript.queued.first(where: { $0.id == id })
      else { return .none }
      let earlier = releaseQueued(&state)
      state.editingQueued = NodQueuedEdit(
        message: message, draft: state.draft, attachments: state.attachments)
      state.draft = message.text
      state.attachments = message.attachments
      return .concatenate(earlier, command(.holdQueued(.init(id: id)), state))
    default:
      return .none
    }
  }

  /// Puts a message back in its place as it was.
  func releaseQueued(_ state: inout State) -> Effect<Action> {
    guard let edit = state.editingQueued else { return .none }
    state.endQueuedEdit()
    return command(
      .editQueued(
        .init(
          id: edit.message.id, text: edit.message.text, attachments: edit.message.attachments)),
      state)
  }

  func submitQueuedEdit(_ state: inout State) -> Effect<Action> {
    guard let edit = state.editingQueued else { return .none }
    let text = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let attachments = state.attachments
    state.endQueuedEdit()
    let id = edit.message.id
    if text.isEmpty, attachments.isEmpty { return command(.removeQueued(.init(id: id)), state) }
    return command(.editQueued(.init(id: id, text: text, attachments: attachments)), state)
  }
}

extension NodChatFeature.State {
  mutating func endQueuedEdit() {
    guard let edit = editingQueued else { return }
    draft = edit.draft
    attachments = edit.attachments
    editingQueued = nil
  }

  /// The message left the queue while it was being changed, as a stop empties it. Its words
  /// stay in the box as a message like any other.
  mutating func followQueue() {
    guard let edit = editingQueued, !transcript.queued.contains(where: { $0.id == edit.message.id })
    else { return }
    if !edit.draft.isEmpty { draft = edit.draft + "\n\n" + draft }
    attachments = edit.attachments + attachments.filter { !edit.attachments.contains($0) }
    editingQueued = nil
  }
}
