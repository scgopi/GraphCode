import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Which Nod is installed. A chat goes on with the one it was started with, also when an update
/// has put a newer one in its place.
actor NodProgram {
  static let shared = NodProgram()

  private var known: (file: String, name: String)?

  /// The name the program gives itself, or `nil` from one that is older than the question.
  func installed(at binary: URL? = NodRuntimeLocator.daemonBinaryURL()) async -> String? {
    guard let binary,
      let facts = try? FileManager.default.attributesOfItem(atPath: binary.path)
    else { return nil }
    let file = [FileAttributeKey.systemFileNumber, .size, .modificationDate]
      .map { "\(facts[$0] ?? "")" }.joined(separator: " ")
    if let known, known.file == file { return known.name }
    guard let data = await NodModelDiscovery.output(of: binary, ["--program"]) else { return nil }
    let name = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard name.wholeMatch(of: /[0-9a-f]{16}/) != nil else { return nil }
    known = (file, name)
    return name
  }

  /// Releases up to 0.1.94-beta5 do not name themselves in the chat's log.
  static func isAnother(_ program: String?, than installed: String?) -> Bool {
    installed != nil && program != installed
  }

  /// A host with this Mac's version has the Nod of the same release. Of another host nothing is
  /// known, and a restart would only bring back what is there.
  static func isHostCurrent(
    _ loop: NodHostedLoop, notes: HostNodNotes = .read(), version: String = DaemonIdentity.version
  ) -> Bool {
    guard let location = RemoteProjectLocation.parse(projectPath: loop.projectPath),
      let note = notes.hosts[DelegatedProjects.host(of: location)]
    else { return false }
    return note.problem == nil && note.version == version
  }
}

/// What a chat knows about being on an earlier Nod.
struct NodRestartOffer: Equatable {
  var isOnEarlierNod = false
  var isPutAway = false
  /// A restart was asked for and has not come yet.
  var isUnderWay = false
}

enum NodProgramAction: Equatable {
  /// `run` is the one that was looked at. Another may have begun since.
  case checked(run: Int, isOnEarlierNod: Bool)
  case restartTapped
  case putAway
  case restartOverdue(run: Int)
}

extension NodChatFeature {
  /// How long a restart may take before the chat says that it did not come.
  static let restartPatience: Duration = .seconds(45)
  /// A chat on a host may only just be starting, which is not to be told from here.
  static let hostedCheckDelay: Duration = .seconds(10)

  func checkProgram(_ state: State) -> Effect<Action> {
    guard state.side == nil, let session = state.transcript.session else { return .none }
    let (run, directory, hosted) = (state.transcript.runs, state.stateDirectory, state.hosted)
    let was = state.restartOffer.isOnEarlierNod
    return .run { [clock] send in
      let isOnEarlierNod: Bool
      if let hosted {
        try await clock.sleep(for: Self.hostedCheckDelay)
        isOnEarlierNod = await nodHostClient.runsEarlierNod(hosted, session.program)
      } else {
        isOnEarlierNod = await nodClient.runsEarlierNod(directory, session.program)
      }
      guard isOnEarlierNod != was else { return }
      await send(.program(.checked(run: run, isOnEarlierNod: isOnEarlierNod)))
    }
    .cancellable(id: CancelID.program, cancelInFlight: true)
  }

  func programAction(_ state: inout State, _ action: NodProgramAction) -> Effect<Action> {
    switch action {
    case .checked(let run, let isOnEarlierNod):
      if run == state.transcript.runs { state.restartOffer.isOnEarlierNod = isOnEarlierNod }
      return .none

    case .restartTapped:
      guard state.canRestartNow else { return .none }
      state.restartOffer.isUnderWay = true
      let run = state.transcript.runs
      return .merge(
        .send(.delegate(.newerNodWanted)),
        .run { [clock] send in
          try await clock.sleep(for: Self.restartPatience)
          await send(.program(.restartOverdue(run: run)))
        }
        .cancellable(id: CancelID.restart, cancelInFlight: true))

    case .putAway:
      state.restartOffer.isPutAway = true
      return .none

    case .restartOverdue(let run):
      guard run == state.transcript.runs, state.restartOffer.isUnderWay else { return .none }
      state.restartOffer.isUnderWay = false
      state.sendError = "Nod has not started again. Send a message to start it."
      return checkProgram(state)
    }
  }
}

extension NodChatFeature.State {
  /// Between turns nothing is lost: the queue, the conversation and a plan are saved.
  var canRestartNow: Bool {
    restartOffer.isOnEarlierNod && !restartOffer.isUnderWay && !isSending && !transcript.isRunning
  }

  /// The session of a finished loop ends by itself, and the next one runs the installed Nod.
  var isLoopOver: Bool {
    isFinished || (loopType == .goalBased && transcript.lastGoalCheck?.met == true)
  }
}
