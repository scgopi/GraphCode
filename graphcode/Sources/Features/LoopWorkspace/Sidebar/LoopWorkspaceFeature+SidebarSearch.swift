import ComposableArchitecture
import Foundation
import GraphcodeKit

@CasePathable
enum SidebarSearchAction: Equatable {
  /// ⌥⌘F, also while the sidebar is hidden.
  case asked
  /// The field has the keyboard.
  case taken
  case changed(String)
  case moved(Int)
  /// Return.
  case chosenOpened
  /// Esc: clears the field, and with nothing in it goes back to where the person was.
  case left
  case cleared
  /// "Search all projects": quick search, with the same words.
  case everywhereAsked
}

struct SidebarSearchState: Equatable {
  var text = ""
  var choice: SidebarHit?
  /// Until the field took the keyboard: it may have to come on screen first.
  var wantsKeyboard = false

  var query: SidebarQuery { SidebarQuery(text) }
}

extension LoopWorkspaceFeature.State {
  var sidebarFound: SidebarFound {
    SidebarFound(
      sidebar.search.query, graph: graph, loop: node.id, filter: sidebar.filter,
      hasMail: SettingsModel.shared.settings.mailroomEnabled)
  }
}

extension LoopWorkspaceFeature {
  func sidebarSearch(_ state: inout State, _ action: SidebarSearchAction) -> Effect<Action> {
    switch action {
    case .asked:
      state.sidebar.search.wantsKeyboard = true
      if state.hasSidePanel, state.showsLoopPanel { state.isSideFocused = true }
      return showPanel(&state)

    case .taken:
      state.sidebar.search.wantsKeyboard = false

    case .changed(let text):
      state.sidebar.search.text = text
      state.sidebar.search.choice =
        state.sidebar.search.query.isEmpty ? nil : state.sidebarFound.hits.first

    case .moved(let step):
      let hits = state.sidebarFound.hits
      guard !hits.isEmpty else { return .none }
      let now = state.sidebar.search.choice.flatMap(hits.firstIndex)
      let next = now.map { min(max($0 + step, 0), hits.count - 1) } ?? 0
      state.sidebar.search.choice = hits[next]

    case .chosenOpened:
      guard let choice = state.sidebar.search.choice, state.sidebarFound.hits.contains(choice)
      else { return .none }
      switch choice {
      case .message(let id): return .send(.sidebar(.messageTapped(id)))
      case .loop(state.node.id):
        state.sidebar.search = SidebarSearchState()
        state.leaveSidebarKeyboard()
      case .loop(let id): return .send(.railTargetTapped(id))
      }

    case .left:
      if state.sidebar.search.text.isEmpty {
        state.leaveSidebarKeyboard()
      } else {
        state.sidebar.search = SidebarSearchState()
      }

    case .cleared:
      state.sidebar.search = SidebarSearchState()
      state.sidebar.search.wantsKeyboard = true

    case .everywhereAsked:
      // `SidebarApp` opens quick search.
      break
    }
    return .none
  }
}
