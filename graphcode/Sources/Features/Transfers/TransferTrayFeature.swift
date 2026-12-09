import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The window's transfer tray: one row per Copy, Paste, Export, Import or move, with its
/// step and count while it runs, what it produced when it is done, and why it stopped
/// when it fails. App-level rather than per project because a transfer can start in one
/// folder and land in another, and the row must outlive whichever canvas started it.
@Reducer
struct TransferTrayFeature {
  @ObservableState
  struct State: Equatable {
    var transfers: IdentifiedArrayOf<Transfer> = []
  }

  struct Transfer: Equatable, Identifiable {
    enum Phase: Equatable {
      case running(TransferStep?)
      case succeeded(TransferOutcome)
      case failed(TransferFailure)
    }

    var job: TransferJob
    var phase: Phase = .running(nil)
    /// Loops in the bundle, once it has been unpacked.
    var loopCount: Int?

    var id: UUID { job.id }

    /// Past the point of no return: the import command is with the daemon, or the zip is
    /// being written. Cancel is withdrawn rather than offered as something it can't do.
    var isCancellable: Bool {
      guard case .running(let step) = phase else { return false }
      return step != .importing && step != .packing
    }
  }

  enum Action: Equatable {
    case start(TransferJob)
    case progressed(id: UUID, TransferEvent)
    case finished(id: UUID, Result<TransferOutcome, TransferFailure>)
    case cancelTapped(UUID)
    case retryTapped(UUID)
    case dismissTapped(UUID)
    case successTapped(UUID)
    case autoDismissElapsed(UUID)
    case delegate(Delegate)

    enum Delegate: Equatable {
      /// A paste or import began (or began again): draw its placeholder.
      case landingBegan(TransferJob)
      /// It is over. `nodeIDs` is set when the loops are on their way — the placeholder
      /// waits for them; `nil` means nothing is coming and it goes now.
      case landingEnded(TransferJob, nodeIDs: [UUID]?)
      /// The success row was clicked: show these loops on their canvas.
      case revealLoops(projectPath: String, nodeIDs: [UUID])
    }
  }

  private enum CancelID: Hashable {
    case work(UUID)
    case dismiss(UUID)
  }

  static let successLinger: Duration = .seconds(5)

  @Dependency(\.continuousClock) var clock

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .start(let job):
        state.transfers.append(Transfer(job: job))
        return run(job)

      case .progressed(let id, let event):
        guard var transfer = state.transfers[id: id], case .running = transfer.phase else {
          return .none
        }
        switch event {
        case .step(let step): transfer.phase = .running(step)
        case .counted(let loops): transfer.loopCount = loops
        }
        state.transfers[id: id] = transfer
        return .none

      case .finished(let id, let result):
        guard let job = state.transfers[id: id]?.job else { return .none }
        switch result {
        case .success(let outcome):
          state.transfers[id: id]?.phase = .succeeded(outcome)
          let landed: [UUID]? =
            if case .landed(let landed) = outcome { landed.nodeIDs } else { nil }
          return .merge(
            job.landing == nil
              ? .none : .send(.delegate(.landingEnded(job, nodeIDs: landed ?? []))),
            .run { [clock] send in
              try await clock.sleep(for: Self.successLinger)
              await send(.autoDismissElapsed(id))
            }
            .cancellable(id: CancelID.dismiss(id), cancelInFlight: true))
        case .failure(let failure):
          state.transfers[id: id]?.phase = .failed(failure)
          return job.landing == nil ? .none : .send(.delegate(.landingEnded(job, nodeIDs: nil)))
        }

      case .cancelTapped(let id):
        guard let transfer = state.transfers[id: id], transfer.isCancellable else { return .none }
        state.transfers.remove(id: id)
        return .merge(
          .cancel(id: CancelID.work(id)),
          transfer.job.landing == nil
            ? .none : .send(.delegate(.landingEnded(transfer.job, nodeIDs: nil))))

      case .retryTapped(let id):
        guard var transfer = state.transfers[id: id], case .failed = transfer.phase else {
          return .none
        }
        transfer.phase = .running(nil)
        transfer.loopCount = nil
        state.transfers[id: id] = transfer
        return run(transfer.job)

      case .successTapped(let id):
        guard let transfer = state.transfers[id: id],
          case .succeeded(let outcome) = transfer.phase
        else { return .none }
        state.transfers.remove(id: id)
        let reveal: Effect<Action> =
          if case .landed(let landed) = outcome, !landed.nodeIDs.isEmpty {
            .send(.delegate(.revealLoops(projectPath: landed.projectPath, nodeIDs: landed.nodeIDs)))
          } else {
            .none
          }
        return .merge(.cancel(id: CancelID.dismiss(id)), reveal)

      case .dismissTapped(let id), .autoDismissElapsed(let id):
        guard state.transfers.remove(id: id) != nil else { return .none }
        return .merge(.cancel(id: CancelID.dismiss(id)), .cancel(id: CancelID.work(id)))

      case .delegate:
        return .none
      }
    }
  }

  /// Runs the job, relaying its events in the order it reported them — through one
  /// stream, so a fast run of `fetchingSessions` counts can't arrive out of order — then
  /// its result. Cancelling `CancelID.work` cancels the job's task, and the job checks
  /// for that between its steps.
  private func run(_ job: TransferJob) -> Effect<Action> {
    let start: Effect<Action> =
      job.landing == nil ? .none : .send(.delegate(.landingBegan(job)))
    let work: Effect<Action> = .run { send in
      let (events, continuation) = AsyncStream.makeStream(of: TransferEvent.self)
      async let result: Result<TransferOutcome, TransferFailure> = {
        defer { continuation.finish() }
        do {
          return .success(try await job.work { continuation.yield($0) })
        } catch let failure as TransferFailure {
          return .failure(failure)
        } catch is CancellationError {
          return .failure(TransferFailure(reason: "Cancelled."))
        } catch {
          return .failure(TransferFailure(reason: error.localizedDescription))
        }
      }()
      for await event in events {
        await send(.progressed(id: job.id, event))
      }
      let outcome = await result
      guard !Task.isCancelled else { return }
      await send(.finished(id: job.id, outcome))
    }
    .cancellable(id: CancelID.work(job.id), cancelInFlight: true)
    return .concatenate(start, work)
  }
}

extension TransferTrayFeature.Transfer {
  /// "Copying “Lead”", "Pasting 3 loops into ssh://box".
  var title: String {
    let job = job
    let into = job.destination.map { " into \($0)" } ?? ""
    let loops = loopCount.map { $0 == 1 ? "1 loop" : "\($0) loops" } ?? "loops"
    switch job.verb {
    case .copy: return "Copying “\(job.subject)”\(into)"
    case .export: return "Exporting “\(job.subject)”"
    case .paste: return "Pasting \(loops)\(into)"
    case .importBundle: return "Importing \(loops)\(into)"
    case .move: return "Moving “\(job.subject)”\(into)"
    }
  }

  /// The step line under the title, or the outcome once there is one.
  var detail: String {
    switch phase {
    case .running(let step): return Self.describe(step)
    case .failed(let failure): return failure.reason
    case .succeeded(let outcome):
      switch outcome {
      case .copied: return "Copied — paste anywhere"
      case .exported: return "Exported — shown in Finder"
      case .landed(let landed):
        let count = loopCount ?? landed.nodeIDs.count
        let noun = count == 1 ? "1 loop" : "\(count) loops"
        switch job.verb {
        case .importBundle: return "\(noun) imported"
        case .move: return "\(noun) moved"
        case .copy: return "\(noun) copied"
        default: return "\(noun) pasted"
        }
      }
    }
  }

  /// Determinate where the step counts, `nil` (indeterminate) where it doesn't.
  var fraction: Double? {
    guard case .running(let step) = phase else { return phase.isSuccess ? 1 : nil }
    switch step {
    case .fetchingSessions(let done, let total), .installingSessions(let done, let total):
      return total == 0 ? nil : Double(done) / Double(total)
    default: return nil
    }
  }

  static func describe(_ step: TransferStep?) -> String {
    switch step {
    case nil: return "Starting…"
    case .fetchingSessions(let done, let total):
      return total == 0 ? "No sessions to fetch" : "Fetching sessions \(done)/\(total)"
    case .packing: return "Packing zip…"
    case .unpacking: return "Unpacking…"
    case .installingSessions(let done, let total):
      return total == 0 ? "No sessions to install" : "Installing sessions \(done)/\(total)"
    case .importing: return "Importing…"
    }
  }
}

extension TransferTrayFeature.Transfer.Phase {
  var isSuccess: Bool {
    if case .succeeded = self { return true }
    return false
  }
}
