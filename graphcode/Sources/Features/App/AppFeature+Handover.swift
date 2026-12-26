import ComposableArchitecture
import Foundation
import GraphcodeKit

/// Handing a project to its host, taking it back, and taking GraphCode's daemon off a host.
/// The Mac's daemon does the work and tells how far it is; this is the question before it
/// and the sheet beside it. Closing the sheet stops nothing.
struct HandoverState: Equatable {
  /// The daemon answered that it can do this. Without that nothing is offered or sent.
  var isAvailable = false
  /// Whether a project may be handed over. Taking one back does not depend on it.
  var isRampedOn = false
  var underWay: [String: HandoverProgress] = [:]
  /// What was undone while nobody looked, until somebody does.
  var undone: [String: HandoverProgress] = [:]
  var sheet: Sheet?

  struct Sheet: Equatable, Identifiable {
    enum Purpose: Equatable { case handOver, takeBack, remove }
    enum Stage: Equatable {
      case asking
      case confirm(HandoverOffer?)
      case running(HandoverProgress?)
      case over(HandoverProgress.Outcome)
      case failed(String)
    }

    let path: String
    let purpose: Purpose
    var stage: Stage
    /// A refusal that ends nothing, such as a cancel that came too late.
    var note: String?

    var id: String { path }
  }

  @CasePathable
  enum Action: Equatable {
    case handOverTapped(String)
    case takeBackTapped(String)
    case removeTapped(String)
    case progressTapped(String)
    case confirmed
    case cancelTapped
    case closed
    case gaveUp(String, String)
  }

  enum CancelID: Hashable { case answer(String) }
}

extension AppFeature.State {
  func mayHandOver(_ path: String) -> Bool {
    guard handover.isAvailable, handover.isRampedOn, handover.underWay[path] == nil,
      projects[id: path]?.host == nil, let remote = RemoteProjectLocation.parse(projectPath: path)
    else { return false }
    return !remote.isCodespace
  }

  /// Also for a project whose row is gone: a machine still runs it for this Mac.
  func mayTakeBack(_ path: String) -> Bool {
    handover.isAvailable && handover.underWay[path] == nil
      && hosts.contains { $0.project(path) != nil }
  }

  /// Our daemon is still on the project's host and runs nothing there any more.
  func mayRemoveFromHost(_ path: String) -> Bool {
    handover.underWay[path] == nil
      && hostsWithoutProject.contains { path.hasPrefix($0.host + "/") }
  }

  /// Hosts our daemon is still on although it runs nothing there. Empty where nothing can
  /// be done about it.
  var hostsWithoutProject: [HostStatus] {
    handover.isAvailable ? hosts.filter(\.projects.isEmpty) : []
  }

  /// A request names a project, and a host without one has none: its root stands for it.
  func pathOn(_ host: HostStatus) -> String {
    let known = projects.map(\.id) + welcome.recentProjects.map(\.path)
    return known.first { $0.hasPrefix(host.host + "/") } ?? host.host + "/"
  }
}

extension AppFeature {
  var handoverReducer: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .daemonEvent(.handover(let event)):
        return take(event, &state)
      case .handover(let action):
        return handle(action, &state)
      default:
        return .none
      }
    }
  }

  private func handle(_ action: HandoverState.Action, _ state: inout State) -> Effect<Action> {
    switch action {
    case .handOverTapped(let path):
      guard state.mayHandOver(path) else { return .none }
      state.handover.sheet = .init(path: path, purpose: .handOver, stage: .asking)
      return ask(.preview(projectPath: path), answerWithin: .seconds(135))

    case .takeBackTapped(let path):
      guard state.mayTakeBack(path) else { return .none }
      state.handover.sheet = .init(path: path, purpose: .takeBack, stage: .confirm(nil))
      return .none

    case .removeTapped(let path):
      guard state.mayRemoveFromHost(path) else { return .none }
      state.handover.sheet = .init(path: path, purpose: .remove, stage: .confirm(nil))
      return .none

    case .progressTapped(let path):
      showProgress(of: path, &state)
      return .none

    case .confirmed:
      return confirm(&state)

    case .cancelTapped:
      guard let sheet = state.handover.sheet, case .running(let progress?) = sheet.stage,
        progress.mayCancel
      else { return .none }
      state.handover.sheet?.note = nil
      return ask(.cancel(projectPath: sheet.path), answerWithin: nil)

    case .closed:
      // What was just confirmed may still be on its way to the daemon.
      state.handover.sheet = nil
      return .none

    case .gaveUp(let path, let reason):
      guard state.handover.sheet?.path == path else { return .none }
      switch state.handover.sheet?.stage {
      case .running(.some): state.handover.sheet?.note = reason
      case .asking, .running(.none): state.handover.sheet?.stage = .failed(reason)
      default: break
      }
      return .none
    }
  }

  private func showProgress(of path: String, _ state: inout State) {
    if let progress = state.handover.underWay[path] {
      state.handover.sheet = .init(
        path: path, purpose: Self.purpose(of: progress), stage: .running(progress))
    } else if let progress = state.handover.undone.removeValue(forKey: path),
      let outcome = progress.outcome
    {
      state.handover.sheet = .init(
        path: path, purpose: Self.purpose(of: progress), stage: .over(outcome))
    }
  }

  private func confirm(_ state: inout State) -> Effect<Action> {
    guard let sheet = state.handover.sheet, case .confirm(let offer) = sheet.stage,
      offer?.obstacle == nil
    else { return .none }
    state.handover.sheet?.stage = .running(nil)
    switch sheet.purpose {
    case .handOver:
      return ask(
        .handOver(projectPath: sheet.path, confirmedProjects: offer?.otherProjects ?? []),
        answerWithin: .seconds(135))
    case .takeBack:
      return ask(.takeBack(projectPath: sheet.path), answerWithin: .seconds(135))
    case .remove:
      return ask(.removeFromHost(projectPath: sheet.path), answerWithin: .seconds(375))
    }
  }

  private func take(_ event: HandoverEvent, _ state: inout State) -> Effect<Action> {
    func answered(_ path: String) -> Effect<Action> {
      .cancel(id: HandoverState.CancelID.answer(path))
    }
    switch event {
    case .underWay(let all):
      state.handover.isAvailable = true
      state.handover.isRampedOn = RemoteDaemons.isRampedOn
      state.handover.underWay = Dictionary(
        all.map { ($0.projectPath, $0) }, uniquingKeysWith: { _, last in last })
      // The daemon may have started again while the sheet was open.
      if let path = state.handover.sheet?.path, let progress = state.handover.underWay[path] {
        state.handover.sheet?.stage = .running(progress)
        return answered(path)
      }
      return .none

    case .changed(let progress):
      let path = progress.projectPath
      let isShown = state.handover.sheet?.path == path
      if let outcome = progress.outcome {
        state.handover.underWay[path] = nil
        if isShown {
          state.handover.sheet?.stage = .over(outcome)
        } else if case .undone = outcome {
          state.handover.undone[path] = progress
        }
      } else {
        state.handover.underWay[path] = progress
        state.handover.undone[path] = nil
        if isShown { state.handover.sheet?.stage = .running(progress) }
      }
      return answered(path)

    case .offer(let offer):
      guard state.handover.sheet?.path == offer.projectPath,
        state.handover.sheet?.stage == .asking
      else { return .none }
      state.handover.sheet?.stage = .confirm(offer)
      return answered(offer.projectPath)

    case .refused(let path, let reason):
      guard state.handover.sheet?.path == path else { return .none }
      return .merge(answered(path), .send(.handover(.gaveUp(path, reason))))

    case .removal(let path, let refusal):
      guard state.handover.sheet?.path == path, state.handover.sheet?.purpose == .remove
      else { return .none }
      state.handover.sheet?.stage = refusal.map { .failed($0) } ?? .over(.finished)
      return answered(path)
    }
  }

  private static func purpose(of progress: HandoverProgress) -> HandoverState.Sheet.Purpose {
    progress.direction == .toHost ? .handOver : .takeBack
  }

  /// The daemon limits its own work; the limit here is for a daemon that is gone.
  private func ask(_ request: HandoverRequest, answerWithin limit: Duration?) -> Effect<Action> {
    @Dependency(\.continuousClock) var clock
    let path = request.projectPath
    return .run { send in
      do {
        try await orchestratorClient.send(.handover(request))
        guard let limit else { return }
        try await clock.sleep(for: limit)
        await send(
          .handover(
            .gaveUp(path, "GraphCode's daemon on this Mac did not answer. Nothing more is known.")))
      } catch is CancellationError {
      } catch {
        await send(.handover(.gaveUp(path, "GraphCode's daemon on this Mac cannot be reached.")))
      }
    }
    .cancellable(id: HandoverState.CancelID.answer(path), cancelInFlight: true)
  }
}
