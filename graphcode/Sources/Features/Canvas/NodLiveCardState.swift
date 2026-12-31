import Foundation
import GraphcodeKit
import Observation

extension NodCardDetail {
  init?(_ state: NodCardState) {
    // "default" is what an engine calls a model it was never given.
    model = state.running.flatMap { running in
      if let picked = state.pickedModel {
        return NodChatPresentation.model(
          picked: picked, answering: state.answeringModel, engine: running.engine
        ).name
      }
      return running.model == "default"
        ? nil : NodChatPresentation.modelLabel(running.model, engine: running.engine)
    }
    guard state.goalProgress != nil || state.pendingAsk != nil || model != nil else { return nil }
    goalMet = state.goalProgress?.met
    goalTotal = state.goalProgress?.total
    ask = state.pendingAsk.map {
      Ask(
        askID: $0.askID, kind: $0.kind, subject: $0.subject,
        answerableFromCard: $0.answerableFromCard)
    }
  }
}

/// What `NodCardWiring` is set to at launch: the card state folded from each Nod loop's
/// `events.jsonl` (`NodSessionFold.cardState`, the fold the daemon's readings come from),
/// and Allow once over its `control.sock`.
///
/// Cards redraw on every graph broadcast, so a card is drawn with what was read last, and again
/// when a newer look at the log, away from the main thread, says something else.
@MainActor
@Observable
final class NodLiveCardState: NodCardStateProviding, NodPermissionAnswering {
  private var details: [UUID: NodCardDetail] = [:]
  @ObservationIgnored private var reading: Set<UUID> = []
  /// Asked for while they were being read, so the log may have moved since.
  @ObservationIgnored private var askedAgain: Set<UUID> = []
  private let fold: @Sendable (UUID) -> NodCardState
  private let resolve: @Sendable (NodCommand, UUID) async -> Void

  init(
    fold: @escaping @Sendable (UUID) -> NodCardState = {
      NodSessionLog.fold(forNodeID: $0).cardState
    },
    resolve: @escaping @Sendable (NodCommand, UUID) async -> Void = { command, nodeID in
      _ = await NodControlClient.send(command, toNodeID: nodeID)
    }
  ) {
    self.fold = fold
    self.resolve = resolve
  }

  func cardDetail(for node: LoopNode) -> NodCardDetail? {
    if reading.insert(node.id).inserted {
      Task { await read(node.id) }
    } else {
      askedAgain.insert(node.id)
    }
    return details[node.id]
  }

  private func read(_ id: UUID) async {
    let fold = fold
    repeat {
      askedAgain.remove(id)
      let card = await Task.detached(priority: .userInitiated) { fold(id) }.value
      let detail = NodCardDetail(card)
      if details[id] != detail { details[id] = detail }
    } while askedAgain.contains(id)
    reading.remove(id)
  }

  func allowOnce(nodeID: UUID, askID: String) {
    let resolve = resolve
    Task { await resolve(.resolvePermission(.init(askID: askID, decision: .allowOnce)), nodeID) }
  }
}
