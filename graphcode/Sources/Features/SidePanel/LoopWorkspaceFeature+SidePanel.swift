import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The panel beside a Nod chat: a browser, a terminal, the diff and side chats.
enum SidePanelAction: Equatable {
  /// Shows or hides the panel. With no tabs it offers what can be opened.
  case toggled
  case opened(SidePanelTab.Kind)
  case tabSelected(UUID)
  case tabClosed(UUID)
  /// The keyboard went into the panel. Leaving it is `.paneFocused`.
  case focused
  /// Sent once, when a drag on the panel's edge ends.
  case widthChanged(Double?)
  case browserMoved(UUID, url: String?, title: String?)
  case elementPicked(SideBrowserPick)
  /// A side chat's tab came on screen: it is built and started now, not when the loop opens.
  case chatAppeared(UUID)
  /// `/side <question>`.
  case chatAsked(String)
  case closedChatOpened(UUID)
  /// "Add to main chat": a side chat's answer waits in the main message box as a quote.
  case answerAdded(UUID, String)
  /// ⌘D: the side chat used last, or the first one.
  case latestChatOpened
  /// ⇧⌘D.
  case newChatOpened
  /// The edge between the two chats was moved. `nil` puts it back in the middle.
  case splitMoved(Double?)
}

extension LoopWorkspaceFeature.State {
  /// Where this loop works: its worktree, its project, or home for one with no folder.
  var workingDirectory: String {
    node.worktreeBinding?.worktreePath
      ?? (projectPath.hasPrefix("graphcode://") ? NSHomeDirectory() : projectPath)
  }

  var hasSidePanel: Bool { node.backend.surface == .chat }

  /// Whether the main chat's own tab is the one on screen.
  var isChatTabSelected: Bool {
    layout.tabs[id: layout.selectedTabID]?.surfaces.contains(where: \.launchesClaudeCode) == true
  }

  /// Whether ⌘D means a side chat here. Beside a shell it still splits the shell.
  var isChatInFront: Bool {
    hasSidePanel && (isSideFocused || layout.focusedSurface?.launchesClaudeCode == true)
  }

  /// The side chat that has the other half of the main chat's tab.
  var splitChat: SidePanelTab? {
    hasSidePanel && !layout.side.isVisible && isChatTabSelected ? layout.side.splitChat : nil
  }

  /// What the keyboard is in beside the main chat, and so what ⌘W closes.
  var focusedSideTab: SidePanelTab? {
    guard isSideFocused else { return nil }
    return splitChat ?? (layout.side.isVisible ? layout.side.selectedTab : nil)
  }

  /// The closed side chats, each at the turn of the main chat it began from.
  var sideMarks: [NodSideMark] {
    layout.side.closedChats.compactMap { chat in
      chat.fromTurn.map { turn in
        let live = sideChats[id: chat.id]
        var mark = NodSideMark(
          id: chat.id, turn: turn, messages: live?.transcript.messageCount ?? chat.messages ?? 0)
        if let live, live.isBusy {
          mark.state = live.transcript.openAsks.isEmpty ? .working : .needsYou
        }
        return mark
      }
    }
  }

  /// Side chats with nothing under way: stopping one loses nothing.
  var idleSideChatIDs: [UUID] {
    sideChats.filter { !$0.isBusy }.map(\.id)
  }

  var localServers: [String] {
    SideBrowserAddress.localServers(
      in: (nodChat?.transcript.turns ?? []).flatMap { turn in
        turn.items.compactMap { item in
          switch item {
          case .text(let message): return message.text
          case .tool(let card): return card.result?.output ?? card.result?.summary
          default: return nil
          }
        }
      })
  }
}

extension LoopWorkspaceFeature {
  func sidePanel(_ state: inout State, _ action: SidePanelAction) -> Effect<Action> {
    guard state.hasSidePanel else { return .none }
    switch action {
    case .toggled:
      state.layout.side.isVisible.toggle()
      joinSplitChat(&state, selected: true)
      state.isSideFocused = state.layout.side.isVisible && !state.layout.side.tabs.isEmpty
      state.chatFocusRequests += 1

    case .opened(let kind):
      let shown = state.layout.side.tabs.first { $0.kind == kind && kind == .diff }
      let tab = kind == .chat ? newSideChat(state) : SidePanelTab(kind: kind)
      show(shown ?? tab, in: &state)

    case .tabSelected(let id):
      guard state.layout.side.tabs.contains(where: { $0.id == id }) else { return .none }
      state.layout.side.selectedTabID = id
      state.isSideFocused = true
      state.chatFocusRequests += 1

    case .tabClosed(let id):
      let effect = close(id, in: &state)
      persist(state)
      return effect

    case .focused:
      state.isSideFocused = true
      return .none

    case .widthChanged(let width):
      state.layout.side.width = width

    case .browserMoved(let id, let url, let title):
      guard let index = state.layout.side.tabs.firstIndex(where: { $0.id == id }) else {
        return .none
      }
      state.layout.side.tabs[index].url = url
      state.layout.side.tabs[index].title = title

    case .elementPicked(let pick):
      if let image = pick.imagePath {
        state.nodChat?.attachments.append(
          NodAttachment(kind: .image, reference: image, label: pick.selector))
      }
      addToDraft(pick.draft, &state)
      return .none

    case .chatAppeared, .chatAsked, .closedChatOpened, .answerAdded, .latestChatOpened,
      .newChatOpened, .splitMoved:
      return sideChat(&state, action)
    }
    persist(state)
    return .none
  }

  private func sideChat(_ state: inout State, _ action: SidePanelAction) -> Effect<Action> {
    switch action {
    case .chatAppeared(let id):
      return startSideChat(id, &state)

    case .chatAsked(let question):
      let tab = newSideChat(state)
      let open = openChat(tab, in: &state)
      persist(state)
      let start = startSideChat(tab.id, &state)
      guard !question.isEmpty else { return .merge(open, start) }
      state.sideChats[id: tab.id]?.draft = question
      return .merge(
        open, start, .send(.sideChats(.element(id: tab.id, action: .returnPressed))))

    case .closedChatOpened(let id):
      guard let tab = state.layout.side.closedChats.first(where: { $0.id == id }) else {
        return .none
      }
      return opened(tab, &state)

    case .answerAdded(let id, let text):
      let quote = NodQuote(
        title: state.sideChats[id: id]?.sideTitle ?? "Side chat", text: text)
      if state.nodChat?.quotes.contains(quote) == false { state.nodChat?.quotes.append(quote) }
      state.isSideFocused = false
      state.chatFocusRequests += 1
      return .none

    case .latestChatOpened:
      if let open = state.focusedSideTab ?? state.splitChat, open.kind == .chat {
        state.isSideFocused = true
        state.chatFocusRequests += 1
        return .none
      }
      return opened(state.layout.side.latestChat ?? newSideChat(state), &state)

    case .newChatOpened:
      return opened(newSideChat(state), &state)

    case .splitMoved(let offset):
      state.layout.side.splitOffset = offset

    default:
      return .none
    }
    persist(state)
    return .none
  }

  private func opened(_ tab: SidePanelTab, _ state: inout State) -> Effect<Action> {
    let effect = openChat(tab, in: &state)
    persist(state)
    return effect
  }

  /// A closed side chat goes on with what it was doing. Once that is done its runtime stops,
  /// and what it said is kept with its line in the main chat.
  func followClosedChat(_ id: UUID, _ state: inout State) {
    guard let chat = state.sideChats[id: id], !chat.isReplaying,
      let index = state.layout.side.closedChats.firstIndex(where: { $0.id == id })
    else { return }
    guard !chat.isSending else { return }
    sideChatClient.finish([id])
    // A message that could not be sent is back in the box, and waits there.
    guard !chat.transcript.hasWork, chat.draft.isEmpty else { return }
    state.sideChats.remove(id: id)
    state.layout.side.closedChats[index] = closed(
      state.layout.side.closedChats[index], chat)
    persist(state)
  }

  /// Closed side chats that were still busy when another loop took the screen.
  func resumeClosedChats(_ state: inout State) -> Effect<Action> {
    .merge(
      state.layout.side.closedChats.map(\.id)
        .filter { state.sideChats[id: $0] == nil && sideChatClient.isRunning($0) }
        .map { id in
          state.sideChats.append(sideChatState(id, state))
          return .send(.sideChats(.element(id: id, action: .task)))
        })
  }

  func sideChatDelegate(
    _ state: inout State, id: UUID, _ delegate: NodChatFeature.Action.Delegate
  ) -> Effect<Action> {
    switch delegate {
    case .runtimeNeeded, .restartNeeded:
      return startSideChat(id, &state)
    case .mentionsNeeded:
      let loops = NodMention.loops(in: state.graph, besides: state.node.id)
      return .send(
        .sideChats(
          .element(
            id: id,
            action: .mentionsSupplied(loops, directory: state.workingDirectory))))
    case .addToMainChat(let text):
      return .send(.side(.answerAdded(id, text)))
    case .openInShellTab, .signIn, .raiseSpendCap:
      return nodChatDelegate(&state, delegate)
    case .editPolicyChosen(let policy):
      state.sideChats[id: id]?.editPolicy = policy
      return nodChatDelegate(&state, delegate)
    case .editGoal, .forkAsSibling, .runPlanAsComposite, .graphCommand, .messageLoop, .sideChat,
      .sideChatReopened:
      state.sideChats[id: id]?.sendError = "That works in the main chat only."
      return .none
    }
  }

  /// The diff is read again after anything that may have changed a file.
  func refreshDiff(after records: [NodEventRecord], _ state: State) -> Effect<Action> {
    guard state.sideDiff != nil, state.layout.side.isVisible,
      state.layout.side.selectedTab?.kind == .diff,
      records.contains(where: {
        switch $0.event {
        case .toolResult, .hunkResolved, .turnEnded: return true
        default: return false
        }
      })
    else { return .none }
    return .send(.sideDiff(.filesTouched))
  }

  private func newSideChat(_ state: State) -> SidePanelTab {
    SidePanelTab(
      kind: .chat, startedAt: now, usedAt: now,
      fromTurn: state.nodChat?.transcript.turns.last?.number)
  }

  /// Half the workspace is the side chat's while the panel is hidden. With the panel open it
  /// is one of its tabs, so that there are never three columns.
  private func openChat(_ tab: SidePanelTab, in state: inout State) -> Effect<Action> {
    var tab = tab
    tab.usedAt = now
    state.layout.side.closedChats.removeAll { $0.id == tab.id }
    guard !state.layout.side.isVisible else {
      show(tab, in: &state)
      return .none
    }
    var effect = Effect<Action>.none
    if let other = state.layout.side.splitChat, other.id != tab.id {
      effect = close(other.id, in: &state)
    }
    state.layout.side.tabs.removeAll { $0.id == tab.id }
    state.layout.side.splitChat = tab
    if !state.isChatTabSelected,
      let chat = state.layout.tabs.first(where: {
        $0.surfaces.contains(where: \.launchesClaudeCode)
      })
    {
      state.layout.selectedTabID = chat.id
    }
    state.isSideFocused = true
    state.chatFocusRequests += 1
    return effect
  }

  private func joinSplitChat(_ state: inout State, selected: Bool) {
    guard state.layout.side.isVisible, let chat = state.layout.side.splitChat else { return }
    state.layout.side.splitChat = nil
    state.layout.side.tabs.append(chat)
    if selected { state.layout.side.selectedTabID = chat.id }
  }

  private func show(_ tab: SidePanelTab, in state: inout State) {
    if !state.layout.side.tabs.contains(where: { $0.id == tab.id }) {
      state.layout.side.tabs.append(tab)
    }
    if tab.kind == .diff, state.sideDiff == nil {
      state.sideDiff = SideDiffFeature.State(directory: state.workingDirectory)
    }
    state.layout.side.selectedTabID = tab.id
    state.layout.side.isVisible = true
    joinSplitChat(&state, selected: false)
    state.isSideFocused = true
    state.chatFocusRequests += 1
  }

  private func keepChat(_ tab: SidePanelTab, in state: inout State) -> Effect<Action> {
    let chat = state.sideChats[id: tab.id]
    if let chat, !chat.isBusy, !chat.transcript.hasTurns {
      state.sideChats.remove(id: tab.id)
      sideChatClient.discard(tab.id)
      return .none
    }
    state.layout.side.closedChats.insert(closed(tab, chat), at: 0)
    guard let chat else {
      // Not on screen since this loop was opened, so only its log knows whether it is busy.
      sideChatClient.finish([tab.id])
      return resumeClosedChats(&state)
    }
    guard chat.isBusy else {
      state.sideChats.remove(id: tab.id)
      sideChatClient.stop([tab.id])
      return .none
    }
    if !chat.isSending { sideChatClient.finish([tab.id]) }
    // The pane that read its log is going away.
    return .send(.sideChats(.element(id: tab.id, action: .task)))
  }

  private func closed(_ tab: SidePanelTab, _ chat: NodChatFeature.State?) -> SidePanelTab {
    var closed = tab
    closed.title = chat?.sideTitle ?? tab.title
    closed.messages = chat?.transcript.messageCount ?? tab.messages
    closed.usedAt = now
    return closed
  }

  private func close(_ id: UUID, in state: inout State) -> Effect<Action> {
    if let chat = state.layout.side.splitChat, chat.id == id {
      state.layout.side.splitChat = nil
      let effect = keepChat(chat, in: &state)
      state.isSideFocused = false
      state.chatFocusRequests += 1
      return effect
    }
    guard let index = state.layout.side.tabs.firstIndex(where: { $0.id == id }) else {
      return .none
    }
    var effect = Effect<Action>.none
    let tab = state.layout.side.tabs.remove(at: index)
    switch tab.kind {
    case .browser:
      sideBrowserClient.retire([id])
    case .terminal:
      terminalSurfaceClient.retire([id])
      terminalSurfaceClient.killSessions([id], state.projectPath)
    case .diff:
      break
    case .chat:
      effect = keepChat(tab, in: &state)
    }
    let tabs = state.layout.side.tabs
    if state.layout.side.selectedTabID == id || tabs.isEmpty {
      state.layout.side.selectedTabID =
        tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
    }
    if tabs.isEmpty {
      state.layout.side.isVisible = false
      state.isSideFocused = false
    }
    state.chatFocusRequests += 1
    return effect
  }

  private func addToDraft(_ text: String, _ state: inout State) {
    guard let draft = state.nodChat?.draft else { return }
    state.nodChat?.draft = draft.isEmpty ? text : "\(draft)\n\n\(text)"
  }

  private func sideChatState(_ id: UUID, _ state: State) -> NodChatFeature.State {
    let main = state.nodChat
    var chat = NodChatFeature.State(
      nodeID: id, loopTitle: "Side chat", loopType: state.node.loopType,
      branch: state.node.worktreeBinding?.branch)
    let side = state.layout.side
    let tab = (side.openChats + side.closedChats).first { $0.id == id }
    chat.side = NodSideContext(knowsUpTo: tab?.startedAt)
    chat.defaultEngine = main?.engine ?? nodSettings.current().engine
    chat.defaultModel = main?.model
    chat.editPolicy = main?.editPolicy ?? nodSettings.current().editsInWorktree
    return chat
  }

  private func startSideChat(_ id: UUID, _ state: inout State) -> Effect<Action> {
    let main = state.nodChat
    if state.sideChats[id: id] == nil { state.sideChats.append(sideChatState(id, state)) }
    let session = main?.transcript.session
    let launch = SideChatLaunch(
      id: id, parentID: state.node.id, workingDirectory: state.workingDirectory,
      projectPath: state.projectPath, engine: main?.engine ?? nodSettings.current().engine,
      model: main?.model,
      conversationID: main?.transcript.turns.isEmpty == false ? session?.conversationID : nil,
      history: main?.transcript.history(goal: state.node.goal?.summary) ?? "")
    return .run { _ in
      try await sideChatClient.start(launch)
    } catch: { error, send in
      await send(.sideChats(.element(id: id, action: .startFailed(error.localizedDescription))))
    }
  }
}

/// What makes a chat a side chat: how far it knows the main one.
struct NodSideContext: Equatable, Sendable {
  var knowsUpTo: Date?

  /// "10:44", or with the day when that was not today.
  func moment(now: Date = Date()) -> String? {
    knowsUpTo.map {
      Calendar.current.isDate($0, inSameDayAs: now)
        ? $0.formatted(date: .omitted, time: .shortened)
        : $0.formatted(date: .abbreviated, time: .shortened)
    }
  }
}

/// A side chat's answer, waiting in the main message box.
struct NodQuote: Equatable, Sendable {
  var title: String
  var text: String

  var markdown: String {
    "From a side chat, \"\(title)\":\n"
      + text.split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
  }
}

/// The line in the main chat that says a closed side chat began there.
struct NodSideMark: Equatable, Identifiable, Sendable {
  var id: UUID
  var turn: Int
  var messages: Int
  /// What a side chat is still doing after it was closed.
  var state: Activity?

  enum Activity: Equatable, Sendable { case working, needsYou }
}

extension NodChatFeature.State {
  /// The first question, which is what tells one side chat from another.
  var sideTitle: String? {
    (transcript.turns.first?.prompt?.text ?? transcript.queued.first?.text).map {
      String($0.replacingOccurrences(of: "\n", with: " ").prefix(40))
    }
  }
}

extension AppFeature {
  /// Another workspace takes the screen: side chats at rest stop, and continue when they are
  /// shown again. One in the middle of an answer finishes it.
  func leaveSideChats(_ state: State) {
    @Dependency(\.sideChatClient) var sideChatClient
    guard let open = state.openLoop else { return }
    let idle = open.idleSideChatIDs
    sideChatClient.stop(idle)
    sideChatClient.finish(open.sideChats.ids.filter { !idle.contains($0) })
  }

  /// The loop itself is going, and everything in its side panel with it.
  func endSidePanel(_ side: SidePanel) {
    @Dependency(\.sideChatClient) var sideChatClient
    @Dependency(\.sideBrowserClient) var sideBrowserClient
    sideChatClient.stop((side.openChats + side.closedChats).map(\.id))
    sideBrowserClient.retire(side.tabs.filter { $0.kind == .browser }.map(\.id))
  }
}
