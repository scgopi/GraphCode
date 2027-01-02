import ComposableArchitecture
import Foundation
import GraphcodeKit

/// ⌘K's slice of the root feature — the palette's query, its highlight, and what Return
/// does with them.
///
/// Split out of `AppFeature` for the reason `AppFeature+QuickChats.swift` is: it shares
/// none of that reducer's subject matter — no daemon, no project lifecycle — but it does
/// share its state, since jumping to a loop is the same `.nodeTapped` a sidebar row
/// sends. A slice over the same `State` and `Action`, not a feature with its own store.
///
/// The ranking itself is in `JumpPalette`, away from the store, where it can be checked
/// a keystroke at a time.
extension AppFeature {
  var jumpPaletteReducer: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .jumpPaletteRequested:
        // Always from empty. Reopening on the last search is a palette telling you what
        // you were looking for a minute ago rather than asking what you want now.
        state.jumpQuery = ""
        state.jumpSelection = 0
        state.jumpShowsAllLoops = false
        state.jumpShowsAll = JumpPalette.ShowsAll()
        state.isJumpPresented = true
        return .none

      case .jumpPaletteDismissed:
        state.isJumpPresented = false
        return .none

      case .jumpQueryChanged(let query):
        state.jumpQuery = query
        // Back to the top: the highlight belongs on the best match for what is typed
        // *now*, and holding an index across a changed list points it at a stranger.
        state.jumpSelection = 0
        state.jumpShowsAllLoops = false
        state.jumpShowsAll = JumpPalette.ShowsAll()
        return .none

      case .jumpSelectionMoved(let offset):
        let count = state.jumpRows.count
        guard count > 0 else { return .none }
        state.jumpSelection = ((state.jumpSelection + offset) % count + count) % count
        return .none

      case .jumpItemSelected(let result):
        state.isJumpPresented = false
        return .send(
          .projects(.element(id: result.projectPath, action: .nodeTapped(result.nodeID))))

      case .jumpAllLoopsShown:
        let before = state.jumpRows
        state.jumpShowsAllLoops = true
        // To the first loop that was not there, which need not be where "Show all" was.
        state.jumpSelection = zip(before, state.jumpRows).prefix { $0 == $1 }.count
        return .none

      case .jumpAllChatsShown:
        let before = state.jumpRows
        state.jumpShowsAll.chats = true
        state.jumpSelection = zip(before, state.jumpRows).prefix { $0 == $1 }.count
        return .none

      case .jumpChatSelected(let id):
        state.isJumpPresented = false
        return .send(.quickChatTapped(id))

      case .jumpAllMailShown:
        // The highlight stays on its row, where the first of the other messages now is.
        state.jumpShowsAll.mail = true
        return .none

      case .jumpMailSelected(let mail):
        state.isJumpPresented = false
        let show = Effect<Action>.send(
          .jumpMailShown(projectPath: mail.projectPath, id: mail.message.id))
        guard state.openLoop?.projectPath != mail.projectPath else { return show }
        guard let graph = state.projects[id: mail.projectPath]?.graph,
          let host = JumpPalette.host(of: mail.message, in: graph)
        else { return .none }
        return .concatenate(
          .send(.projects(.element(id: mail.projectPath, action: .nodeTapped(host.id)))), show)

      case .jumpMailShown(let path, let id):
        guard state.openLoop?.projectPath == path else { return .none }
        return .send(.openLoop(.sidebar(.messageShown(id))))

      default:
        return .none
      }
    }
  }
}

extension AppFeature.State {
  /// What the palette is showing, ranked — see `JumpPalette`. Derived, like every other
  /// list in this state, so it can't drift from the graphs it searches.
  var jumpRows: [JumpPalette.Row] {
    let graphs = projects.map { (graph: $0.graph, path: $0.id) }
    let isMailOn = SettingsModel.shared.settings.mailroomEnabled
    let mail = isMailOn ? JumpPalette.mail(query: jumpQuery, graphs: graphs) : []
    let isAnswered = jumpChats.typed == jumpQuery
    // Of an earlier letter only what still fits, until the answer is here.
    let found = jumpChats.found.enumerated().filter {
      isAnswered || LoopSearch.holds($0.element.said.text, jumpQuery)
    }
    let said = Dictionary(
      found.map { ($0.element.id, LoopSearch.Said(text: $0.element.said, rank: $0.offset)) }
    ) { first, _ in first }
    func search(forgives: Bool) -> (loops: JumpPalette.Loops, chats: JumpPalette.Chats) {
      (
        JumpPalette.loops(
          query: jumpQuery, graphs: graphs, attention: Set(attentionItems.map(\.nodeID)),
          said: said,
          showsAll: jumpShowsAllLoops, forgives: forgives),
        JumpPalette.chats(
          query: jumpQuery, chats: Array(quickChats), said: said, showsAll: jumpShowsAll.chats,
          forgives: forgives)
      )
    }
    var (loops, chats) = search(forgives: false)
    if loops.shown.isEmpty, chats.shown.isEmpty, mail.isEmpty, isAnswered {
      (loops, chats) = search(forgives: true)
    }
    return JumpPalette.rows(
      loops: loops, chats: chats, chatsFirst: sidebarTab == .chats, mail: mail,
      showsAllMail: jumpShowsAll.mail)
  }
}
