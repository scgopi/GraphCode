import ComposableArchitecture
import Foundation
import GraphcodeKit

/// A chat from up to 0.1.94-beta9 cannot take the installed Nod itself. `NodRenewal` starts it
/// again while it is idle, and this pane does before a message.
enum NodProgram {
  /// Releases up to 0.1.94-beta5 do not name themselves in the chat's log.
  static func isAnother(_ program: String?, than installed: String?) -> Bool {
    installed != nil && program != installed
  }
}

struct NodRestart: Equatable {
  var isOnEarlierNod = false
  /// Asked for, and not come yet.
  var isUnderWay = false
}

enum NodProgramAction: Equatable {
  /// `run` is the one that was looked at. Another may have begun since.
  case checked(run: Int, isOnEarlierNod: Bool)
}

extension NodChatFeature {
  func checkProgram(_ state: State) -> Effect<Action> {
    guard state.side == nil, state.hosted == nil, let session = state.transcript.session,
      session.renews != true
    else { return .none }
    let (run, directory) = (state.transcript.runs, state.stateDirectory)
    let was = state.restart.isOnEarlierNod
    return .run { send in
      let isOnEarlierNod = await nodClient.runsEarlierNod(directory, session.program)
      guard isOnEarlierNod != was else { return }
      await send(.program(.checked(run: run, isOnEarlierNod: isOnEarlierNod)))
    }
    .cancellable(id: CancelID.program, cancelInFlight: true)
  }

  func tellWriting(_ state: State) -> Effect<Action> {
    guard state.hosted == nil, state.side == nil else { return .none }
    return .run { [directory = state.stateDirectory, isWriting = state.isWriting] _ in
      await nodClient.setWriting(directory, isWriting)
    }
  }

  func programAction(_ state: inout State, _ action: NodProgramAction) -> Effect<Action> {
    switch action {
    case .checked(let run, let isOnEarlierNod):
      if run == state.transcript.runs { state.restart.isOnEarlierNod = isOnEarlierNod }
      return .none
    }
  }
}

extension NodChatFeature.State {
  var isWriting: Bool {
    !draft.isEmpty || !attachments.isEmpty || !quotes.isEmpty || editingQueued != nil
      || editingMessage != nil || restart.isUnderWay
  }

  /// Between turns nothing is lost: the queue, the conversation and a plan are saved.
  var canRestartNow: Bool {
    restart.isOnEarlierNod && !restart.isUnderWay && !isSending && !transcript.isRunning
  }

  /// The session of a finished loop ends by itself, and the next one runs the installed Nod.
  var isLoopOver: Bool {
    isFinished || (loopType == .goalBased && transcript.lastGoalCheck?.met == true)
  }
}
