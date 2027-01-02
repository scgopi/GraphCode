import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit

/// The sidebar's share of the app: the mail of a loop that is left, a note on its way to the
/// daemon, and the way to another view of the window.
///
/// Leaving a loop marks its mail as seen, whatever took its place: another loop, the graph or a
/// closed project. The view cannot tell: it stays when one loop follows another, and its state
/// is gone before it goes itself.
struct SidebarApp<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  @Dependency(\.orchestratorClient) var orchestratorClient

  /// Only the posts, never the whole workspace: a second hold on a chat would make each of its
  /// events copy it.
  private struct Visit {
    let loop: UUID
    let projectPath: String
    let posts: [MailroomPost]
    let seen: Int?

    init?(_ open: LoopWorkspaceFeature.State?) {
      guard let open, open.showsLoopPanel else { return nil }
      loop = open.id
      projectPath = open.projectPath
      posts = open.graph.mailroom
      seen = open.seenMailroomPostID
    }
  }

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    let visit = Visit(state.openLoop)
    let own = ownShare(&state, action)
    let effect = base.reduce(into: &state, action: action)
    if let visit, visit.loop != state.openLoop?.id {
      let seen = SidebarStore.markRead(
        visit.posts, seen: visit.seen, projectPath: visit.projectPath)
      if state.openLoop?.projectPath == visit.projectPath {
        state.openLoop?.seenMailroomPostID = seen
        state.openLoop?.sidebar.opened = []
      }
    }
    return .merge(effect, own)
  }

  private func ownShare(_ state: inout AppFeature.State, _ action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    switch action {
    case .openLoop(.mailroomPostSubmitted(let text, let topic)):
      guard let path = state.openLoop?.projectPath else { return .none }
      // No sender: a click in the app carries no loop, and the board then says "a human".
      return .run { send in
        do {
          try await orchestratorClient.send(
            .graphCommand(
              projectPath: path, command: .mailroomPost(text: text, topic: topic, from: nil)))
          await send(.sidebarNoteAnswered(projectPath: path, text: text, arrived: true))
        } catch {
          await send(.sidebarNoteAnswered(projectPath: path, text: text, arrived: false))
        }
      }

    case .sidebarNoteAnswered(let path, let text, let arrived):
      if arrived, SidebarStore.loadNote(path).trimmed == text {
        SidebarStore.save(SidebarNote(), path)
      }
      if state.openLoop?.projectPath == path {
        state.openLoop?.noteAnswered(text, arrived: arrived)
      }
      return .none

    case .openLoop(.sidebar(.search(.everywhereAsked))):
      guard let text = state.openLoop?.sidebar.search.query.text else { return .none }
      return .concatenate(.send(.jumpPaletteRequested), .send(.jumpQueryChanged(text)))

    case .openLoop(.sidebar(.loopShownInGraph(let id))):
      guard let path = state.openLoop?.projectPath else { return .none }
      return .concatenate(
        .send(.openLoop(.showInGraphTapped)),
        .send(.projects(.element(id: path, action: .transfer(.loopsRevealed([id]))))))

    default:
      return .none
    }
  }
}
