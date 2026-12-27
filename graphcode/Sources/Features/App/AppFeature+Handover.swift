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
  /// Also what a host is brought to.
  var macVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
  var underWay: [String: HandoverProgress] = [:]
  /// What ended otherwise than a person wanted while nobody looked, until somebody does.
  var unseen: [String: HandoverProgress] = [:]
  /// Work on a host's daemon, by the project it was asked for. It outlives its sheet.
  var chores: [String: Chore] = [:]
  /// Failed updates that nobody had asked for and that were looked at, by host.
  var seenUpdates: [String: HostStatus.Update] = [:]
  /// By project, because it outlives the sheet it was asked for in.
  var callOffs: [String: CallOff] = [:]
  var sheet: Sheet?

  struct Chore: Equatable {
    let purpose: Sheet.Purpose
    /// Why it did not happen. Until then it is under way.
    var refusal: String?

    var isRunning: Bool { refusal == nil }
  }

  struct Sheet: Equatable, Identifiable {
    enum Purpose: Equatable { case handOver, takeBack, remove, update }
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
    /// For an update: what the host runs and what this Mac has.
    var versions: Versions?

    struct Versions: Equatable {
      let host: String
      let mac: String
    }

    var id: String { path }
  }

  @CasePathable
  enum Action: Equatable {
    case handOverTapped(String)
    case takeBackTapped(String)
    case removeTapped(String)
    case updateTapped(String)
    case progressTapped(String)
    case confirmed
    case cancelTapped
    case closed
    case gaveUp(String, String)
    case choreGaveUp(String, String)
    /// With why it did not reach the daemon, or without news from it.
    case callOffEnded(String, failure: String?)
  }

  enum CancelID: Hashable {
    case answer(String)
    case chore(String)
    case callOff(String)
  }
}

extension AppFeature.State {
  func mayHandOver(_ path: String) -> Bool {
    guard handover.isAvailable, handover.isRampedOn, handover.underWay[path] == nil,
      projects[id: path]?.host == nil, !hasRunningChore(path),
      let remote = RemoteProjectLocation.parse(projectPath: path)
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
    handover.underWay[path] == nil && !hasRunningChore(path)
      && hostsWithoutProject.contains { path.hasPrefix($0.host + "/") }
  }

  /// The host's version and this Mac's, when the host's is older.
  func versionsToUpdate(_ path: String) -> HandoverState.Sheet.Versions? {
    guard handover.isAvailable, handover.underWay[path] == nil,
      !hasRunningChore(path), let host = hosts.first(where: { path.hasPrefix($0.host + "/") }),
      let theirs = host.version, let old = AppVersion(theirs),
      let new = AppVersion(handover.macVersion), old < new
    else { return nil }
    switch host.state {
    // One that is too old to be connected needs it most.
    case .connected, .refused: return .init(host: theirs, mac: handover.macVersion)
    case .connecting, .away: return nil
    }
  }

  /// Why our daemon cannot be taken off the host yet.
  func removalObstacle(_ path: String) -> String? {
    guard handover.isAvailable, let host = hosts.first(where: { $0.project(path) != nil })
    else { return nil }
    return host.projects.count == 1
      ? "It still runs a project. Take it back first."
      : "It still runs \(host.projects.count) projects. Take them back first."
  }

  /// A host's name, or a path on it.
  func chore(on host: String) -> (path: String, chore: HandoverState.Chore)? {
    let name =
      RemoteProjectLocation.parse(projectPath: host).map(DelegatedProjects.host(of:)) ?? host
    let there = handover.chores.filter { $0.key.hasPrefix(name + "/") }
    if let asked = there.first(where: { $0.value.isRunning }) ?? there.min(by: { $0.key < $1.key })
    {
      return (asked.key, asked.value)
    }
    guard let status = hosts.first(where: { $0.host == name }), let update = status.update,
      handover.seenUpdates[name] != update
    else { return nil }
    return (pathOn(status), .init(purpose: .update, refusal: update.failure))
  }

  /// What a project's own row says: what was asked for there, or an update of its host that
  /// nobody asked for.
  func choreOnRow(_ path: String) -> HandoverState.Chore? {
    if let asked = handover.chores[path] { return asked }
    guard let (asked, chore) = chore(on: path), handover.chores[asked] == nil else { return nil }
    return chore
  }

  private func hasRunningChore(_ path: String) -> Bool {
    chore(on: path)?.chore.isRunning == true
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
      case .daemonEvent(.hostsChanged(let hosts)):
        settleUnaskedUpdate(by: hosts, &state)
        return settleChores(by: hosts, &state)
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

    case .updateTapped(let path):
      guard let versions = state.versionsToUpdate(path) else { return .none }
      state.handover.sheet = .init(
        path: path, purpose: .update, stage: .confirm(nil), versions: versions)
      return .none

    case .progressTapped(let path):
      showProgress(of: path, &state)
      return .none

    case .confirmed:
      return confirm(&state)

    case .cancelTapped:
      return callOff(&state)

    case .closed:
      // What was just confirmed may still be on its way to the daemon.
      state.handover.sheet = nil
      return .none

    case .choreGaveUp(let path, let reason):
      guard let chore = state.handover.chores[path], chore.isRunning else { return .none }
      return finish(chore.purpose, path, reason, &state)

    case .callOffEnded(let path, let failure):
      callOffEnded(path, failure, &state)
      return .none

    case .gaveUp(let path, let reason):
      gaveUp(path, reason, &state)
      return .none
    }
  }

  private func gaveUp(_ path: String, _ reason: String, _ state: inout State) {
    guard state.handover.sheet?.path == path else { return }
    switch state.handover.sheet?.stage {
    case .running(.some): state.handover.sheet?.note = reason
    case .asking, .running(.none): state.handover.sheet?.stage = .failed(reason)
    default: break
    }
  }

  private func showProgress(of path: String, _ state: inout State) {
    if let progress = state.handover.underWay[path] {
      state.handover.sheet = .init(
        path: path, purpose: Self.purpose(of: progress), stage: .running(progress))
    } else if let progress = state.handover.unseen.removeValue(forKey: path),
      let outcome = progress.outcome
    {
      state.handover.sheet = .init(
        path: path, purpose: Self.purpose(of: progress), stage: .over(outcome),
        note: outcome == .finished ? HandoverState.tooLate(progress.direction) : nil)
    } else if let (asked, chore) = state.chore(on: path) {
      state.handover.sheet = .init(
        path: asked, purpose: chore.purpose,
        stage: chore.refusal.map { .failed($0) } ?? .running(nil))
      guard !chore.isRunning else { return }
      if state.handover.chores.removeValue(forKey: asked) == nil,
        let host = state.hosts.first(where: { path.hasPrefix($0.host + "/") })
      {
        state.handover.seenUpdates[host.host] = host.update
      }
    }
  }

  private func confirm(_ state: inout State) -> Effect<Action> {
    guard let sheet = state.handover.sheet, case .confirm(let offer) = sheet.stage,
      offer?.obstacle == nil
    else { return .none }
    state.handover.sheet?.stage = .running(nil)
    state.handover.callOffs[sheet.path] = nil
    switch sheet.purpose {
    case .handOver:
      return ask(
        .handOver(projectPath: sheet.path, confirmedProjects: offer?.otherProjects ?? []),
        answerWithin: .seconds(135))
    case .takeBack:
      return ask(.takeBack(projectPath: sheet.path), answerWithin: .seconds(135))
    case .remove:
      state.handover.chores[sheet.path] = .init(purpose: .remove)
      return ask(.removeFromHost(projectPath: sheet.path), answerWithin: .seconds(375))
    case .update:
      state.handover.chores[sheet.path] = .init(purpose: .update)
      return ask(.updateHost(projectPath: sheet.path), answerWithin: .seconds(2_895))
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
      state.handover.replaceUnderWay(all)
      guard let path = state.handover.sheet?.path, state.handover.underWay[path] != nil
      else { return .none }
      return answered(path)

    case .changed(let progress):
      let path = progress.projectPath
      if let outcome = progress.outcome {
        state.handover.end(progress, outcome)
      } else {
        state.handover.underWay[path] = progress
        state.handover.unseen[path] = nil
        if state.handover.sheet?.path == path {
          state.handover.sheet?.stage = .running(progress)
        }
      }
      return answered(path)

    case .offer(let offer):
      guard state.handover.sheet?.path == offer.projectPath,
        state.handover.sheet?.stage == .asking
      else { return .none }
      state.handover.sheet?.stage = .confirm(offer)
      return answered(offer.projectPath)

    case .refused(let path, let reason):
      if state.handover.callOffs[path] != nil {
        state.handover.callOffs[path] = state.handover.underWay[path].map { _ in .refused }
      }
      guard state.handover.sheet?.path == path else { return .none }
      return .merge(answered(path), .send(.handover(.gaveUp(path, reason))))

    case .hostUpdate(let path, let refusal): return finish(.update, path, refusal, &state)

    case .removal(let path, let refusal): return finish(.remove, path, refusal, &state)
    }
  }

  private func finish(
    _ purpose: HandoverState.Sheet.Purpose, _ path: String, _ refusal: String?,
    _ state: inout State
  ) -> Effect<Action> {
    let chore = state.handover.chores.removeValue(forKey: path)
    if let sheet = state.handover.sheet, sheet.path == path, sheet.purpose == purpose,
      case .running = sheet.stage
    {
      state.handover.sheet?.stage = refusal.map { .failed($0) } ?? .over(.finished)
    } else if chore != nil, let refusal {
      state.handover.chores[path] = .init(purpose: purpose, refusal: refusal)
    }
    return .cancel(id: HandoverState.CancelID.chore(path))
  }

  /// The open sheet of an update that nobody asked for. One that is tried again later only
  /// closes it: the row shows the next try.
  private func settleUnaskedUpdate(by hosts: [HostStatus], _ state: inout State) {
    guard let sheet = state.handover.sheet, sheet.purpose == .update, case .running = sheet.stage,
      state.handover.chores[sheet.path] == nil,
      let host = hosts.first(where: { sheet.path.hasPrefix($0.host + "/") })
    else { return }
    if let failure = host.update?.failure {
      state.handover.sheet?.stage = .failed(failure)
      state.handover.seenUpdates[host.host] = host.update
    } else if host.update == nil {
      let isDone = host.version == state.handover.macVersion
      state.handover.sheet = isDone ? state.handover.sheet : nil
      state.handover.sheet?.stage = .over(.finished)
    }
  }

  /// The answer goes to the connection that asked, and is lost with it. The host then still
  /// shows that the work is done: by its version, or by being gone from the list.
  private func settleChores(by hosts: [HostStatus], _ state: inout State) -> Effect<Action> {
    let done = state.handover.chores.filter { path, chore in
      let host = hosts.first { path.hasPrefix($0.host + "/") }
      switch chore.purpose {
      case .remove: return host == nil
      case .update:
        guard let now = host?.version.flatMap(AppVersion.init),
          let wanted = AppVersion(state.handover.macVersion)
        else { return false }
        return now >= wanted
      case .handOver, .takeBack: return false
      }
    }
    return .merge(done.map { finish($0.value.purpose, $0.key, nil, &state) })
  }

  private static func purpose(of progress: HandoverProgress) -> HandoverState.Sheet.Purpose {
    progress.direction == .toHost ? .handOver : .takeBack
  }

  /// The daemon limits its own work; the limit here is for a daemon that is gone.
  private func ask(_ request: HandoverRequest, answerWithin limit: Duration?) -> Effect<Action> {
    @Dependency(\.continuousClock) var clock
    let path = request.projectPath
    let isChore: Bool
    switch request {
    case .removeFromHost, .updateHost: isChore = true
    default: isChore = false
    }
    func gaveUp(_ reason: String) -> Action {
      .handover(isChore ? .choreGaveUp(path, reason) : .gaveUp(path, reason))
    }
    return .run { send in
      do {
        try await orchestratorClient.send(.handover(request))
        guard let limit else { return }
        try await clock.sleep(for: limit)
        await send(
          gaveUp("GraphCode's daemon on this Mac did not answer. Nothing more is known."))
      } catch is CancellationError {
      } catch {
        await send(gaveUp("GraphCode's daemon on this Mac cannot be reached."))
      }
    }
    .cancellable(
      id: isChore ? HandoverState.CancelID.chore(path) : .answer(path), cancelInFlight: true)
  }
}
