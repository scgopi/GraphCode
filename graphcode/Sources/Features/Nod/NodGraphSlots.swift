import GraphcodeKit
import SwiftUI

/// Where the graph layer (design 1c, owned by the NodGraphLayer stream) plugs into the
/// chat pane without the pane knowing what a sibling or a handoff is: the goal line on top, inline mail and handoff offers between turns, and offers above the
/// composer. Every slot defaults to nothing, which is also what a loop with no edges gets.
///
/// Installed with `.environment(\.nodGraphSlots, …)` around `NodChatPaneView`.
struct NodGraphSlots {
  /// New each time the slots are made, which is when what they draw may have changed.
  let revision = UUID()
  /// The loop's name, state, goal and neighbours, in a line over the chat.
  var goalLine: (() -> AnyView)?
  /// Drawn after a turn: mail that arrived during it, a handoff it received.
  var afterTurn: ((_ turn: Int) -> AnyView?)?
  /// "Hand off to Release notes with a summary of what changed?"
  var aboveComposer: (() -> AnyView)?
  /// Replaces the pane's plain draft card for a reply Nod drafted to a sibling.
  var mailDraft: ((NodEvent.MailDraft) -> AnyView)?
  /// The loops a plan became. Without it a plan runs in this chat only.
  var loops: ((_ composite: UUID) -> [NodGraphContext.Neighbour])?
  var openLoop: (UUID) -> Void = { _ in }
  var loopTitle: (UUID) -> String? = { _ in nil }
  /// A turn's opening message from another loop — mail, a handoff — drawn in place of the
  /// prompt bubble when this returns a view.
  var inboundMessage: ((NodEvent.UserMessage, NodTurnOrigin) -> AnyView?)?
  /// The loop a message came from.
  var senderTitle: (NodEvent.UserMessage) -> String? = { _ in nil }
  /// Drawn under a goal-check card: "Hand off to Release notes…?" once the goal holds.
  var afterGoalCheck: ((NodEvent.GoalCheck) -> AnyView?)?
  /// Closed side chats, each a quiet line after the turn it began from.
  var sideMarks: [NodSideMark] = []
  var gitNotes: [NodGitNote] = []
  /// Loops that began as a copy of this chat.
  var forks: [NodForkMark] = []

  init(
    goalLine: (() -> AnyView)? = nil,
    afterTurn: ((Int) -> AnyView?)? = nil,
    aboveComposer: (() -> AnyView)? = nil,
    mailDraft: ((NodEvent.MailDraft) -> AnyView)? = nil,
    loops: ((UUID) -> [NodGraphContext.Neighbour])? = nil,
    openLoop: @escaping (UUID) -> Void = { _ in },
    loopTitle: @escaping (UUID) -> String? = { _ in nil },
    inboundMessage: ((NodEvent.UserMessage, NodTurnOrigin) -> AnyView?)? = nil,
    senderTitle: @escaping (NodEvent.UserMessage) -> String? = { _ in nil },
    afterGoalCheck: ((NodEvent.GoalCheck) -> AnyView?)? = nil,
    sideMarks: [NodSideMark] = [], gitNotes: [NodGitNote] = [], forks: [NodForkMark] = []
  ) {
    self.goalLine = goalLine
    self.afterTurn = afterTurn
    self.aboveComposer = aboveComposer
    self.mailDraft = mailDraft
    self.loops = loops
    self.openLoop = openLoop
    self.loopTitle = loopTitle
    self.inboundMessage = inboundMessage
    self.senderTitle = senderTitle
    self.afterGoalCheck = afterGoalCheck
    self.sideMarks = sideMarks
    self.gitNotes = gitNotes
    self.forks = forks
  }
}

private struct NodGraphSlotsKey: EnvironmentKey {
  static let defaultValue = NodGraphSlots()
}

extension EnvironmentValues {
  var nodGraphSlots: NodGraphSlots {
    get { self[NodGraphSlotsKey.self] }
    set { self[NodGraphSlotsKey.self] = newValue }
  }
}
