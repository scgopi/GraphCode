import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Nod's chat pane: the transcript folded from `events.jsonl`, the work cards' decisions
/// and the composer, all sent back as `NodCommand`s over `control.sock`.
///
/// Everything the pane cannot do itself — open a shell tab, edit the goal, sign in, fork
/// into a sibling loop, run a plan as a Composite — goes up as a delegate action, so the
/// workspace and the graph layer decide what those mean.
@Reducer
struct NodChatFeature {
  @ObservableState
  struct State: Equatable {
    var nodeID: UUID
    var stateDirectory: URL
    var loopTitle: String
    var loopType: LoopType
    var branch: String?
    var goal: String?
    var editPolicy: NodSettings.EditPolicy = .auto

    var transcript = NodTranscript()
    /// The model picked from the chip since the session started; the log only names the
    /// model a run started on.
    var chosenModel: String?
    /// What the loop will start on, from Settings, until `sessionStarted` says otherwise.
    var defaultModel: String?
    var defaultEngine: NodEngine = .claudeAgentSDK

    var draft = ""
    var attachments: [NodAttachment] = []
    /// Side chats' answers that go out ahead of the draft.
    var quotes: [NodQuote] = []
    /// Set for a side chat.
    var side: NodSideContext?
    /// Loops and files `@` can name, supplied by whoever knows the graph.
    var mentionCandidates: [NodMention] = []
    /// The folder this chat works in.
    var directory: String?
    /// The folder's files, for `@` and for the files an answer names.
    var files: NodFileIndex?
    var filesReadAt: Date?
    /// The row of the `/` or `@` menu the keyboard is on.
    var menuIndex = 0
    /// Changes when the open panel is asked for from the menu.
    var filePickRequests = 0

    /// What a person opened or folded by hand, which then stays that way.
    var folds: [String: Bool] = [:]
    var isCompactedExpanded = false
    var isGoalExpanded = false
    var forkMenuMessageID: String?
    var commentingHunkID: String?
    var hunkComment = ""
    var sendError: String?
    /// How many messages the log holds once every one sent from here has arrived in it.
    var messagesExpected = 0
    /// A command is waiting for the runtime the daemon was asked to start or resume.
    var isStartingRuntime = false
    /// `NodCommand.type`s this runtime has refused — their actions show disabled.
    /// No runtime can branch inside a loop yet, so that one is never offered.
    var unavailableCommands: Set<String> = ["fork"]
    /// esc closed the `/` or `@` menu; it stays closed until that word is finished.
    var isMenuDismissed = false
    /// A failure's card that was put away; the next failure shows again.
    var dismissedFailure: NodEvent.Failure?
    var isContextNoticeDismissed = false
    /// Whether the engine has something to sign in with. Asked once, for a new chat.
    var isSignedIn = true
    /// The sign-in screen covers the chat until it is done or put off.
    var isSigningIn = false
    /// The next batch is the log from its start: the pane was put back on screen.
    var isReplaying = false

    init(
      nodeID: UUID, stateDirectory: URL? = nil, loopTitle: String, loopType: LoopType,
      branch: String? = nil, goal: String? = nil
    ) {
      self.nodeID = nodeID
      self.stateDirectory = stateDirectory ?? NodRuntimeLocator.stateDirectory(forNodeID: nodeID)
      self.loopTitle = loopTitle
      self.loopType = loopType
      self.branch = branch
      self.goal = goal
    }

    var model: String? { chosenModel ?? transcript.session?.model ?? defaultModel }
    var engine: NodEngine { transcript.session?.engine ?? defaultEngine }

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

    /// Stopping the runtime now would lose something.
    var isBusy: Bool { isSending || transcript.hasWork }
    /// A message is on its way to the runtime, or taken and not in the log yet.
    var isSending: Bool { transcript.messagesReceived < messagesExpected }

    mutating func expectMessage() {
      messagesExpected = max(messagesExpected, transcript.messagesReceived) + 1
    }

    var trigger: NodComposerTrigger? {
      isMenuDismissed ? nil : NodComposerTrigger.detect(in: draft)
    }
  }

  enum Action: Equatable {
    case task
    case eventsReceived([NodEventRecord])

    case draftChanged(String)
    /// ⏎ — waits for the running turn to end.
    case returnPressed
    /// ⌘⏎ — lands at the next tool boundary without interrupting.
    case commandReturnPressed
    /// esc — closes an open menu first, and only then stops Nod.
    case escapePressed
    case stopTapped
    /// Text written elsewhere, such as the diff's comments. The draft stays as it is.
    case messageSent(String)
    case startFailed(String)
    case slashCommandChosen(NodSlashCommand)
    /// The arrow keys, in an open menu.
    case menuMoved(Int)
    /// ⏎, or ⇥ for the other action.
    case menuItemChosen(NodComposerMenu.Item, alternate: Bool)
    case mentionsWanted
    case mentionsSupplied([NodMention], directory: String)
    case filesRead(NodFileIndex)
    /// `alternate` is ⇥'s other action: write to the loop instead of adding its transcript.
    case mentionChosen(NodMention, alternate: Bool)
    case attachmentAdded(NodAttachment)
    case attachmentRemoved(Int)
    case quoteRemoved(Int)
    case modelChosen(String)

    case foldChanged(id: String, isOpen: Bool)
    case compactedToggled
    case goalHeaderToggled
    case openInShellTabTapped(command: String)
    case hunkDecided(hunkID: String, NodHunkDecision)
    case hunkCommentStarted(hunkID: String)
    case hunkCommentChanged(String)
    case hunkCommentSubmitted
    case hunkCommentCancelled
    case permissionDecided(askID: String, NodPermissionDecision)
    case markGoalDoneTapped
    case editGoalTapped
    case forkMenuToggled(messageID: String?)
    case forkChosen(messageID: String, asSibling: Bool)
    /// `steps` are the plan as the human left it; nil runs it as Nod proposed it.
    case runPlanTapped(planID: String, mode: NodCommand.RunPlan.Mode, steps: [NodPlanStep]? = nil)
    case sendDraftTapped(draftID: String, text: String)
    case compactNowTapped
    case signInTapped
    case settingsTapped
    case raiseCapTapped
    case continueTapped
    case noticeDismissed
    case signInChecked(Bool)
    case signInDeferred
    case signedIn
    case errorDismissed

    case commandFinished(NodCommandOutcome)
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      /// "Open in zsh tab": type the command into a plain shell tab beside the chat.
      case openInShellTab(command: String)
      case editGoal
      case signIn
      case raiseSpendCap
      case forkAsSibling(messageID: String)
      case runPlanAsComposite(planID: String)
      /// `/handoff`, `/ask`, `/promote` — verbs that act on other loops.
      case graphCommand(name: String, argument: String)
      case messageLoop(UUID)
      /// A file, page or change that belongs in the panel beside the chat.
      case show(NodLinkTarget)
      /// `/side`, with the question if one was typed.
      case sideChat(question: String)
      /// The line a closed side chat left in the main chat.
      case sideChatReopened(UUID)
      case addToMainChat(String)
      case editPolicyChosen(NodSettings.EditPolicy)
      /// `@` needs the loops of this graph and the folder to look for files in.
      case mentionsNeeded
      /// Signed in: a runtime that started without a key has to start again to read it.
      case restartNeeded
      /// Nothing is running behind the pane: ask graphcoded to start or resume the session.
      case runtimeNeeded
    }
  }

  enum NodCommandOutcome: Equatable {
    case sent(NodCommand)
    case failed(NodCommand, NodControlError)
    /// The runtime was unreachable; it has been asked for and the command is being retried.
    case waitingForRuntime
  }

  /// Commands the runtime refuses until the graph layer behind them ships. A refusal of
  /// one of these greys its action out instead of showing an error.
  static let gatedCommands: Set<String> = ["fork", "sendDraft", "runPlan"]

  private enum CancelID { case events }

  @Dependency(\.nodClient) var nodClient
  @Dependency(\.nodSettings) var nodSettings
  @Dependency(\.nodFiles) var nodFiles
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now

  /// How long a command waits for a runtime that is being started or resumed.
  static let runtimeWaitAttempts = 30

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .task:
        let directory = state.stateDirectory
        state.isReplaying = true
        let engine = state.engine
        let isNew = state.side == nil && !state.transcript.hasTurns
        return .merge(
          .run { send in
            for await batch in nodClient.events(directory) {
              await send(.eventsReceived(batch))
            }
          }
          .cancellable(id: CancelID.events, cancelInFlight: true),
          readFiles(&state),
          isNew
            ? .run { send in
              let isSignedIn = await nodSettings.isSignedIn(engine)
              if !isSignedIn { await send(.signInChecked(false)) }
            } : .none)

      case .eventsReceived(let records):
        // Applied to a copy: each change to the state in place copies the whole transcript.
        var transcript = state.isReplaying ? NodTranscript() : state.transcript
        for record in records { transcript.apply(record) }
        if transcript.turns.contains(where: \.isCompacted) != state.transcript.hasCompacted {
          state.isContextNoticeDismissed = false
        }
        state.transcript = transcript
        if transcript.hasTurns { state.isSigningIn = false }
        let wasReplaying = state.isReplaying
        state.isReplaying = false
        let hasEnded = records.contains { if case .turnEnded = $0.event { true } else { false } }
        return hasEnded && !wasReplaying ? readFiles(&state) : .none

      case .draftChanged(let text):
        let wasMentioning = state.isMentioning
        state.draft = text
        state.menuIndex = 0
        if NodComposerTrigger.detect(in: text) == nil { state.isMenuDismissed = false }
        return state.isMentioning && !wasMentioning ? .send(.mentionsWanted) : .none

      case .returnPressed:
        if let item = state.menu?.selected, !state.isWholeCommand {
          return .send(.menuItemChosen(item, alternate: false))
        }
        return submit(&state, delivery: .queue)

      case .menuMoved, .menuItemChosen, .mentionsWanted, .mentionsSupplied, .filesRead:
        return menuAction(&state, action)

      case .commandReturnPressed:
        return submit(&state, delivery: .steer)

      case .escapePressed:
        if state.forkMenuMessageID != nil {
          state.forkMenuMessageID = nil
          return .none
        }
        if state.commentingHunkID != nil {
          return .send(.hunkCommentCancelled)
        }
        if state.trigger != nil {
          state.isMenuDismissed = true
          return .none
        }
        guard state.transcript.isRunning else { return .none }
        return command(.stop, state)

      case .stopTapped:
        return command(.stop, state)

      case .messageSent(let text):
        state.expectMessage()
        return command(.send(.init(text: text, delivery: .queue)), state)

      case .startFailed(let message):
        state.sendError = message
        return .none

      case .slashCommandChosen(let slash):
        state.draft = "/\(slash.name)" + (slash.takesArgument ? " " : "")
        return slash.takesArgument ? .none : submit(&state, delivery: .queue)

      case .mentionChosen(let mention, let alternate):
        replaceMentionQuery(&state, with: mention.title)
        switch mention.kind {
        case .loop(let id, _, _):
          if alternate { return .send(.delegate(.messageLoop(id))) }
          state.attachments.append(
            NodAttachment(kind: .loopTranscript, reference: id.uuidString, label: mention.title))
        case .file(let path):
          state.attachments.append(NodAttachment(kind: .file, reference: path, label: nil))
        }
        return .none

      case .attachmentAdded(let attachment):
        guard !state.attachments.contains(attachment) else { return .none }
        state.attachments.append(attachment)
        return .none

      case .attachmentRemoved(let index):
        guard state.attachments.indices.contains(index) else { return .none }
        state.attachments.remove(at: index)
        return .none

      case .quoteRemoved(let index):
        guard state.quotes.indices.contains(index) else { return .none }
        state.quotes.remove(at: index)
        return .none

      case .modelChosen(let model):
        return command(.setModel(.init(model: model)), state)

      case .foldChanged(let id, let isOpen):
        state.folds[id] = isOpen
        return .none

      case .compactedToggled:
        state.isCompactedExpanded.toggle()
        return .none

      case .goalHeaderToggled:
        state.isGoalExpanded.toggle()
        return .none

      case .openInShellTabTapped(let command):
        return .send(.delegate(.openInShellTab(command: command)))

      case .hunkDecided(let hunkID, let decision):
        if decision == .comment { return .send(.hunkCommentStarted(hunkID: hunkID)) }
        return command(.resolveHunk(.init(hunkID: hunkID, decision: decision)), state)

      case .hunkCommentStarted(let hunkID):
        state.commentingHunkID = hunkID
        state.hunkComment = ""
        return .none

      case .hunkCommentChanged(let text):
        state.hunkComment = text
        return .none

      case .hunkCommentSubmitted:
        let note = state.hunkComment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hunkID = state.commentingHunkID, !note.isEmpty else { return .none }
        state.commentingHunkID = nil
        state.hunkComment = ""
        return command(.resolveHunk(.init(hunkID: hunkID, decision: .comment, note: note)), state)

      case .hunkCommentCancelled:
        state.commentingHunkID = nil
        state.hunkComment = ""
        return .none

      case .permissionDecided(let askID, let decision):
        return command(.resolvePermission(.init(askID: askID, decision: decision)), state)

      case .markGoalDoneTapped:
        return command(.markGoalDone, state)

      case .editGoalTapped:
        return .send(.delegate(.editGoal))

      case .forkMenuToggled(let messageID):
        state.forkMenuMessageID = state.forkMenuMessageID == messageID ? nil : messageID
        return .none

      case .forkChosen(let messageID, let asSibling):
        state.forkMenuMessageID = nil
        if asSibling { return .send(.delegate(.forkAsSibling(messageID: messageID))) }
        return command(.fork(.init(messageID: messageID)), state)

      case .runPlanTapped(let planID, let mode, let edited):
        if mode == .composite { return .send(.delegate(.runPlanAsComposite(planID: planID))) }
        guard let steps = edited ?? state.transcript.plan(id: planID)?.steps else { return .none }
        return command(.runPlan(.init(planID: planID, steps: steps, mode: .here)), state)

      case .sendDraftTapped(let draftID, let text):
        return command(.sendDraft(.init(draftID: draftID, text: text)), state)

      case .compactNowTapped:
        return command(.compact, state)

      case .continueTapped, .noticeDismissed, .signInChecked, .signInDeferred, .signedIn,
        .signInTapped, .settingsTapped:
        return noticeAction(&state, action)

      case .raiseCapTapped:
        return .send(.delegate(.raiseSpendCap))

      case .errorDismissed:
        state.sendError = nil
        return .none

      case .commandFinished(.waitingForRuntime):
        state.isStartingRuntime = true
        state.sendError = nil
        return .send(.delegate(.runtimeNeeded))

      case .commandFinished(.sent(let command)):
        state.isStartingRuntime = false
        state.sendError = nil
        if case .setModel(let payload) = command { state.chosenModel = payload.model }
        return persistAlwaysAllow(command, state)

      case .commandFinished(.failed(let command, let error)):
        state.isStartingRuntime = false
        if case .rejected = error, Self.gatedCommands.contains(command.type) {
          state.unavailableCommands.insert(command.type)
          return .none
        }
        if case .send(let unsent) = command {
          state.messagesExpected -= 1
          restore(unsent, in: &state)
        }
        state.sendError = error.localizedDescription
        return .none

      case .delegate:
        return .none
      }
    }
  }
}

extension NodChatFeature.State {
  fileprivate var isMentioning: Bool {
    if case .mention = trigger { return true } else { return false }
  }

  /// `/compact`, typed to its end: ⏎ runs it rather than picking it from the menu.
  fileprivate var isWholeCommand: Bool {
    NodSlashCommand.all.contains { "/" + $0.name == draft }
  }
}

extension NodChatFeature {
  static let continueText = "Continue from where you stopped."

  /// A list of files is read again once it is this old, when `@` is typed.
  static let filesAge: TimeInterval = 20

  /// What the cards over the message box ask for, and signing in.
  private func noticeAction(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .continueTapped:
      state.dismissedFailure = state.transcript.failure
      state.expectMessage()
      return command(.send(.init(text: Self.continueText, delivery: .queue)), state)

    case .noticeDismissed:
      if let failure = state.transcript.failure {
        state.dismissedFailure = failure
      } else {
        state.isContextNoticeDismissed = true
      }
      return .none

    case .signInChecked(let isSignedIn):
      state.isSignedIn = isSignedIn
      state.isSigningIn = !isSignedIn && !state.transcript.hasTurns
      return .none

    case .signInDeferred:
      state.isSigningIn = false
      return .none

    case .signedIn:
      state.isSignedIn = true
      state.isSigningIn = false
      state.dismissedFailure = state.transcript.failure
      return .send(.delegate(.restartNeeded))

    case .signInTapped:
      state.isSigningIn = true
      return .none

    case .settingsTapped:
      return .send(.delegate(.signIn))

    default:
      return .none
    }
  }

  private func menuAction(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .menuMoved(let step):
      guard var menu = state.menu else { return .none }
      menu.move(step)
      state.menuIndex = menu.index
      return .none

    case .menuItemChosen(let item, let alternate):
      state.menuIndex = 0
      switch item {
      case .command(let command): return .send(.slashCommandChosen(command))
      case .mention(let mention): return .send(.mentionChosen(mention, alternate: alternate))
      case .chooseFile:
        replaceMentionQuery(&state, with: nil)
        state.filePickRequests += 1
        return .none
      }

    case .mentionsWanted:
      return .send(.delegate(.mentionsNeeded))

    case .mentionsSupplied(let candidates, let directory):
      state.mentionCandidates = candidates
      let isFresh =
        state.files?.directory == directory
        && state.filesReadAt.map { now.timeIntervalSince($0) < Self.filesAge } == true
      guard !isFresh else { return .none }
      state.filesReadAt = now
      return .run { send in
        await send(
          .filesRead(NodFileIndex(directory: directory, paths: await nodFiles.list(directory))))
      }

    case .filesRead(let files):
      // The same files again would only make every answer be laid out once more.
      if state.files?.directory == files.directory, state.files?.paths == files.paths {
        return .none
      }
      state.files = files
      return .none

    default:
      return .none
    }
  }

  /// A message that never arrived goes back ahead of whatever was typed since.
  private func restore(_ unsent: NodCommand.Send, in state: inout State) {
    state.draft = [unsent.text, state.draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
    state.attachments =
      unsent.attachments + state.attachments.filter { !unsent.attachments.contains($0) }
  }

  private func readFiles(_ state: inout State) -> Effect<Action> {
    guard let directory = state.directory else { return .none }
    state.filesReadAt = now
    return .run { send in
      await send(
        .filesRead(NodFileIndex(directory: directory, paths: await nodFiles.list(directory))))
    }
  }

  private func submit(_ state: inout State, delivery: NodDelivery) -> Effect<Action> {
    state.isMenuDismissed = false
    let text = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !state.attachments.isEmpty || !state.quotes.isEmpty else {
      return .none
    }

    if text.hasPrefix("/") {
      let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
      let name = parts.first.map(String.init) ?? ""
      let argument = parts.count > 1 ? String(parts[1]) : ""
      switch name {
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
    let send = NodCommand.Send(text: whole, delivery: delivery, attachments: state.attachments)
    state.draft = ""
    state.attachments = []
    state.expectMessage()
    return command(.send(send), state)
  }

  private func command(_ command: NodCommand, _ state: State) -> Effect<Action> {
    let directory = state.stateDirectory
    return .run { [clock] send in
      var lastError = NodControlError.unreachable("no reply")
      for attempt in 0..<Self.runtimeWaitAttempts {
        do {
          try await nodClient.send(directory, command)
          await send(.commandFinished(.sent(command)))
          return
        } catch let error as NodControlError {
          // A finished loop's session may have been ended to free the machine, and a chat
          // loop has no terminal whose attach would start one: ask for it, then retry.
          guard case .unreachable = error else {
            await send(.commandFinished(.failed(command, error)))
            return
          }
          lastError = error
        } catch {
          lastError = .unreachable(error.localizedDescription)
        }
        if attempt == 0 { await send(.commandFinished(.waitingForRuntime)) }
        try await clock.sleep(for: .seconds(1))
      }
      await send(.commandFinished(.failed(command, lastError)))
    }
  }

  /// The runtime keeps "Always" for the session only; the project's shell allowlist is
  /// what makes it outlive the run. Other kinds have no allowlist to land in.
  private func persistAlwaysAllow(_ command: NodCommand, _ state: State) -> Effect<Action> {
    guard case .resolvePermission(let resolved) = command, resolved.decision == .alwaysAllow,
      let ask = state.transcript.ask(id: resolved.askID), ask.kind == .shell
    else { return .none }
    let subject = ask.subject
    return .run { _ in await nodSettings.addAllowlistPattern(subject) }
  }

  private func replaceMentionQuery(_ state: inout State, with title: String?) {
    guard case .mention = state.trigger, let at = state.draft.lastIndex(of: "@") else { return }
    state.draft = String(state.draft[..<at]) + (title.map { "@\($0) " } ?? "")
  }
}

extension NodTranscript {
  fileprivate var hasCompacted: Bool { turns.contains(where: \.isCompacted) }

  func ask(id: String) -> NodEvent.PermissionAsked? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .permission(let card) = item, card.ask.askID == id { return card.ask }
      }
    }
    return nil
  }

  func plan(id: String) -> NodEvent.PlanProposed? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .plan(let plan) = item, plan.planID == id { return plan }
      }
    }
    return nil
  }

  var lastAssistantMessageID: String? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .text(let message) = item { return message.id }
      }
    }
    return nil
  }
}
