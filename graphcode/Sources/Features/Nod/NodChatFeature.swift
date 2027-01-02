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
    /// Set when another machine runs this loop. No path in the chat is one of this Mac then.
    var hosted: NodHostedLoop?
    /// Why the machine that runs the loop cannot be asked right now.
    var hostAway: String?
    /// What a person added here. Only these files are ever sent to a host: its log names files
    /// too, and must not be able to ask for one of this Mac.
    var filesAddedHere: Set<String> = []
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
    var isGoalExpanded = false
    var forkMenuMessageID: String?
    var commentingHunkID: String?
    var hunkComment = ""
    var sendError: String?
    /// Drafts sent from here, by id, before the log says so.
    var sentDrafts: [String: Date] = [:]
    var card = NodCardDraft()
    /// Plans as the person left them.
    var planEdits: [String: NodEditablePlan] = [:]
    /// Plans whose loops are being made.
    var startingPlans: Set<String> = []
    /// What "Always allow" was agreed to cover, by ask, until the runtime has taken it.
    var rulesToKeep: [String: [String]] = [:]
    /// What "Always" has left behind, by `PermissionCard.key`.
    var keptAlways: [String: NodKeptAlways] = [:]
    /// The key that answered a permission last, and when it was last pressed.
    var answerKey: NodAnswerKey?
    var editingQueued: NodQueuedEdit?
    var editingMessage: NodMessageEdit?
    /// Older versions that are shown, by the number of the first turn that had the message.
    var shownVersions: [Int: Int] = [:]
    /// What the pull requests in answers have come to, by address.
    var pullRequests: [String: String] = [:]
    /// The project "Always allow" is kept for. `nil` for a loop that has none.
    var projectPath: String?
    /// The service this chat is about to go on with.
    var signInEngine: NodEngine?
    /// The model picked together with it.
    var signInModel: String?
    var signInLevel: NodEffort?
    var signInContext: NodContext?
    /// Another provider's model, picked in the menu that is still open.
    var pendingPick: NodPick?
    var favorites: [NodModelChoice] = []
    var engineOffers: [NodEngineOffer] = []
    /// Settings as they were when the model menu opened.
    var defaults: NodSettings?
    /// How many messages the log holds once every one sent from here has arrived in it.
    var messagesExpected = 0
    /// A command is waiting for the runtime the daemon was asked to start or resume.
    var isStartingRuntime = false
    var restart = NodRestart()
    /// The loop is over, as far as the graph said when the chat was shown.
    var isFinished = false
    /// `NodCommand.type`s this runtime has refused — their actions show disabled.
    /// No runtime can branch inside a loop yet, so that one is never offered.
    var unavailableCommands: Set<String> = ["fork"]
    /// esc closed the `/` or `@` menu; it stays closed until that word is finished.
    var isMenuDismissed = false
    /// A failure's card that was put away; the next failure shows again.
    var dismissedFailure: NodEvent.Failure?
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
    case hostNews(NodHostNews)

    case draftChanged(String)
    /// ⏎ — sent at once, into the running turn if there is one.
    case returnPressed
    /// ⌘⏎ — a row in the queue, with a turn of its own once Nod is done.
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
    case modelMenu(NodModelMenuAction)

    case foldChanged(id: String, isOpen: Bool)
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
    /// What the person wrote before this chat was there.
    case firstMessage(NodCommand.Send)
    case signInTapped
    case settingsTapped
    case raiseCapTapped
    case continueTapped
    case noticeDismissed
    case signInChecked(Bool)
    case signInDeferred
    case signedIn
    case errorDismissed

    case card(NodCardAction)
    case message(NodMessageAction)
    case program(NodProgramAction)
    case commandFinished(NodCommandOutcome)
    case delegate(Delegate)
  }

  enum CancelID { case events, program }

  @Dependency(\.nodClient) var nodClient
  @Dependency(\.nodHostClient) var nodHostClient
  @Dependency(\.nodSettings) var nodSettings
  @Dependency(\.nodFiles) var nodFiles
  @Dependency(\.nodAnnouncer) var nodAnnouncer
  @Dependency(\.nodPullRequests) var nodPullRequests
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now

  /// How long a command waits for a runtime that is being started or resumed.
  static let runtimeWaitAttempts = 30
  static let longestWait: Duration = .seconds(180)

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .task where state.hosted != nil:
        return followHost(state)

      case .hostNews(.away(let reason)):
        state.hostAway = reason
        return .none

      case .hostNews(.records(let records, let isWhole)):
        if isWhole { state.isReplaying = true }
        return .send(.eventsReceived(records))

      case .task:
        let directory = state.stateDirectory
        state.isReplaying = true
        let engine = state.engine
        let isNew = state.side == nil && !state.transcript.hasTurns
        return .merge(
          tellWriting(state),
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
        let news =
          state.isReplaying
          ? []
          : NodAnnouncer.announcements(
            before: state.transcript, after: transcript, records: records)
        // An older Nod numbers its asks from the start in each run: nothing chosen may meet another.
        let isNewRun = transcript.runs != state.transcript.runs
        if isNewRun {
          state.card = NodCardDraft()
          state.rulesToKeep = [:]
          state.restart = NodRestart()
        }
        state.transcript = transcript
        state.followQueue()
        state.followEdit()
        if transcript.hasTurns { state.isSigningIn = false }
        let wasReplaying = state.isReplaying
        state.isReplaying = false
        let hasEnded = records.contains { if case .turnEnded = $0.event { true } else { false } }
        return .merge(
          hasEnded && !wasReplaying ? readFiles(&state) : .none,
          hasEnded || wasReplaying ? readPullRequests(state) : .none,
          hasEnded || wasReplaying || isNewRun ? checkProgram(state) : .none,
          news.isEmpty ? .none : .run { _ in for each in news { await nodAnnouncer.say(each) } })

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
        return submit(&state, delivery: .steer)

      case .menuMoved, .menuItemChosen, .mentionsWanted, .mentionsSupplied, .filesRead:
        return menuAction(&state, action)

      case .commandReturnPressed:
        return submit(&state, delivery: .queue)

      case .escapePressed:
        if state.forkMenuMessageID != nil {
          state.forkMenuMessageID = nil
          return .none
        }
        if state.commentingHunkID != nil {
          return .send(.hunkCommentCancelled)
        }
        if state.editingMessage != nil { return .send(.message(.editCancelled)) }
        if state.editingQueued != nil { return releaseQueued(&state) }
        if state.trigger != nil {
          state.isMenuDismissed = true
          return .none
        }
        guard state.transcript.isRunning else { return .none }
        return command(.stop, state)

      case .stopTapped:
        return command(.stop, state)

      case .messageSent(let text):
        state.shownVersions = [:]
        state.expectMessage()
        return command(.send(.init(text: text, delivery: .steer)), state)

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
        if attachment.kind != .loopTranscript { state.filesAddedHere.insert(attachment.reference) }
        return .none

      case .attachmentRemoved(let index):
        guard state.attachments.indices.contains(index) else { return .none }
        state.attachments.remove(at: index)
        return .none

      case .quoteRemoved(let index):
        guard state.quotes.indices.contains(index) else { return .none }
        state.quotes.remove(at: index)
        return .none

      case .modelMenu(let action):
        return modelMenuAction(&state, action)

      case .foldChanged(let id, let isOpen):
        state.folds[id] = isOpen
        return .none

      case .goalHeaderToggled:
        state.isGoalExpanded.toggle()
        return .none

      case .openInShellTabTapped(let command):
        return .send(.delegate(.openInShellTab(command: command)))

      case .hunkDecided(let hunkID, let decision):
        if decision == .comment { return .send(.hunkCommentStarted(hunkID: hunkID)) }
        return command(.resolveHunk(.init(hunkID: hunkID, decision: decision)), state)

      case .hunkCommentStarted, .hunkCommentChanged, .hunkCommentSubmitted, .hunkCommentCancelled:
        return commentAction(&state, action)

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
        if mode == .composite {
          guard state.startingPlans.insert(planID).inserted else { return .none }
          return .send(.delegate(.runPlanAsComposite(planID: planID)))
        }
        guard let steps = edited ?? state.editablePlan(planID)?.steps, !steps.isEmpty else {
          return .none
        }
        return command(.runPlan(.init(planID: planID, steps: steps, mode: .here)), state)

      case .sendDraftTapped(let draftID, let text):
        return sendDraft(&state, draftID, text)

      case .firstMessage(let message):
        state.expectMessage()
        return command(.send(message), state, id: state.nodeID)

      case .continueTapped, .noticeDismissed, .signInChecked, .signInDeferred, .signedIn,
        .signInTapped, .settingsTapped:
        return noticeAction(&state, action)

      case .raiseCapTapped:
        return .send(.delegate(.raiseSpendCap))

      case .errorDismissed:
        state.sendError = nil
        return .none

      case .card(let action):
        return cardAction(&state, action)

      case .message(let action):
        return messageAction(&state, action)

      case .program(let action):
        return programAction(&state, action)

      case .commandFinished(.waitingForRuntime):
        state.isStartingRuntime = true
        state.sendError = nil
        return .send(.delegate(.runtimeNeeded))

      case .commandFinished(.sent(let command)):
        state.isStartingRuntime = false
        state.restart.isUnderWay = false
        state.sendError = nil
        return .merge(modelPicked(command, &state), persistAlwaysAllow(command, &state))

      case .commandFinished(.failed(let command, let error)):
        return commandFailed(command, error, &state)

      case .delegate:
        return .none
      }
    }
    .onChange(of: \.isWriting) { _, _ in
      Reduce { state, _ in tellWriting(state) }
    }
  }
}

extension NodChatFeature {
  enum NodCommandOutcome: Equatable {
    case sent(NodCommand)
    case failed(NodCommand, NodControlError)
    /// The runtime was unreachable; it has been asked for and the command is being retried.
    case waitingForRuntime
  }
}

extension NodChatFeature.Action {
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
    /// What a helper wrote, in the panel beside the chat.
    case helperOpened(String, title: String)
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
    /// The person wants this chat on the Nod that is installed now.
    case newerNodWanted
    /// Nothing is running behind the pane: ask graphcoded to start or resume the session.
    case runtimeNeeded
  }
}

extension NodChatFeature.State {
  var model: String? {
    let options = transcript.options
    return chosenModel ?? options?.pickedModel ?? options?.model ?? transcript.session?.model
      ?? defaultModel
  }
  var engine: NodEngine { transcript.session?.engine ?? defaultEngine }

  fileprivate var isMentioning: Bool {
    if case .mention = trigger { return true } else { return false }
  }

  /// `/compact`, typed to its end: ⏎ runs it rather than picking it from the menu.
  fileprivate var isWholeCommand: Bool {
    NodSlashCommand.all.contains { "/" + $0.name == draft }
  }
}

extension NodChatFeature {
  /// Commands the runtime refuses until the graph layer behind them ships. A refusal of
  /// one of these greys its action out instead of showing an error.
  static let gatedCommands: Set<String> = ["fork", "runPlan"]

  static let continueText = "Continue from where you stopped."

  /// A list of files is read again once it is this old, when `@` is typed.
  static let filesAge: TimeInterval = 20

  /// What the cards over the message box ask for, and signing in.
  private func noticeAction(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .continueTapped:
      state.shownVersions = [:]
      state.dismissedFailure = state.transcript.failure
      state.expectMessage()
      return command(.send(.init(text: Self.continueText, delivery: .steer)), state)

    case .noticeDismissed:
      if let failure = state.transcript.failure {
        state.dismissedFailure = failure
      }
      return .none

    case .signInChecked(let isSignedIn):
      state.isSignedIn = isSignedIn
      state.isSigningIn = !isSignedIn && !state.transcript.hasTurns
      return .none

    case .signInDeferred:
      state.isSigningIn = false
      state.signInEngine = nil
      return .none

    case .signedIn:
      return signedIn(&state)

    case .signInTapped:
      state.isSigningIn = state.hosted == nil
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
      guard state.hosted == nil else { return .none }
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

  func command(_ command: NodCommand, _ state: State, id: UUID = UUID()) -> Effect<Action> {
    let command = command.sent(seeing: state.transcript.openAskIDs)
    let directory = state.stateDirectory
    let (hosted, added) = (state.hosted, state.filesAddedHere)
    let keep = hosted == nil ? [] : rulesToKeep(after: command, state)
    let isKnownAgain = state.offers(NodCommand.onceByID)
    return .run { [clock] send in
      var delivered = command
      if let hosted {
        do {
          delivered = try await sendingFiles(of: command, addedHere: added, to: hosted)
        } catch {
          await send(
            .commandFinished(.failed(command, .rejected(error.localizedDescription))))
          return
        }
      }
      var lastError = NodControlError.unreachable("no reply")
      let end = ContinuousClock.now.advanced(by: Self.longestWait)
      for attempt in 0..<Self.runtimeWaitAttempts
      where attempt == 0 || ContinuousClock.now < end {
        do {
          if let hosted {
            try await nodHostClient.send(hosted, delivered, keep)
          } else {
            try await NodControlSocket.$commandID.withValue(id) {
              try await nodClient.send(directory, command)
            }
          }
          await send(.commandFinished(.sent(command)))
          return
        } catch let error as NodControlError {
          // A finished loop's session may have been ended to free the machine, and a chat
          // loop has no terminal whose attach would start one: ask for it, then retry.
          switch error {
          case .unreachable: break
          case .unanswered where isKnownAgain: break
          // An earlier Nod says nothing before the chat is shortened, and would do it once more.
          case .unanswered where command == .compact:
            await send(.commandFinished(.sent(command)))
            return
          case .unanswered, .rejected:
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

  func replaceMentionQuery(_ state: inout State, with title: String?) {
    guard case .mention = state.trigger, let at = state.draft.lastIndex(of: "@") else { return }
    state.draft = String(state.draft[..<at]) + (title.map { "@\($0) " } ?? "")
  }
}

extension NodTranscript {
  func ask(id: String) -> NodEvent.PermissionAsked? { permission { $0.ask.askID == id }?.ask }

  /// The newest one.
  func permission(where matches: (PermissionCard) -> Bool) -> PermissionCard? {
    for turn in turns.reversed() {
      for item in turn.items.reversed() {
        if case .permission(let card) = item, matches(card) { return card }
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
