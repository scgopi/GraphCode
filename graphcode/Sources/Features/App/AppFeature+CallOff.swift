import ComposableArchitecture
import Foundation
import GraphcodeKit

extension HandoverState {
  /// What became of a person's wish to call a handover off. The daemon takes it without an
  /// answer, and it takes effect when the step under way ends.
  enum CallOff: Equatable {
    case asked
    /// Nothing was heard for a while. It may still take effect, and asking again does no harm.
    case unanswered
    case refused
  }
  static func tooLate(_ direction: HandoverProgress.Direction) -> String {
    "It was too late to call it off: the switch had already happened. "
      + (direction == .toHost
        ? "You can take the project back." : "You can hand the project over again.")
  }

  static let mayBeForgotten =
    "GraphCode’s daemon on this Mac was connected again and may have forgotten that you called it "
    + "off. Call it off again if it goes on."
  static let endedUnseen =
    "It ended while GraphCode’s daemon on this Mac was not connected. The project’s menu shows who "
    + "runs the project now: with “Take Back to This Mac…” in it, its host does."

  /// `true` when a person had called off what is over now.
  mutating func forgetCallOff(_ path: String) -> Bool {
    callOffs.removeValue(forKey: path) != nil
  }

  mutating func end(_ progress: HandoverProgress, _ outcome: HandoverProgress.Outcome) {
    let path = progress.projectPath
    underWay[path] = nil
    let isTooLate = forgetCallOff(path) && outcome == .finished
    if sheet?.path == path {
      sheet?.stage = .over(outcome)
      sheet?.note = isTooLate ? Self.tooLate(progress.direction) : nil
    } else if isTooLate || outcome != .finished {
      unseen[path] = progress
    }
  }

  /// Everything the daemon has under way, told when it is connected to. It may have started
  /// again since, and then knows only what it had written down.
  mutating func replaceUnderWay(_ all: [HandoverProgress]) {
    underWay = Dictionary(
      all.map { ($0.projectPath, $0) }, uniquingKeysWith: { _, last in last })
    let before = callOffs
    callOffs = callOffs.filter { path, _ in
      underWay[path].map { $0.isUndoing || !$0.mayCancel } == true
    }
    guard let sheet else { return }
    if let progress = underWay[sheet.path] {
      self.sheet?.stage = .running(progress)
      if before[sheet.path] != nil, callOffs[sheet.path] == nil {
        self.sheet?.note = Self.mayBeForgotten
      }
    } else if case .running(.some) = sheet.stage {
      self.sheet?.stage = .failed(Self.endedUnseen)
      self.sheet?.note = nil
    }
  }
}

extension AppFeature {
  func callOff(_ state: inout State) -> Effect<Action> {
    guard let sheet = state.handover.sheet, case .running(let progress) = sheet.stage,
      HandoverSheet.mayCallOff(progress, state.handover.callOffs[sheet.path])
    else { return .none }
    let path = sheet.path
    state.handover.sheet?.note = nil
    state.handover.callOffs[path] = .asked
    @Dependency(\.continuousClock) var clock
    return .run { send in
      do {
        try await orchestratorClient.send(.handover(.cancel(projectPath: path)))
        // A daemon that dies now never says so.
        try await clock.sleep(for: .seconds(135))
        await send(.handover(.callOffEnded(path, failure: nil)))
      } catch is CancellationError {
      } catch {
        await send(
          .handover(
            .callOffEnded(
              path, failure: "GraphCode's daemon on this Mac cannot be reached.")))
      }
    }
    .cancellable(id: HandoverState.CancelID.callOff(path), cancelInFlight: true)
  }

  func callOffEnded(_ path: String, _ failure: String?, _ state: inout State) {
    if let failure {
      guard state.handover.forgetCallOff(path) else { return }
      if state.handover.sheet?.path == path { state.handover.sheet?.note = failure }
    } else if state.handover.callOffs[path] == .asked {
      state.handover.callOffs[path] = .unanswered
    }
  }
}
