import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Nod chats in tabs of their own: side chats that start empty and have the whole workspace.
extension LoopWorkspaceFeature.State {
  /// The chat whose own tab is on screen.
  var selectedChatTab: SidePanelTab? {
    hasSidePanel ? layout.tabs[id: layout.selectedTabID]?.chat : nil
  }

  /// Whether ⌘T means another chat here: everywhere in a Nod loop but in a terminal.
  var newTabIsChat: Bool { isChatInFront && focusedSideTab?.kind != .terminal }

  /// What Terminal ▸ New Tab does here.
  var newTabTitle: String {
    guard hasSidePanel else { return "New Tab" }
    return newTabIsChat ? "New Chat" : "New Terminal"
  }

  /// The chat that text from the side panel goes to: the one whose tab is on screen.
  var frontChat: NodChatFeature.State? {
    get { selectedChatTab.map { sideChats[id: $0.id] } ?? nodChat }
    set {
      if let tab = selectedChatTab {
        if let newValue { sideChats[id: tab.id] = newValue }
      } else {
        nodChat = newValue
      }
    }
  }

  func toFrontChat(_ action: NodChatFeature.Action) -> LoopWorkspaceFeature.Action {
    selectedChatTab.map { .sideChats(.element(id: $0.id, action: action)) } ?? .nodChat(action)
  }

  func chatTabTitle(_ tab: SidePanelTab) -> String {
    if let title = sideChats[id: tab.id]?.sideTitle ?? tab.title { return title }
    let unnamed = layout.chatTabs.filter { (sideChats[id: $0.id]?.sideTitle ?? $0.title) == nil }
    let place = unnamed.firstIndex { $0.id == tab.id } ?? 0
    return place == 0 ? "New chat" : "New chat \(place + 1)"
  }

  /// The state the main chat's tab would show, for a chat tab.
  func chatTabState(_ tab: SidePanelTab) -> LoopState? {
    guard let chat = sideChats[id: tab.id], chat.isBusy else { return nil }
    return chat.transcript.openCard == nil ? .running : .awaitingInput
  }
}

extension LoopWorkspaceFeature {
  func newTab(_ state: inout State, isChat: Bool) -> Effect<Action> {
    let tab: TabLayout
    if isChat, state.hasSidePanel {
      tab = TabLayout(
        chat: SidePanelTab(
          kind: .chat, usedAt: now, fromTurn: state.nodChat?.transcript.turns.last?.number))
      // The panel would take half of it, and in a narrow window cover it.
      if state.layout.side.isVisible {
        state.layout.side.isVisible = false
        state.panelWaitsForMainChat = true
      }
      state.chatFocusRequests += 1
    } else {
      tab = TabLayout(primary: SurfaceRef(id: UUID(), launchesClaudeCode: false))
    }
    state.layout.tabs.append(tab)
    state.layout.selectedTabID = tab.id
    state.isSideFocused = false
    persist(state)
    return .none
  }

  func closeChatTab(_ tab: SidePanelTab, _ state: inout State) -> Effect<Action> {
    // Its title is saved with its first message, so this one was never used, nor looked at.
    if tab.title == nil, state.sideChats[id: tab.id] == nil {
      sideChatClient.discard(tab.id)
      return .none
    }
    return keepChat(tab, in: &state)
  }

  /// The name a chat tab has after a restart, before anybody looked at it again.
  func keepChatTabTitle(_ id: UUID, _ state: inout State) {
    guard let tab = state.layout.tabs[id: id]?.chat, let title = state.sideChats[id: id]?.sideTitle,
      title != tab.title
    else { return }
    state.layout.tabs[id: id]?.chat?.title = title
    persist(state)
  }

  /// Chat tabs that were still busy when another loop took the screen. The others start when
  /// somebody looks at them.
  func resumeChatTabs(_ state: inout State) {
    guard state.hasSidePanel else { return }
    for tab in state.layout.chatTabs
    where state.sideChats[id: tab.id] == nil && sideChatClient.isRunning(tab.id) {
      state.sideChats.append(sideChatState(tab.id, state))
    }
  }

  /// The panel comes back with the main chat, when a chat tab was what put it away.
  func returnPanel(_ state: inout State) {
    guard state.panelWaitsForMainChat, state.layout.side.isVisible || state.isChatTabSelected
    else { return }
    state.panelWaitsForMainChat = false
    guard !state.layout.side.isVisible else { return }
    state.layout.side.isVisible = true
    joinSplitChat(&state, selected: true)
    persist(state)
  }

  func selectMainChat(_ state: inout State) {
    guard !state.isChatTabSelected,
      let tab = state.layout.tabs.first(where: {
        $0.surfaces.contains(where: \.launchesClaudeCode)
      })
    else { return }
    state.layout.selectedTabID = tab.id
  }
}
