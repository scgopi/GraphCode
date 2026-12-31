import ComposableArchitecture
import Foundation
import GraphcodeKit

extension NodChatFeature {
  func submit(_ state: inout State, delivery: NodDelivery) -> Effect<Action> {
    state.isMenuDismissed = false
    if state.editingQueued != nil { return submitQueuedEdit(&state) }
    let text = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !state.attachments.isEmpty || !state.quotes.isEmpty else {
      return .none
    }

    if text.hasPrefix("/") {
      let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
      let name = parts.first.map(String.init) ?? ""
      let argument = parts.count > 1 ? String(parts[1]) : ""
      switch name {
      case "plan":
        return planCommand(&state, argument)
      case "compact":
        state.draft = ""
        return command(.compact, state)
      case "goal":
        state.draft = ""
        return .send(.delegate(.editGoal))
      case "fork":
        guard let messageID = state.transcript.lastAssistantMessageID else { return .none }
        state.draft = ""
        return .send(.forkMenuToggled(messageID: messageID))
      case "side":
        state.draft = ""
        return .send(.delegate(.sideChat(question: argument)))
      case "handoff", "ask", "promote":
        state.draft = ""
        return .send(.delegate(.graphCommand(name: name, argument: argument)))
      default:
        break
      }
    }

    let whole = (state.quotes.map(\.markdown) + [text]).filter { !$0.isEmpty }
      .joined(separator: "\n\n")
    state.quotes = []
    // A command has to stand at the beginning of a turn.
    let send = NodCommand.Send(
      text: whole, delivery: NodSlashCommand.begins(whole) ? .queue : delivery,
      attachments: state.attachments)
    state.draft = ""
    state.attachments = []
    state.shownVersions = [:]
    let isOnEarlierNod = state.canRestartNow && !state.isLoopOver && state.hosted == nil
    state.expectMessage()
    guard isOnEarlierNod else { return command(.send(send), state) }
    state.restart.isUnderWay = true
    return sendOnInstalledNod(send, state)
  }

  /// An earlier Nod is refused the person's plan once the installed one has taken its place, so
  /// the chat is started again first and the message goes to the new process only.
  private func sendOnInstalledNod(_ message: NodCommand.Send, _ state: State) -> Effect<Action> {
    let directory = state.stateDirectory
    return .concatenate(
      .run { [clock] send in
        guard let earlier = await nodClient.processToRenew(directory) else { return }
        await send(.delegate(.newerNodWanted))
        for _ in 0..<Self.runtimeWaitAttempts {
          guard await nodClient.process(directory) == earlier else { return }
          try await clock.sleep(for: .seconds(1))
        }
      },
      command(.send(message), state))
  }

  /// The runtime keeps "Always" for the session only; the list of allowed commands is what
  /// makes it outlive the run. What is no command has no list to land in.
  func persistAlwaysAllow(_ command: NodCommand, _ state: inout State) -> Effect<Action> {
    guard case .resolvePermission(let resolved) = command, resolved.decision == .alwaysAllow,
      let card = state.transcript.permission(where: { $0.ask.askID == resolved.askID })
    else { return .none }
    let patterns = rulesToKeep(after: command, state)
    state.rulesToKeep.removeValue(forKey: resolved.askID)
    // A host keeps its own list, and has been sent these with the command. What it added is not
    // known here, so there is nothing to offer to undo.
    guard state.hosted == nil else { return .none }
    let rules = NodAlwaysRule.rules(for: card.ask)
    var kept = NodKeptAlways(rule: rules.first { $0.patterns == patterns })
    return .run { [project = state.projectPath] send in
      for pattern in patterns {
        if let receipt = await nodSettings.addAllowlistPattern(pattern, project) {
          kept.receipts.append(receipt)
        }
      }
      await send(.card(.alwaysKept(card.key, kept)))
    }
  }

  func commandFailed(_ command: NodCommand, _ error: NodControlError, _ state: inout State)
    -> Effect<Action>
  {
    state.isStartingRuntime = false
    state.restart.isUnderWay = false
    if case .rejected = error, Self.gatedCommands.contains(command.type) {
      state.unavailableCommands.insert(command.type)
      return .none
    }
    // The list of servers says how it is by now.
    if case .rejected = error, case .signInServer = command { return .none }
    if case .send(let unsent) = command {
      state.messagesExpected -= 1
      restore(unsent, in: &state)
    }
    if case .editMessage = command {
      state.messagesExpected -= 1
      state.editingMessage?.isSending = false
    }
    if case .holdQueued = command { state.endQueuedEdit() }
    if case .sendDraft(let draft) = command { state.sentDrafts[draft.draftID] = nil }
    if case .resolvePermission(let resolved) = command {
      state.rulesToKeep[resolved.askID] = nil
    }
    state.card.answered = nil
    state.sendError = error.localizedDescription
    return .none
  }

  func rulesToKeep(after command: NodCommand, _ state: State) -> [String] {
    guard case .resolvePermission(let resolved) = command, resolved.decision == .alwaysAllow,
      let ask = state.transcript.ask(id: resolved.askID)
    else { return [] }
    return state.rulesToKeep[resolved.askID]
      ?? (ask.kind == .shell ? NodAlwaysRule.rules(for: ask).first?.patterns ?? [] : [])
  }

  func followHost(_ state: State) -> Effect<Action> {
    guard let hosted = state.hosted else { return .none }
    return .run { send in
      for await news in nodHostClient.news(hosted) { await send(.hostNews(news)) }
    }
    .cancellable(id: CancelID.events, cancelInFlight: true)
  }

  /// `command` with the files it carries copied to the host, and named as they are there.
  func sendingFiles(
    of command: NodCommand, addedHere: Set<String>, to hosted: NodHostedLoop
  ) async throws -> NodCommand {
    var command = command
    var attachments = command.attachments
    guard attachments.contains(where: { addedHere.contains($0.reference) }) else { return command }
    for index in attachments.indices where addedHere.contains(attachments[index].reference) {
      attachments[index].reference = try await nodHostClient.put(
        hosted, URL(fileURLWithPath: attachments[index].reference))
    }
    command.attachments = attachments
    return command
  }

  func sendDraft(_ state: inout State, _ draftID: String, _ text: String) -> Effect<Action> {
    guard state.sentDrafts[draftID] == nil else { return .none }
    state.sentDrafts[draftID] = now
    return command(.sendDraft(.init(draftID: draftID, text: text)), state)
  }

  /// A message that never arrived goes back ahead of whatever was typed since.
  func restore(_ unsent: NodCommand.Send, in state: inout State) {
    state.draft = [unsent.text, state.draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
    state.attachments =
      unsent.attachments + state.attachments.filter { !unsent.attachments.contains($0) }
  }

  func readFiles(_ state: inout State) -> Effect<Action> {
    guard let directory = state.directory else { return .none }
    state.filesReadAt = now
    return .run { send in
      await send(
        .filesRead(NodFileIndex(directory: directory, paths: await nodFiles.list(directory))))
    }
  }

  func commentAction(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .hunkCommentStarted(let hunkID):
      state.commentingHunkID = hunkID
      state.hunkComment = ""
      return .none

    case .hunkCommentChanged(let text):
      state.hunkComment = text
      return .none

    case .hunkCommentSubmitted:
      var note = state.hunkComment.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let hunkID = state.commentingHunkID, !note.isEmpty else { return .none }
      if let line = state.card.line { note = "\(line.reference): \(note)" }
      state.commentingHunkID = nil
      state.hunkComment = ""
      state.card.line = nil
      return command(.resolveHunk(.init(hunkID: hunkID, decision: .comment, note: note)), state)

    case .hunkCommentCancelled:
      state.commentingHunkID = nil
      state.card.line = nil
      state.hunkComment = ""
      return .none

    default:
      return .none
    }
  }
}

extension NodCommand {
  /// A card that opens while the message is on its way was not answered by it.
  func sent(seeing openCards: [String]) -> NodCommand {
    switch self {
    case .send(var message):
      message.openCards = openCards
      return .send(message)
    case .sendQueuedNow(var queued):
      queued.openCards = openCards
      return .sendQueuedNow(queued)
    default: return self
    }
  }
}
