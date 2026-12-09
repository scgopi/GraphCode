import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// The window's transfer tray: one row per Copy/Paste/Export/Import, its steps in the
/// order the job reported them, and what Cancel, Retry and a click on success do.
@MainActor
@Suite
struct TransferTrayTests {
  private static let landing = TransferJob.Landing(
    projectPath: "ssh://me@box/srv/app", parentID: nil, compositeID: nil)

  private func store(clock: TestClock<Duration>) -> TestStoreOf<TransferTrayFeature> {
    TestStore(initialState: TransferTrayFeature.State()) {
      TransferTrayFeature()
    } withDependencies: {
      $0.continuousClock = clock
    }
  }

  @Test
  func aPasteWalksItsStepsInOrderThenLandsAndFades() async {
    let clock = TestClock()
    let landed = [UUID(), UUID(), UUID()]
    let job = TransferJob(
      verb: .paste, subject: "box", destination: "ssh://box", landing: Self.landing
    ) { report in
      report(.step(.unpacking))
      report(.counted(loops: 3))
      report(.step(.installingSessions(done: 0, total: 2)))
      report(.step(.installingSessions(done: 1, total: 2)))
      report(.step(.installingSessions(done: 2, total: 2)))
      report(.step(.importing))
      return .landed(TransferLanded(projectPath: Self.landing.projectPath, nodeIDs: landed))
    }
    let store = store(clock: clock)

    await store.send(.start(job)) {
      $0.transfers = [TransferTrayFeature.Transfer(job: job)]
    }
    await store.receive(.delegate(.landingBegan(job)))
    await store.receive(.progressed(id: job.id, .step(.unpacking))) {
      $0.transfers[id: job.id]?.phase = .running(.unpacking)
    }
    await store.receive(.progressed(id: job.id, .counted(loops: 3))) {
      $0.transfers[id: job.id]?.loopCount = 3
    }
    #expect(store.state.transfers[id: job.id]?.title == "Pasting 3 loops into ssh://box")
    for done in 0...2 {
      let step = TransferStep.installingSessions(done: done, total: 2)
      await store.receive(.progressed(id: job.id, .step(step))) {
        $0.transfers[id: job.id]?.phase = .running(step)
      }
    }
    #expect(store.state.transfers[id: job.id]?.detail == "Installing sessions 2/2")
    #expect(store.state.transfers[id: job.id]?.fraction == 1)
    await store.receive(.progressed(id: job.id, .step(.importing))) {
      $0.transfers[id: job.id]?.phase = .running(.importing)
    }
    #expect(store.state.transfers[id: job.id]?.isCancellable == false)
    let outcome = TransferOutcome.landed(
      TransferLanded(projectPath: Self.landing.projectPath, nodeIDs: landed))
    await store.receive(.finished(id: job.id, .success(outcome))) {
      $0.transfers[id: job.id]?.phase = .succeeded(outcome)
    }
    await store.receive(.delegate(.landingEnded(job, nodeIDs: landed)))
    #expect(store.state.transfers[id: job.id]?.detail == "3 loops pasted")

    await clock.advance(by: TransferTrayFeature.successLinger)
    await store.receive(.autoDismissElapsed(job.id)) {
      $0.transfers = []
    }
  }

  @Test
  func cancelStopsTheJobsTaskAndTakesThePlaceholderAway() async {
    let clock = TestClock()
    let stopped = LockIsolated(false)
    let job = TransferJob(verb: .paste, subject: "box", landing: Self.landing) { report in
      report(.step(.installingSessions(done: 0, total: 4)))
      do {
        try await Task.sleep(for: .seconds(3600))
      } catch {
        stopped.setValue(true)
        throw error
      }
      return .copied
    }
    let store = store(clock: clock)

    await store.send(.start(job)) {
      $0.transfers = [TransferTrayFeature.Transfer(job: job)]
    }
    await store.receive(.delegate(.landingBegan(job)))
    await store.receive(.progressed(id: job.id, .step(.installingSessions(done: 0, total: 4)))) {
      $0.transfers[id: job.id]?.phase = .running(.installingSessions(done: 0, total: 4))
    }
    await store.send(.cancelTapped(job.id)) {
      $0.transfers = []
    }
    await store.receive(.delegate(.landingEnded(job, nodeIDs: nil)))
    await store.finish()
    #expect(stopped.value)
  }

  @Test
  func cancelIsRefusedOnceTheImportIsWithTheDaemon() async {
    var transfer = TransferTrayFeature.Transfer(
      job: TransferJob(verb: .paste, subject: "box") { _ in .copied })
    transfer.phase = .running(.importing)
    let store = TestStore(
      initialState: TransferTrayFeature.State(transfers: [transfer])
    ) { TransferTrayFeature() }

    await store.send(.cancelTapped(transfer.id))
  }

  @Test
  func aFailureShowsItsReasonAndRetryRunsTheJobAgain() async {
    let clock = TestClock()
    let attempts = LockIsolated(0)
    let job = TransferJob(verb: .copy, subject: "Lead") { report in
      let attempt = attempts.withValue {
        $0 += 1
        return $0
      }
      report(.step(.fetchingSessions(done: 0, total: 1)))
      if attempt == 1 { throw TransferFailure.unreachable("ssh://box") }
      return .copied
    }
    let store = store(clock: clock)

    await store.send(.start(job)) {
      $0.transfers = [TransferTrayFeature.Transfer(job: job)]
    }
    #expect(store.state.transfers[id: job.id]?.title == "Copying “Lead”")
    await store.receive(.progressed(id: job.id, .step(.fetchingSessions(done: 0, total: 1)))) {
      $0.transfers[id: job.id]?.phase = .running(.fetchingSessions(done: 0, total: 1))
    }
    await store.receive(.finished(id: job.id, .failure(.unreachable("ssh://box")))) {
      $0.transfers[id: job.id]?.phase = .failed(.unreachable("ssh://box"))
    }
    #expect(store.state.transfers[id: job.id]?.detail.hasPrefix("Couldn’t reach ssh://box") == true)

    await store.send(.retryTapped(job.id)) {
      $0.transfers[id: job.id]?.phase = .running(nil)
    }
    await store.receive(.progressed(id: job.id, .step(.fetchingSessions(done: 0, total: 1)))) {
      $0.transfers[id: job.id]?.phase = .running(.fetchingSessions(done: 0, total: 1))
    }
    await store.receive(.finished(id: job.id, .success(.copied))) {
      $0.transfers[id: job.id]?.phase = .succeeded(.copied)
    }
    #expect(store.state.transfers[id: job.id]?.detail == "Copied — paste anywhere")
    #expect(attempts.value == 2)

    await store.send(.dismissTapped(job.id)) {
      $0.transfers = []
    }
  }

  @Test
  func retryIsOnlyForAFailedRow() async {
    let transfer = TransferTrayFeature.Transfer(
      job: TransferJob(verb: .copy, subject: "Lead") { _ in .copied })
    let store = TestStore(
      initialState: TransferTrayFeature.State(transfers: [transfer])
    ) { TransferTrayFeature() }

    await store.send(.retryTapped(transfer.id))
  }

  @Test
  func clickingASuccessfulPasteRevealsTheNewLoops() async {
    let landed = [UUID()]
    let outcome = TransferOutcome.landed(TransferLanded(projectPath: "/srv/app", nodeIDs: landed))
    var transfer = TransferTrayFeature.Transfer(
      job: TransferJob(verb: .importBundle, subject: "app") { _ in outcome })
    transfer.phase = .succeeded(outcome)
    transfer.loopCount = 1
    #expect(transfer.detail == "1 loop imported")
    let store = TestStore(
      initialState: TransferTrayFeature.State(transfers: [transfer])
    ) { TransferTrayFeature() }

    await store.send(.successTapped(transfer.id)) {
      $0.transfers = []
    }
    await store.receive(.delegate(.revealLoops(projectPath: "/srv/app", nodeIDs: landed)))
  }

  @Test
  func remoteFoldersAreNamedByScheme() {
    #expect(TransferJob.placeName(forProjectPath: "/Users/me/code/app") == "app")
    #expect(TransferJob.placeName(forProjectPath: "ssh://me@box/srv/app") == "ssh://box")
  }
}
