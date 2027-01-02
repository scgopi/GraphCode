import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Keeps what the list of chats is sorted and named by: what the daemon says of their sessions,
/// and what is sent in the one that is open.
struct ChatUseReducer<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  @Dependency(\.quickChatStore) var quickChatStore
  @Dependency(\.date.now) var now

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    if case .daemonEvent(.quickChatActivity(let id, let activity)) = action {
      note(activity, of: id, &state)
    }
    guard case .openLoop(.nodChat) = action, let open = state.openLoop,
      state.isQuickChat(open.node.id)
    else { return base.reduce(into: &state, action: action) }

    let id = open.node.id
    let sent = open.nodChat?.messagesExpected ?? 0
    let effect = base.reduce(into: &state, action: action)
    guard let chat = state.openLoop?.nodChat, state.openLoop?.node.id == id else { return effect }
    if chat.messagesExpected > sent {
      state.quickChats[id: id]?.lastUsedAt = now
      _ = try? quickChatStore.noteUse(id: id, at: now)
    }
    if state.quickChats[id: id]?.awaitsName == true,
      let name = chat.transcript.turns.lazy.compactMap(\.prompt?.text).first
        .flatMap(ChatName.from)
    {
      self.name(id, name, &state)
    }
    return effect
  }

  private func note(_ activity: QuickChatActivity, of id: UUID, _ state: inout AppFeature.State) {
    guard let chat = state.quickChats[id: id] else { return }
    let wasAtWork = chat.activity?.presence?.presence == .busy
    state.quickChats[id: id]?.activity = activity
    if wasAtWork || activity.presence?.presence == .busy {
      state.quickChats[id: id]?.lastUsedAt = now
    }
  }

  private func name(_ id: UUID, _ name: String, _ state: inout AppFeature.State) {
    // Without the file's word nothing changes here, and the next event tries again.
    guard let saved = try? quickChatStore.name(id: id, title: name) else { return }
    state.quickChats[id: id]?.awaitsName = nil
    state.quickChats[id: id]?.title = saved.title
    state.openLoop?.node.title = saved.title
  }
}

extension AppFeature.State {
  /// The chats that ask something, for everything that counts what needs a person.
  var waitingChats: [AttentionItem] {
    quickChats.filter(\.needsYou).map {
      AttentionItem(
        nodeID: $0.id, nodeTitle: $0.title, projectPath: QuickChat.place, projectName: "Chats",
        reason: .awaitingInput, createdAt: $0.lastUsedAt ?? $0.createdAt)
    }
  }
}

extension QuickChat {
  static let place = "graphcode://quick-chats"

  var needsYou: Bool { activity?.presence?.presence == .awaitingInput }
  var isWriting: Bool { activity?.presence?.presence == .busy }
}
