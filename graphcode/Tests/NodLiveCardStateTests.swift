import ComposableArchitecture
import Foundation
import Observation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@MainActor
@Suite
struct NodLiveCardStateTests {
  private static func ask(answerable: Bool) -> NodEvent.PermissionAsked {
    NodEvent.PermissionAsked(
      askID: "a1", kind: .shell, subject: "swift package resolve", reason: "network",
      answerableFromCard: answerable)
  }

  @Test
  func cardStateBecomesTheCardsDetail() throws {
    #expect(NodCardDetail(NodCardState()) == nil)
    let detail = try #require(
      NodCardDetail(
        NodCardState(
          goalProgress: NodGoalProgress(met: 1, total: 2),
          pendingAsk: Self.ask(answerable: true))))
    #expect(detail.goalMet == 1)
    #expect(detail.goalTotal == 2)
    #expect(
      detail.ask
        == NodCardDetail.Ask(
          askID: "a1", kind: .shell, subject: "swift package resolve", answerableFromCard: true))
  }

  @Test
  func theCardNamesTheModelTheLoopRunsOnNow() throws {
    var log = NodLog()
    log.session(model: "sonnet", engine: "claude")
    func meta() -> [String] {
      LoopCardPresentation(
        node: NodGraphLayerFixture.me,
        nod: NodCardDetail(NodSessionFold(records: log.records).cardState)
      ).meta
    }
    #expect(meta().contains("Sonnet"))
    log.add("options", ["model": "opus", "mode": "work", "efforts": [], "commands": []])
    #expect(meta().contains("Opus") && !meta().contains("Sonnet"))
    var chat = NodChatFeature.State(nodeID: UUID(), loopTitle: "Relay", loopType: .sketch)
    chat.transcript = log.transcript
    #expect(chat.model == "opus")
    log.session(model: "default", engine: "copilot")
    #expect(NodCardDetail(NodSessionFold(records: log.records).cardState) == nil)
  }

  @Test
  func aCardIsDrawnAgainWhenItsLogSaysSomethingElse() async throws {
    let state = LockIsolated(NodCardState())
    let live = NodLiveCardState(fold: { _ in state.value })
    let node = NodGraphLayerFixture.me
    let drawn = LockIsolated(0)
    func draw() -> NodCardDetail? {
      withObservationTracking {
        live.cardDetail(for: node)
      } onChange: {
        drawn.withValue { $0 += 1 }
      }
    }

    #expect(draw() == nil)
    try await Task.sleep(for: .milliseconds(100))
    #expect(drawn.value == 0)

    state.setValue(NodCardState(goalProgress: NodGoalProgress(met: 1, total: 2)))
    _ = draw()
    for _ in 0..<200 where drawn.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(drawn.value > 0)
    #expect(draw()?.goalMet == 1)
  }

  @Test
  func aLogThatMovesWhileItIsReadIsReadAgain() async throws {
    let looks = LockIsolated(0)
    let state = LockIsolated(NodCardState())
    let live = NodLiveCardState(
      fold: { _ in
        let card = state.value
        looks.withValue { $0 += 1 }
        Thread.sleep(forTimeInterval: 0.2)
        return card
      })
    let node = NodGraphLayerFixture.me
    _ = live.cardDetail(for: node)
    for _ in 0..<200 where looks.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
    let asking = NodCardState(pendingAsk: Self.ask(answerable: true))
    state.setValue(asking)
    for _ in 0..<5 { _ = live.cardDetail(for: node) }
    try await Task.sleep(for: .milliseconds(700))
    #expect(looks.value == 2)
    #expect(live.cardDetail(for: node)?.ask?.askID == "a1")
  }

  @Test
  func allowOnceResolvesTheAskOverTheLoopsSocket() async {
    let sent = LockIsolated<[(NodCommand, UUID)]>([])
    let live = NodLiveCardState(
      fold: { _ in NodCardState() },
      resolve: { command, id in sent.withValue { $0.append((command, id)) } })
    let id = UUID()
    live.allowOnce(nodeID: id, askID: "a1")
    for _ in 0..<100 where sent.value.isEmpty { await Task.yield() }
    #expect(sent.value.map(\.0) == [.resolvePermission(.init(askID: "a1", decision: .allowOnce))])
    #expect(sent.value.map(\.1) == [id])
  }
}
