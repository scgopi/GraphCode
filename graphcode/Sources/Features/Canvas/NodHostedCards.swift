import Foundation
import GraphcodeKit
import Observation

/// The cards of Nod loops on other machines. A card is drawn with what its host said last, and
/// again when a newer answer differs. A host is asked only because a card is on screen.
@MainActor
@Observable
final class NodHostedCards {
  typealias Ask = @Sendable (NodHostedLoop) async -> NodCardState?

  private(set) var details: [NodHostedLoop: NodCardDetail] = [:]
  @ObservationIgnored private var askedAt: [NodHostedLoop: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var asking: Set<NodHostedLoop> = []
  private let ask: Ask
  private let resolve: @Sendable (NodHostedLoop, NodCommand) async -> Void
  private let pause: Duration

  init(
    pause: Duration = .seconds(3),
    ask: @escaping Ask = { loop in
      let line = HostedNodLine(projectPath: loop.projectPath, nodeID: loop.nodeID)
      let answer = try? await line.ask(.card)
      await line.close()
      guard case .card(let card)? = answer else { return nil }
      return card
    },
    resolve: @escaping @Sendable (NodHostedLoop, NodCommand) async -> Void = { loop, command in
      try? await NodHostClient.liveValue.send(loop, command, [])
    }
  ) {
    self.pause = pause
    self.ask = ask
    self.resolve = resolve
  }

  func cardDetail(for loop: NodHostedLoop) -> NodCardDetail? {
    if asking.insert(loop).inserted {
      // A change right after an answer is still seen: this one waits, and then asks.
      let wait = askedAt[loop].map { pause - (.now - $0) } ?? .zero
      Task { await refresh(loop, after: wait) }
    }
    return details[loop]
  }

  func allowOnce(_ loop: NodHostedLoop, askID: String) {
    let resolve = resolve
    Task { await resolve(loop, .resolvePermission(.init(askID: askID, decision: .allowOnce))) }
  }

  private func refresh(_ loop: NodHostedLoop, after wait: Duration) async {
    if wait > .zero { try? await Task.sleep(for: wait) }
    let card = await ask(loop)
    askedAt[loop] = .now
    asking.remove(loop)
    // An unanswered question changes nothing: the card says elsewhere that its host is away.
    guard let card, case let detail = NodCardDetail(card), details[loop] != detail else { return }
    details[loop] = detail
  }
}
