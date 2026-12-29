import Foundation
import Testing

@testable import GraphcodeKit

/// When a host is brought to this Mac's version by itself, and when not. The update is a script.
@Suite(.timeLimit(.minutes(1)))
struct HostAutoUpdateTests {
  fileprivate static let one = "ssh://dev@one"
  fileprivate static let two = "ssh://dev@two"
  fileprivate static let mine = "0.1.92"
  fileprivate static let older = "0.1.91"

  fileprivate final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [HostAutoUpdate.Attempt]] = [:]
    private var log: [String] = []
    private var told: [String: [HostStatus.Update?]] = [:]
    private var atWork = 0
    private var most = 0
    private var stamps: [ContinuousClock.Instant] = []
    /// Ended, and the daemon has not said yet what it makes of it.
    private var unsaid: Set<String> = []
    private var afterShown: (@Sendable () async -> Void)?

    var tried: [String] { lock.withLock { log } }
    var mostAtOnce: Int { lock.withLock { most } }
    var times: [ContinuousClock.Instant] { lock.withLock { stamps } }
    var isSettled: Bool { lock.withLock { atWork == 0 && unsaid.isEmpty } }
    func shown(_ host: String) -> [HostStatus.Update?] { lock.withLock { told[host] ?? [] } }

    /// Whatever is not given ends well.
    func answer(_ host: String, _ attempts: HostAutoUpdate.Attempt...) {
      lock.withLock { answers[host] = attempts }
    }

    func attempt(_ location: RemoteProjectLocation) async -> HostAutoUpdate.Attempt {
      let host = DelegatedProjects.host(of: location)
      let answer = lock.withLock { () -> HostAutoUpdate.Attempt in
        log.append(host)
        stamps.append(.now)
        atWork += 1
        most = max(most, atWork)
        guard let next = answers[host]?.first else { return .ended(nil) }
        answers[host]?.removeFirst()
        return next
      }
      try? await Task.sleep(for: .milliseconds(20))
      lock.withLock {
        atWork -= 1
        if case .ended = answer { unsaid.insert(host) }
      }
      return answer
    }

    func show(_ update: HostStatus.Update?, _ host: String) async {
      let next = lock.withLock {
        told[host, default: []].append(update)
        defer { afterShown = nil }
        return afterShown
      }
      await next?()
      lock.withLock { _ = unsaid.remove(host) }
    }

    /// Runs `body` when the daemon next shows something, before its pause can be over.
    func whenShown(_ body: @escaping @Sendable () async -> Void) {
      lock.withLock { afterShown = body }
    }
  }

  fileprivate struct Rig {
    let directory: URL
    let script = Script()

    var list: DelegatedProjects { DelegatedProjects(directory: directory) }

    func daemon(
      _ version: String? = mine, pause: Duration = .milliseconds(20)
    ) -> HostAutoUpdate {
      let timing = HostAutoUpdate.Timing(
        settling: .milliseconds(5), look: .milliseconds(10), firstPause: pause,
        longestPause: .milliseconds(400), pauseWhenTooSlow: .seconds(60))
      return HostAutoUpdate(
        version: version, supportDirectory: directory, timing: timing,
        attempt: { [script] in await script.attempt($0) },
        show: { [script] in await script.show($0, $1) })
    }

    func set(isOn: Bool) {
      GraphcodeSettingsStore.save(
        GraphcodeSettings(keepsLinuxHostsUpToDate: isOn),
        to: directory.appendingPathComponent("settings.json"))
    }

    func tries(_ count: Int) async -> Bool {
      for _ in 0..<500 {
        if script.tried.count >= count, script.isSettled { break }
        try? await Task.sleep(for: .milliseconds(10))
      }
      // Long enough for one too many.
      try? await Task.sleep(for: .milliseconds(150))
      return script.tried.count == count
    }

    func staysQuiet() async -> Bool { await tries(0) }
  }

  fileprivate func withRig(
    isRampedOn: Bool = true, hosts: [String] = [one, two], _ body: (Rig) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-auto-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let rig = Rig(directory: directory)
    for host in hosts { try rig.list.add(macName: host + "/srv/app") }
    try await RemoteDaemons.$rampOverride.withValue(isRampedOn) { try await body(rig) }
  }

  fileprivate static func failed(_ code: String) -> HostAutoUpdate.Attempt {
    .ended(HostSetupError.failed(.init(code: code)))
  }

  fileprivate static let lost = HostAutoUpdate.Attempt.ended(HostSetupError.unreachable("no route"))
  fileprivate static let startTimedOut = HostAutoUpdate.Attempt.ended(
    HostSetupError.timedOut("start"))

  @Test(arguments: [("0.1.91", 1), ("0.1.92-beta3", 1), ("0.1.92", 0), ("0.1.93-beta1", 0)])
  func onlyAnOlderHostIsUpdated(version: String, tries: Int) async throws {
    try await withRig { rig in
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: version)
      #expect(await rig.tries(tries))
    }
  }

  @Test func aHostThatDoesNotSayItsVersionIsLookedAtOnce() async throws {
    try await withRig { rig in
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: nil)
      #expect(await rig.tries(1))
      await daemon.wentAway(Self.one)
      await daemon.answered(Self.one, version: nil)
      #expect(await rig.tries(1))
    }
  }

  @Test(arguments: [nil, "unversioned"])
  func aDaemonThatIsNoReleaseDoesNothing(version: String?) async throws {
    try await withRig { rig in
      let daemon = rig.daemon(version)
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: nil)
      #expect(await rig.staysQuiet())
      let file = rig.directory.appendingPathComponent("host-updates.json")
      try Data("a release's".utf8).write(to: file)
      await daemon.endedByHand(Self.one, nil)
      #expect(try Data(contentsOf: file) == Data("a release's".utf8))
    }
    #expect(!HandoverDirector.isReleased(version: "unversioned", environment: [:]))
    #expect(!HandoverDirector.isReleased(version: "0.1.92", environment: [:]))
  }

  @Test func theSettingIsAskedBeforeEachTry() async throws {
    try await withRig { rig in
      rig.set(isOn: false)
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.staysQuiet())
      rig.set(isOn: true)
      #expect(await rig.tries(1))
    }
  }

  @Test func settingsNobodyCanReadMayHaveSaidNo() async throws {
    try await withRig { rig in
      try Data("{".utf8).write(to: rig.directory.appendingPathComponent("settings.json"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.staysQuiet())
    }
  }

  @Test func withTheFeatureOffNothingIsTried() async throws {
    try await withRig(isRampedOn: false) { rig in
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: nil)
      #expect(await rig.staysQuiet())
    }
  }

  @Test func aHostThatOwnsNoProjectIsLeftAlone() async throws {
    try await withRig(hosts: []) { rig in
      let location = try #require(RemoteProjectLocation.parse(projectPath: Self.one + "/srv/app"))
      try rig.list.setStaysConnected(true, location)
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.staysQuiet())
    }
  }

  @Test func itWaitsForAHandoverAndGoesOnAfterwards() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, .waits("a handover"), .waits("a handover"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(3))
      #expect(rig.script.shown(Self.one).compactMap(\.?.failure).isEmpty)
    }
  }

  @Test func twoHostsAreUpdatedOneAfterTheOther() async throws {
    try await withRig { rig in
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.tries(2))
      #expect(Set(rig.script.tried) == [Self.one, Self.two])
      #expect(rig.script.mostAtOnce == 1)
    }
  }

  @Test(arguments: ["went-back", "nothing-runs", "does-not-run", "did-not-start", "undo-failed"])
  func aVersionThatDidNotStartStopsEveryHostAlsoAfterARestart(code: String) async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.failed(code))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      #expect(rig.script.shown(Self.one).last??.failure?.isEmpty == false)
      await daemon.answered(Self.two, version: Self.older)
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      #expect(rig.script.shown(Self.two).isEmpty)

      let next = rig.daemon()
      let before = rig.script.shown(Self.one).count
      await next.begin()
      #expect(rig.script.shown(Self.one).count == before + 1)
      #expect(rig.script.shown(Self.one).last??.failure?.isEmpty == false)
      await next.answered(Self.one, version: Self.older)
      await next.answered(Self.two, version: Self.older)
      #expect(await rig.tries(1))
    }
  }

  @Test func aSuccessByHandOnAnyHostLetsTheOthersGoOn() async throws {
    try await withRig(hosts: [Self.one, Self.two, "ssh://dev@three"]) { rig in
      rig.script.answer(Self.one, Self.failed("went-back"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      await daemon.answered(Self.two, version: Self.older)
      await daemon.answered("ssh://dev@three", version: Self.older)
      await daemon.endedByHand(Self.two, nil)
      #expect(await rig.tries(2))
      #expect(rig.script.tried == [Self.one, "ssh://dev@three"])
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(2))
      await daemon.endedByHand(Self.one, nil)
      #expect(rig.script.shown(Self.one).last == .some(nil))
    }
  }

  @Test func aFailureByHandIsNotRepeatedByItself() async throws {
    try await withRig { rig in
      let daemon = rig.daemon()
      await daemon.endedByHand(Self.one, HostSetupError.failed(.init(code: "went-back")))
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.staysQuiet())
    }
  }

  @Test func whatIsWrongWithOneHostDoesNotHoldTheOthers() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, .ended(HostSetupError.refused(.glibcTooOld("2.31"))))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      #expect(rig.script.shown(Self.one).last??.failure?.contains("2.31") == true)
      await daemon.answered(Self.two, version: Self.older)
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(2))
      #expect(rig.script.tried == [Self.one, Self.two])
    }
  }

  @Test(arguments: ["busy", "transfer-cut", "version-changed"])
  func whatPassesByItselfIsTriedAgain(code: String) async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.failed(code))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(2))
      #expect(rig.script.shown(Self.one).compactMap(\.?.failure).isEmpty)
    }
  }

  @Test func aLostConnectionIsTriedAgainWithGrowingPausesWhileOthersGoOn() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.lost, Self.lost, Self.lost)
      let daemon = rig.daemon(pause: .milliseconds(100))
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.tries(5))
      #expect(rig.script.tried.prefix(2) == [Self.one, Self.two])
      let times = zip(rig.script.tried, rig.script.times).filter { $0.0 == Self.one }.map(\.1)
      let pauses = zip(times, times.dropFirst()).map { $1 - $0 }
      try #require(pauses.count == 3)
      #expect(pauses[0] >= .milliseconds(100) && pauses[1] >= .milliseconds(200))
      #expect(pauses[2] >= .milliseconds(400))
      #expect(rig.script.shown(Self.one).compactMap(\.?.failure).isEmpty)
    }
  }

  @Test func anAwayHostIsLeftAloneUntilItAnswersAgain() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.lost)
      let daemon = rig.daemon(pause: .milliseconds(200))
      rig.script.whenShown { await daemon.wentAway(Self.one) }
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      try await Task.sleep(for: .milliseconds(400))
      #expect(rig.script.tried.count == 1)
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(2))
    }
  }

  @Test func comingBackDoesNotCutThePauseShort() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.lost)
      let daemon = rig.daemon(pause: .milliseconds(400))
      rig.script.whenShown {
        await daemon.wentAway(Self.one)
        await daemon.answered(Self.one, version: Self.older)
      }
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(2))
      let times = rig.script.times
      try #require(times.count == 2)
      #expect(times[1] - times[0] >= .milliseconds(400))
    }
  }

  @Test func theThirdStartWithoutAnAnswerCountsAsAFailureAcrossRestarts() async throws {
    try await withRig { rig in
      rig.script.answer(
        Self.one, Self.startTimedOut, .ended(HostSetupError.timedOut("receive")),
        Self.startTimedOut, Self.startTimedOut)
      for tries in 1...4 {
        #expect(rig.script.shown(Self.one).compactMap(\.?.failure).isEmpty)
        // A pause that never ends: each daemon tries once.
        let daemon = rig.daemon(pause: .seconds(60))
        await daemon.answered(Self.one, version: Self.older)
        #expect(await rig.tries(tries))
        await daemon.wentAway(Self.one)
      }
      #expect(rig.script.shown(Self.one).last??.failure?.isEmpty == false)
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.tries(4))
    }
  }
}

extension HostAutoUpdateTests {
  @Test func aLineThatIsTooSlowIsNotTriedEveryHour() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, .ended(ReleaseHostFiles.tooSlow))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
    }
  }

  @Test func notesNobodyCanReadStopEverythingUntilAnUpdateByHand() async throws {
    try await withRig { rig in
      let file = rig.directory.appendingPathComponent("host-updates.json")
      try Data("damaged".utf8).write(to: file)
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.staysQuiet())
      #expect(try Data(contentsOf: file) == Data("damaged".utf8))
      await daemon.endedByHand(Self.one, nil)
      #expect(await rig.tries(1))
      #expect(rig.script.tried == [Self.two])
    }
  }

  @Test func aNewerVersionOfThisMacIsTriedAgain() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.failed("went-back"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      let newer = rig.daemon("0.1.93")
      await newer.answered(Self.one, version: Self.older)
      await newer.answered(Self.two, version: Self.older)
      #expect(await rig.tries(3))
    }
  }

  @Test func aHostThatLeftTheListHoldsNobody() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.failed("went-back"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.tries(1))
      try rig.list.remove(macName: Self.one + "/srv/app")
      #expect(await rig.tries(2))
      #expect(rig.script.tried == [Self.one, Self.two])
    }
  }

  @Test func aHostThatRunsTheVersionAfterAllIsNoFailure() async throws {
    try await withRig { rig in
      rig.script.answer(Self.one, Self.failed("went-back"))
      let daemon = rig.daemon()
      await daemon.answered(Self.one, version: Self.older)
      #expect(await rig.tries(1))
      await daemon.answered(Self.one, version: Self.mine)
      #expect(rig.script.shown(Self.one).last == .some(nil))
      await daemon.answered(Self.two, version: Self.older)
      #expect(await rig.tries(2))
    }
  }

  @Test func theSettingIsOnInAFileFromBefore() throws {
    let old = try JSONDecoder().decode(GraphcodeSettings.self, from: Data("{}".utf8))
    #expect(old.keepsLinuxHostsUpToDate)
    let off = try JSONEncoder().encode(GraphcodeSettings(keepsLinuxHostsUpToDate: false))
    #expect(
      try !JSONDecoder().decode(GraphcodeSettings.self, from: off).keepsLinuxHostsUpToDate)
  }
}
