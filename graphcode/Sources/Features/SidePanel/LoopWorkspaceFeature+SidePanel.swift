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
  case widthChanged(Double)
  case browserMoved(UUID, url: String?, title: String?)
  case elementPicked(SideBrowserPick)
  /// A side chat's tab came on screen: it is built and started now, not when the loop opens.
  case chatAppeared(UUID)
  /// `/side <question>`.
  case chatAsked(String)
  case closedChatOpened(UUID)
  /// "Add to chat": the side chat's last answer, into the main chat's draft.
  case answerAdded(UUID)
}

extension LoopWorkspaceFeature.State {
  /// Where this loop works: its worktree, its project, or home for one with no folder.
  var workingDirectory: String {
    node.worktreeBinding?.worktreePath
      ?? (projectPath.hasPrefix("graphcode://") ? NSHomeDirectory() : projectPath)
  }

  var hasSidePanel: Bool { node.backend.surface == .chat }

  /// Side chats with nothing under way: stopping one loses nothing.
  var idleSideChatIDs: [UUID] {
    sideChats.filter { !$0.transcript.isRunning && $0.transcript.queued.isEmpty }.map(\.id)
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
      state.isSideFocused = state.layout.side.isVisible && !state.layout.side.tabs.isEmpty

    case .opened(let kind):
      let shown = state.layout.side.tabs.first { $0.kind == kind && kind == .diff }
      show(shown ?? SidePanelTab(kind: kind), in: &state)

    case .tabSelected(let id):
      guard state.layout.side.tabs.contains(where: { $0.id == id }) else { return .none }
      state.layout.side.selectedTabID = id
      state.isSideFocused = true

    case .tabClosed(let id):
      close(id, in: &state)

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

    case .chatAppeared(let id):
      return startSideChat(id, &state)

    case .chatAsked(let question):
      let tab = SidePanelTab(kind: .chat)
      show(tab, in: &state)
      persist(state)
      let start = startSideChat(tab.id, &state)
      guard !question.isEmpty else { return start }
      state.sideChats[id: tab.id]?.draft = question
      return .merge(
        start, .send(.sideChats(.element(id: tab.id, action: .returnPressed))))

    case .closedChatOpened(let id):
      guard let tab = state.layout.side.closedChats.first(where: { $0.id == id }) else {
        return .none
      }
      state.layout.side.closedChats.removeAll { $0.id == id }
      show(tab, in: &state)

    case .answerAdded(let id):
      guard let answer = state.sideChats[id: id]?.transcript.lastAssistantText else {
        return .none
      }
      let quoted = answer.split(separator: "\n", omittingEmptySubsequences: false)
        .map { "> \($0)" }.joined(separator: "\n")
      addToDraft("From a side chat:\n\(quoted)\n", &state)
      return .none
    }
    persist(state)
    return .none
  }

  func sideChatDelegate(
    _ state: inout State, id: UUID, _ delegate: NodChatFeature.Action.Delegate
  ) -> Effect<Action> {
    switch delegate {
    case .runtimeNeeded:
      return startSideChat(id, &state)
    case .openInShellTab, .signIn, .raiseSpendCap:
      return nodChatDelegate(&state, delegate)
    case .editPolicyChosen(let policy):
      state.sideChats[id: id]?.editPolicy = policy
      return nodChatDelegate(&state, delegate)
    case .editGoal, .forkAsSibling, .runPlanAsComposite, .graphCommand, .messageLoop, .sideChat:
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

  private func show(_ tab: SidePanelTab, in state: inout State) {
    if !state.layout.side.tabs.contains(where: { $0.id == tab.id }) {
      state.layout.side.tabs.append(tab)
    }
    if tab.kind == .diff, state.sideDiff == nil {
      state.sideDiff = SideDiffFeature.State(directory: state.workingDirectory)
    }
    state.layout.side.selectedTabID = tab.id
    state.layout.side.isVisible = true
    state.isSideFocused = true
  }

  private func close(_ id: UUID, in state: inout State) {
    guard let index = state.layout.side.tabs.firstIndex(where: { $0.id == id }) else { return }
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
      // A chat that was never on screen since the app started has no state to ask.
      let chat = state.sideChats.remove(id: id)
      if let chat, !chat.transcript.hasTurns {
        sideChatClient.discard(id)
      } else {
        sideChatClient.stop([id])
        var closed = tab
        closed.title = chat?.sideTitle ?? tab.title
        state.layout.side.closedChats.insert(closed, at: 0)
      }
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
  }

  private func addToDraft(_ text: String, _ state: inout State) {
    guard let draft = state.nodChat?.draft else { return }
    state.nodChat?.draft = draft.isEmpty ? text : "\(draft)\n\n\(text)"
  }

  private func startSideChat(_ id: UUID, _ state: inout State) -> Effect<Action> {
    let main = state.nodChat
    if state.sideChats[id: id] == nil {
      var chat = NodChatFeature.State(
        nodeID: id, loopTitle: "Side chat", loopType: state.node.loopType,
        branch: state.node.worktreeBinding?.branch)
      chat.defaultEngine = main?.engine ?? nodSettings.current().engine
      chat.defaultModel = main?.model
      chat.editPolicy = main?.editPolicy ?? nodSettings.current().editsInWorktree
      state.sideChats.append(chat)
    }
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
    if let open = state.openLoop { sideChatClient.stop(open.idleSideChatIDs) }
  }

  /// The loop itself is going, and everything in its side panel with it.
  func endSidePanel(_ side: SidePanel) {
    @Dependency(\.sideChatClient) var sideChatClient
    @Dependency(\.sideBrowserClient) var sideBrowserClient
    sideChatClient.stop(side.tabs.filter { $0.kind == .chat }.map(\.id))
    sideBrowserClient.retire(side.tabs.filter { $0.kind == .browser }.map(\.id))
  }
}
