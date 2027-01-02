import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Keeps the index of the chats up to date, and asks it while somebody types in ⌘K.
extension AppFeature {
  private enum ChatSearchID { case update, find }

  /// Quick Chats belong to no folder.
  static let quickChatsProject = "graphcode://quick-chats"

  /// The switch is in the Settings window, which stays when the last other window is closed. And
  /// whoever quit right after switching off has the index deleted at the next start.
  @MainActor
  static func followChatSearchSwitch(
    _ store: StoreOf<AppFeature>, settings: SettingsModel = .shared
  ) {
    settings.chatSearchTurnedOff = { store.send(.chatSearchDue) }
    if !settings.settings.searchesChats { store.send(.chatSearchDue) }
  }

  /// Settings that are read while Nod is not known yet lose it as the default agent, and the next
  /// change writes that to the file.
  @MainActor
  static func start(
    _ store: StoreOf<AppFeature>, settings: @autoclosure () -> SettingsModel,
    makingNodKnown: () -> Void
  ) {
    makingNodKnown()
    followChatSearchSwitch(store, settings: settings())
  }

  var chatSearchReducer: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .chatSearchDue:
        guard SettingsModel.shared.settings.searchesChats else {
          state.jumpChats = ChatAnswer()
          return .concatenate(
            .cancel(id: ChatSearchID.update), .cancel(id: ChatSearchID.find),
            .run { _ in await chatSearch.deleteAll() })
        }
        return .run(priority: .background) { [loops = state.searchedLoops] _ in
          await chatSearch.update(loops)
        }
        .cancellable(id: ChatSearchID.update)

      case .jumpPaletteRequested, .jumpPaletteDismissed:
        state.jumpChats = ChatAnswer()
        return .cancel(id: ChatSearchID.find)

      case .jumpQueryChanged(let typed):
        guard SettingsModel.shared.settings.searchesChats, SearchIndexReader.query(typed) != nil
        else {
          state.jumpChats = ChatAnswer(typed: typed)
          return .cancel(id: ChatSearchID.find)
        }
        return .run(priority: .userInitiated) { send in
          let found = await chatSearch.find(typed)
          await send(.jumpChatsFound(ChatAnswer(typed: typed, found: found)))
        }
        .cancellable(id: ChatSearchID.find, cancelInFlight: true)

      case .jumpChatsFound(let answer):
        guard state.isJumpPresented, answer.typed == state.jumpQuery else { return .none }
        let before = state.jumpRows
        state.jumpChats = answer
        // Whoever has moved the highlight already keeps it on its row.
        guard state.jumpSelection > 0, before.indices.contains(state.jumpSelection) else {
          return .none
        }
        let id = before[state.jumpSelection].id
        state.jumpSelection = state.jumpRows.firstIndex { $0.id == id } ?? 0
        return .none

      default:
        return .none
      }
    }
  }
}

extension AppFeature.State {
  var searchedLoops: ChatSearch.Loops {
    var loops = ChatSearch.Loops()
    for project in projects {
      loops.loaded.insert(project.id)
      loops.all += project.graph.nodes.map {
        .init(id: $0.id, project: project.id, backend: $0.backend)
      }
    }
    loops.loaded.insert(AppFeature.quickChatsProject)
    loops.all += quickChats.map {
      .init(id: $0.id, project: AppFeature.quickChatsProject, backend: $0.backend)
    }
    // Empty until the daemon has answered, and then it says nothing.
    if !welcome.recentProjects.isEmpty {
      loops.known = loops.loaded.union(welcome.recentProjects.map(\.path))
    }
    return loops
  }
}
